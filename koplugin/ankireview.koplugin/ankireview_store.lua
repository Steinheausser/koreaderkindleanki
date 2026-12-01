--[[--
Files in the Syncthing exchange folder, as seen from the Kindle.

Supports Format 1 (inline HTML), Format 2 (cards-<id>.bin), and Format 3:
  pack/pack.json                 tiny atomic commit manifest
  pack/state.zlib                zlib-compressed card/deck state table
  pack/cards-<did>-<hash8>.zbin  per-deck block-compressed HTML bundles (AKC1)
  pack/math-<NN>-<hash8>.zpak    chunked zlib math SVG bundles (AKM1)
  pack/media/*                   non-math images
  ack.json                       written by Anki Desktop
  reviews/<session>.jsonl        written here, rewritten atomically
]]

local bit = require("bit")
local ffi = require("ffi")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local rapidjson = require("rapidjson")
local util = require("util")
local zlib = require("ffi/zlib")

pcall(ffi.cdef, [[
int symlink(const char *target, const char *linkpath);
]])

local Store = {}
Store.__index = Store

local SUPPORTED_FORMATS = { [1] = true, [2] = true, [3] = true }
local TMP_MEDIA_DIR = "/tmp/ankireview_media"
local TMP_MEDIA_MAX_BYTES = 15 * 1024 * 1024
local TMP_MEDIA_TARGET_BYTES = 12 * 1024 * 1024
local BLK_CACHE_MAX = 4

-- Parsed packs, kept at module level so they survive the plugin being re-created (file manager <-> reader).
local pack_cache = {}
-- Shared tmpfs media extraction state across Store instances.
local tmp_media_state = { dir = nil, bytes = 0, order = {}, sizes = {}, pack_id = nil }

local function u32le(s, pos)
    local b1, b2, b3, b4 = s:byte(pos, pos + 3)
    if not b4 then return nil end
    return b1 + bit.lshift(b2, 8) + bit.lshift(b3, 16) + bit.lshift(b4, 24)
end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

-- Write via <path>.tmp + rename: Syncthing ignores *.tmp, so it never syncs a half-written file.
local function atomicWrite(path, data)
    local tmp = path .. ".tmp"
    local ok, err = util.writeToFile(data, tmp, true)
    if not ok then return nil, err end
    return os.rename(tmp, path)
end

function Store.new(folder, device_id, tmp_media_dir)
    local self = setmetatable({
        folder = folder,
        device_id = device_id,
        tmp_media_dir = tmp_media_dir or TMP_MEDIA_DIR,
        _zbin_fhs = {},
        _zpak_fhs = {},
        _blk_cache = {},
        _blk_lru = {},
        unflushed_count = 0,
    }, Store)
    self.reviews_dir = folder .. "/reviews"
    self.pack_dir = folder .. "/pack"
    self.media_dir = folder .. "/pack/media"
    self.pack_path = folder .. "/pack/pack.json"
    self.rev = 0
    return self
end

function Store:closeHandles()
    if self._bin_fh then
        pcall(self._bin_fh.close, self._bin_fh)
        self._bin_fh = nil
        self._bin_fh_path = nil
    end
    for _, fh in pairs(self._zbin_fhs) do
        pcall(fh.close, fh)
    end
    self._zbin_fhs = {}
    for _, fh in pairs(self._zpak_fhs) do
        pcall(fh.close, fh)
    end
    self._zpak_fhs = {}
    self._blk_cache = {}
    self._blk_lru = {}
end

function Store:packExists()
    return lfs.attributes(self.pack_path, "mode") == "file"
end

-- Path of a format-2 pack's cards file, and whether it is complete; nil when invalid.
local function cardsFile(pack_dir, pack)
    local name = pack.cards_file
    if type(name) ~= "string" or name == "" or name:find("[/\\]") or name:find("^%.") then return nil end
    local path = pack_dir .. "/" .. name
    local size = lfs.attributes(path, "size")
    if not size then return path, false end
    local need = 0
    for _, c in ipairs(pack.cards) do
        local e = math.max((c.qo or 0) + (c.ql or 0), (c.ao or 0) + (c.al or 0))
        if e > need then need = e end
    end
    return path, size >= need
end

local function safeBundleName(name)
    return type(name) == "string" and name ~= "" and not name:find("[/\\]") and not name:find("^%.")
end

local function parseZbinHeader(path)
    local f = io.open(path, "rb")
    if not f then return nil, "cannot open zbin" end
    local hdr = f:read(8)
    if not hdr or #hdr < 8 or hdr:sub(1, 4) ~= "AKC1" then
        f:close()
        return nil, "bad zbin header"
    end
    local n = u32le(hdr, 5)
    local tbl = n > 0 and f:read(n * 12) or ""
    f:close()
    if n > 0 and (not tbl or #tbl < n * 12) then
        return nil, "truncated zbin table"
    end
    local blocks = {}
    for i = 0, n - 1 do
        local p = i * 12 + 1
        blocks[i] = {
            off = u32le(tbl, p),
            clen = u32le(tbl, p + 4),
            rlen = u32le(tbl, p + 8),
        }
    end
    return { path = path, blocks = blocks }
end

local function parseZpakIndex(path, out_index)
    local f = io.open(path, "rb")
    if not f then return nil, "cannot open zpak" end
    local hdr = f:read(16)
    if not hdr or #hdr < 16 or hdr:sub(1, 4) ~= "AKM1" then
        f:close()
        return nil, "bad zpak header"
    end
    local _n = u32le(hdr, 5)
    local idx_clen = u32le(hdr, 9)
    local idx_rlen = u32le(hdr, 13)
    local idx_comp = f:read(idx_clen)
    f:close()
    if not idx_comp or #idx_comp < idx_clen then
        return nil, "truncated zpak index"
    end
    local ok, raw = pcall(zlib.zlib_uncompress, idx_comp, idx_rlen)
    if not ok or type(raw) ~= "string" then
        return nil, "zpak index decompress failed"
    end
    local ok2, rows = pcall(rapidjson.decode, raw)
    if not ok2 or type(rows) ~= "table" then
        return nil, "zpak index json failed"
    end
    local data_start = 16 + idx_clen
    for _, row in ipairs(rows) do
        out_index[row[1]] = { path = path, off = data_start + row[2], clen = row[3], rlen = row[4] }
    end
    return true
end

local function loadFormat3(pack_dir, pack)
    if not safeBundleName(pack.state_file) or type(pack.state_raw_len) ~= "number"
            or type(pack.card_bundles) ~= "table" or type(pack.media_bundles) ~= "table" then
        return nil, "corrupt", "missing v3 fields"
    end
    local state_path = pack_dir .. "/" .. pack.state_file
    if lfs.attributes(state_path, "mode") ~= "file" then
        return nil, "syncing"
    end
    local zbin_paths = {}
    for did_str, meta in pairs(pack.card_bundles) do
        if type(meta) ~= "table" or not safeBundleName(meta.file) then
            return nil, "corrupt", "bad card_bundles"
        end
        local p = pack_dir .. "/" .. meta.file
        local sz = lfs.attributes(p, "size")
        if not sz or (meta.size and sz < meta.size) then
            return nil, "syncing"
        end
        zbin_paths[tonumber(did_str)] = p
    end
    local zpak_paths = {}
    for _, meta in ipairs(pack.media_bundles) do
        if type(meta) ~= "table" or not safeBundleName(meta.file) then
            return nil, "corrupt", "bad media_bundles"
        end
        local p = pack_dir .. "/" .. meta.file
        local sz = lfs.attributes(p, "size")
        if not sz or (meta.size and sz < meta.size) then
            return nil, "syncing"
        end
        zpak_paths[#zpak_paths + 1] = p
    end

    local zstate = readFile(state_path)
    if not zstate then return nil, "syncing" end
    local ok, raw_state = pcall(zlib.zlib_uncompress, zstate, pack.state_raw_len)
    if not ok or type(raw_state) ~= "string" then
        return nil, "syncing"
    end
    local ok2, st = pcall(rapidjson.decode, raw_state)
    if not ok2 or type(st) ~= "table" or type(st.cards) ~= "table" then
        return nil, "corrupt", "bad state json"
    end

    local zbins = {}
    for did, p in pairs(zbin_paths) do
        local info, err = parseZbinHeader(p)
        if not info then return nil, "corrupt", err end
        zbins[did] = info
    end
    local media_index = {}
    for _, p in ipairs(zpak_paths) do
        local ok_p, err = parseZpakIndex(p, media_index)
        if not ok_p then return nil, "corrupt", err end
    end

    local dids = st.dids or {}
    local mids = st.mids or {}
    local labels_pool = st.labels or {}
    local cards = {}
    for i, row in ipairs(st.cards) do
        local did = dids[(row[3] or 0) + 1]
        local mid = mids[(row[4] or 0) + 1]
        local q = row[5]
        local due = row[8]
        local lbl_i = row[9]
        local rec = {
            cid = row[1],
            nid = row[2],
            did = did,
            mid = mid,
            queue = q,
            type = row[6],
            left = row[7],
            labels = (lbl_i and lbl_i >= 0) and labels_pool[lbl_i + 1] or nil,
            blk = row[10],
            qo = row[11],
            ql = row[12],
            ao = row[13],
            al = row[14],
        }
        if q == 1 then
            rec.due_at = due
        elseif q == 2 or q == 3 then
            rec.due_day = due
        else
            rec.new_pos = due
        end
        cards[i] = rec
    end

    pack.cards = cards
    pack._zbin = zbins
    pack._media_index = media_index
    return pack
end

--- Decoded pack.json (cached until the file changes), or nil + error code + detail.
function Store:loadPack()
    local path = self.pack_path
    local mtime = lfs.attributes(path, "modification")
    local cache = pack_cache[path]
    self.pack_waiting = false
    if not mtime then
        return nil, "missing"
    end
    if cache and cache.mtime == mtime then return cache.pack end
    cache = cache or {}
    pack_cache[path] = cache
    local candidate
    if cache.waiting and cache.waiting.mtime == mtime then
        candidate = cache.waiting.pack
    else
        local failed = cache.failed
        if not (failed and failed.mtime == mtime) then
            failed = nil
            local pack, err = rapidjson.load(path)
            if type(pack) ~= "table" or not SUPPORTED_FORMATS[pack.format] then
                if type(pack) ~= "table" then
                    logger.warn("ankireview: cannot read pack:", err)
                    failed = { mtime = mtime, code = "corrupt", detail = tostring(err) }
                elseif type(pack.format) == "number" and not SUPPORTED_FORMATS[pack.format] then
                    failed = { mtime = mtime, code = "format", detail = tostring(pack.format) }
                else
                    failed = { mtime = mtime, code = "corrupt", detail = "missing format" }
                end
            elseif pack.format ~= 3 and type(pack.cards) ~= "table" then
                failed = { mtime = mtime, code = "corrupt", detail = "missing cards" }
            elseif pack.format == 2 then
                pack._bin_path = cardsFile(self.pack_dir, pack)
                if not pack._bin_path then failed = { mtime = mtime, code = "corrupt", detail = "bad cards_file" } end
            end
            cache.failed = failed
            candidate = not failed and pack or nil
        end
        if failed then
            if cache.pack then self.pack_waiting = failed.code; return cache.pack end
            return nil, failed.code, failed.detail
        end
    end

    if candidate.format == 2 then
        local _, ready = cardsFile(self.pack_dir, candidate)
        if not ready then
            cache.waiting = { mtime = mtime, pack = candidate }
            if cache.pack then self.pack_waiting = "syncing"; return cache.pack end
            return nil, "syncing"
        end
    elseif candidate.format == 3 then
        local loaded, code, detail = loadFormat3(self.pack_dir, candidate)
        if not loaded then
            if code == "syncing" then
                cache.waiting = { mtime = mtime, pack = candidate }
                if cache.pack then self.pack_waiting = "syncing"; return cache.pack end
                return nil, "syncing"
            end
            cache.failed = { mtime = mtime, code = code, detail = detail }
            if cache.pack then self.pack_waiting = code; return cache.pack end
            return nil, code, detail
        end
    end

    self:closeHandles()
    pack_cache[path] = { mtime = mtime, pack = candidate }
    return candidate
end

function Store:_getZbinBlock(zinfo, blk)
    local key = zinfo.path .. ":" .. tostring(blk)
    local hit = self._blk_cache[key]
    if hit then
        return hit
    end
    local b = zinfo.blocks[blk]
    if not b then return nil end
    local fh = self._zbin_fhs[zinfo.path]
    if not fh then
        local err
        fh, err = io.open(zinfo.path, "rb")
        if not fh then
            logger.warn("ankireview: cannot open zbin:", err)
            return nil
        end
        self._zbin_fhs[zinfo.path] = fh
    end
    fh:seek("set", b.off)
    local comp = fh:read(b.clen)
    if not comp or #comp < b.clen then return nil end
    local ok, raw = pcall(zlib.zlib_uncompress, comp, b.rlen)
    if not ok then
        logger.warn("ankireview: zbin decompress failed:", raw)
        return nil
    end
    self._blk_cache[key] = raw
    self._blk_lru[#self._blk_lru + 1] = key
    if #self._blk_lru > BLK_CACHE_MAX then
        local evict = table.remove(self._blk_lru, 1)
        self._blk_cache[evict] = nil
    end
    return raw
end

--- Question and answer HTML of a card (of `pack`, default: the pack loaded last).
function Store:cardHtml(card, pack)
    pack = pack or (pack_cache[self.pack_path] or {}).pack
    if not pack then return card.q or "", card.a or "" end
    if pack.format == 3 then
        local zinfo = pack._zbin and pack._zbin[card.did]
        if not zinfo then return "", "", "missing zbin" end
        local raw = self:_getZbinBlock(zinfo, card.blk)
        if not raw then return "", "", "zbin read failed" end
        local q = card.ql > 0 and raw:sub(card.qo + 1, card.qo + card.ql) or ""
        local a = card.al > 0 and raw:sub(card.ao + 1, card.ao + card.al) or ""
        return q, a
    elseif pack.format == 2 then
        if self._bin_fh_path ~= pack._bin_path then
            if self._bin_fh then pcall(self._bin_fh.close, self._bin_fh) end
            local fh, err = io.open(pack._bin_path, "rb")
            if not fh then
                logger.warn("ankireview: cannot open cards file:", err)
                self._bin_fh, self._bin_fh_path = nil, nil
                return "", "", err
            end
            self._bin_fh, self._bin_fh_path = fh, pack._bin_path
        end
        local f = self._bin_fh
        local function slice(off, len)
            if not off or not len or len <= 0 then return "" end
            f:seek("set", off)
            return f:read(len) or ""
        end
        return slice(card.qo, card.ql), slice(card.ao, card.al)
    end
    return card.q or "", card.a or ""
end

local function ensureTmpMediaDir(dir, pack_id)
    if tmp_media_state.dir ~= dir or (pack_id and tmp_media_state.pack_id ~= pack_id) then
        if lfs.attributes(dir, "mode") == "directory" then
            for name in lfs.dir(dir) do
                if name ~= "." and name ~= ".." then
                    os.remove(dir .. "/" .. name)
                end
            end
        else
            util.makePath(dir)
        end
        tmp_media_state.dir = dir
        tmp_media_state.pack_id = pack_id
        tmp_media_state.bytes = 0
        tmp_media_state.order = {}
        tmp_media_state.sizes = {}
    elseif lfs.attributes(dir, "mode") ~= "directory" then
        util.makePath(dir)
    end
end

local function evictTmpMediaIfNeeded(dir)
    if tmp_media_state.bytes <= TMP_MEDIA_MAX_BYTES then return end
    while tmp_media_state.bytes > TMP_MEDIA_TARGET_BYTES and #tmp_media_state.order > 0 do
        local old = table.remove(tmp_media_state.order, 1)
        local sz = tmp_media_state.sizes[old]
        if sz then
            os.remove(dir .. "/" .. old)
            tmp_media_state.sizes[old] = nil
            tmp_media_state.bytes = math.max(0, tmp_media_state.bytes - sz)
        end
    end
end

--- Ensure any media referenced by `html` is materialized in tmpfs (for Format 3 .zpak),
--- returning the `html_resource_directory` to pass to HtmlBoxWidget.
function Store:prepareMedia(html, pack)
    pack = pack or (pack_cache[self.pack_path] or {}).pack
    if not pack or pack.format ~= 3 or not pack._media_index then
        return self.media_dir
    end
    if not html or not html:find("src=", 1, true) then
        return self.media_dir
    end
    local dir = self.tmp_media_dir
    ensureTmpMediaDir(dir, pack.pack_id)

    local function materialize(name)
        if not name or name == "" or name:find("^https?://") or name:find("^data:") or name:sub(1, 1) == "/" then
            return
        end
        local dst = dir .. "/" .. name
        if tmp_media_state.sizes[name] or lfs.attributes(dst, "mode") then
            return
        end
        local entry = pack._media_index[name]
        if entry then
            local fh = self._zpak_fhs[entry.path]
            if not fh then
                local err
                fh, err = io.open(entry.path, "rb")
                if not fh then
                    logger.warn("ankireview: cannot open zpak:", err)
                    return
                end
                self._zpak_fhs[entry.path] = fh
            end
            fh:seek("set", entry.off)
            local comp = fh:read(entry.clen)
            if not comp or #comp < entry.clen then return end
            local ok, raw = pcall(zlib.zlib_uncompress, comp, entry.rlen)
            if not ok then
                logger.warn("ankireview: zpak decompress failed:", name, raw)
                return
            end
            local out = io.open(dst, "wb")
            if out then
                out:write(raw)
                out:close()
                tmp_media_state.sizes[name] = #raw
                tmp_media_state.bytes = tmp_media_state.bytes + #raw
                tmp_media_state.order[#tmp_media_state.order + 1] = name
                evictTmpMediaIfNeeded(dir)
            end
        else
            local src = self.media_dir .. "/" .. name
            if lfs.attributes(src, "mode") == "file" then
                local rc = ffi.C.symlink(src, dst)
                if rc == 0 then
                    tmp_media_state.sizes[name] = 0
                    tmp_media_state.order[#tmp_media_state.order + 1] = name
                else
                    local data = readFile(src)
                    if data then
                        local out = io.open(dst, "wb")
                        if out then
                            out:write(data); out:close()
                            tmp_media_state.sizes[name] = #data
                            tmp_media_state.bytes = tmp_media_state.bytes + #data
                            tmp_media_state.order[#tmp_media_state.order + 1] = name
                            evictTmpMediaIfNeeded(dir)
                        end
                    end
                end
            end
        end
    end

    for name in html:gmatch('src="([^"]+)"') do materialize(name) end
    for name in html:gmatch("src='([^']+)'") do materialize(name) end
    return dir
end

--- Parsed ack.json (cached until the file changes), and its mtime.
function Store:loadAck()
    local path = self.folder .. "/ack.json"
    local mtime = lfs.attributes(path, "modification")
    if self._ack and self._ack_mtime == mtime then return self._ack, mtime end
    local data = mtime and readFile(path)
    local ok, ack = pcall(rapidjson.decode, data or "")
    if not ok or type(ack) ~= "table" then ack = {} end
    local applied, skipped = {}, {}
    for _, id in ipairs(type(ack.applied) == "table" and ack.applied or {}) do applied[id] = true end
    for id, reason in pairs(type(ack.skipped) == "table" and ack.skipped or {}) do skipped[id] = reason end
    self._ack = { applied = applied, skipped = skipped, updated_at = ack.updated_at }
    self._ack_mtime = mtime
    return self._ack, mtime
end

--- All answers recorded on this device: list of entries, and {file = {entries}}.
function Store:loadEntries()
    local dir_mtime = lfs.attributes(self.reviews_dir, "modification")
    if self._entries and self._entries_rev == self.rev and self._entries_mtime == dir_mtime then
        return self._entries, self._entries_by_file
    end
    local all, by_file = {}, {}
    local session_file = self.session and self.session .. ".jsonl"
    if session_file then
        local list = {}
        for _, e in ipairs(self.session_entries) do
            list[#list + 1] = e
            all[#all + 1] = e
        end
        by_file[session_file] = list
    end
    if lfs.attributes(self.reviews_dir, "mode") == "directory" then
        for name in lfs.dir(self.reviews_dir) do
            if name:match("%.jsonl$") and name ~= session_file then
                local data = readFile(self.reviews_dir .. "/" .. name) or ""
                local list = {}
                for line in data:gmatch("[^\n]+") do
                    local ok, e = pcall(rapidjson.decode, line)
                    if ok and type(e) == "table" and e.id then
                        list[#list + 1] = e
                        all[#all + 1] = e
                    end
                end
                by_file[name] = list
            end
        end
    end
    self._entries, self._entries_by_file, self._entries_rev, self._entries_mtime = all, by_file, self.rev, dir_mtime
    return all, by_file
end

--- Entries the scheduler should replay locally: not applied in the pack, not skipped by the PC.
function Store:pendingEntries(pack, ack)
    local applied = {}
    for _, id in ipairs(pack.applied or {}) do applied[id] = true end
    local out = {}
    for _, e in ipairs((self:loadEntries())) do
        if not applied[e.id] and not ack.skipped[e.id] then out[#out + 1] = e end
    end
    return out
end

--- Return a shared cached Scheduler for (pack, ack, rev), avoiding full rebuilds across Home/Reviewer.
function Store:getScheduler(force_rebuild)
    local pack, err, detail = self:loadPack()
    if not pack then return nil, err, detail end
    local ack, ack_mtime = self:loadAck()
    local c = self._sched_cache
    if not force_rebuild and c and c.pack == pack and c.ack_mtime == ack_mtime and c.rev == self.rev then
        return c.sched, pack, ack
    end
    local Scheduler = require("ankireview_scheduler")
    local sched = Scheduler.new(pack, self:pendingEntries(pack, ack))
    self._sched_cache = { pack = pack, ack_mtime = ack_mtime, rev = self.rev, sched = sched }
    return sched, pack, ack
end

--- Keep the cached scheduler marked current after an in-place incremental answer().
function Store:syncScheduler(sched)
    if self._sched_cache and self._sched_cache.sched == sched then
        self._sched_cache.rev = self.rev
    end
end

function Store:invalidateScheduler()
    self._sched_cache = nil
end

--- Per-deck and total counts of cards available now, memoized on (pack, ack, local answers, minute).
function Store:counts(now)
    local sched, pack_or_err, detail_or_ack = self:getScheduler()
    if not sched then return nil, pack_or_err, detail_or_ack end
    local pack = pack_or_err
    local _, ack_mtime = self:loadAck()
    local key = string.format("%s|%s|%d|%d", tostring(pack), tostring(ack_mtime), self.rev, math.floor(now / 60))
    if self._counts_key ~= key then
        local per, total = sched:counts(now)
        self._counts_key, self._counts = key, { per = per, total = total }
    end
    return self._counts.per, self._counts.total, pack
end

function Store:startSession()
    util.makePath(self.reviews_dir)
    self.session = string.format("%s-%s", self.device_id, os.date("!%Y%m%dT%H%M%S"))
    self.session_entries = {}
    self.seq = 0
    self.dirty = false
    self.unflushed_count = 0
end

--- Write this session's answers to disk if they changed since the last flush.
function Store:flush()
    if not self.dirty then return true end
    local lines = {}
    for _, e in ipairs(self.session_entries) do lines[#lines + 1] = rapidjson.encode(e) end
    local path = self.reviews_dir .. "/" .. self.session .. ".jsonl"
    local ok, err
    if #lines == 0 then
        os.remove(path)
        ok = true
    else
        ok, err = atomicWrite(path, table.concat(lines, "\n") .. "\n")
    end
    if not ok then return nil, err end
    self.dirty = false
    self.unflushed_count = 0
    return true
end

function Store:flushIfNeeded(force)
    if not self.dirty then return true end
    if force or self.unflushed_count >= 10 then
        return self:flush()
    end
    return false
end

--- Record an answer in memory; flush() puts it on disk.
function Store:append(entry)
    self.seq = self.seq + 1
    entry.id = string.format("%s-%d", self.session, self.seq)
    self.session_entries[#self.session_entries + 1] = entry
    self.rev = self.rev + 1
    self.dirty = true
    self.unflushed_count = self.unflushed_count + 1
    return entry
end

--- The last answer of this session, if it can still be undone (the PC hasn't applied it yet).
function Store:lastUndoable(ack)
    local last = self.session_entries and self.session_entries[#self.session_entries]
    if last and not ack.applied[last.id] and not ack.skipped[last.id] then return last end
end

function Store:canUndo(ack)
    return self:lastUndoable(ack) ~= nil
end

--- Remove the last answer of this session; returns the removed entry (or nil).
function Store:undo()
    local last = self.session_entries and table.remove(self.session_entries)
    if not last then return nil end
    self.rev = self.rev + 1
    self.dirty = true
    self:flush()
    return last
end

--- Delete review logs whose answers the pack already reflects (or the PC rejected). Never the current session.
function Store:cleanup(pack, ack)
    local applied = {}
    for _, id in ipairs(pack.applied or {}) do applied[id] = true end
    local _, by_file = self:loadEntries()
    local removed = 0
    for name, list in pairs(by_file) do
        if not (self.session and name == self.session .. ".jsonl") then
            local done = true
            for _, e in ipairs(list) do
                if not applied[e.id] and not ack.skipped[e.id] then done = false; break end
            end
            if done then
                os.remove(self.reviews_dir .. "/" .. name)
                removed = removed + 1
            end
        end
    end
    if removed > 0 then self.rev = self.rev + 1 end
    return removed
end

--- Friendly explanation for a loadPack() error code.
function Store.errorText(code, detail, folder)
    local _ = require("gettext")
    local T = require("ffi/util").template
    if code == "missing" then
        return T(_("No card pack yet in %1.\n\nShare the 'anki-kindle' Syncthing folder with this Kindle and let Anki Desktop (with the Kindle review add-on) run once."), folder)
    elseif code == "syncing" then
        return _("Cards are still syncing from the PC. Try again in a minute.")
    elseif code == "format" then
        return T(_("This card pack uses a format this plugin doesn't know (%1). Update the plugin or the Anki add-on so both are current."), tostring(detail))
    end
    return T(_("The card pack could not be read (%1). It may still be syncing from the PC; try again in a minute."), tostring(detail))
end

--- Anki days since the pack was made (0 = made today).
function Store.packAge(pack, now)
    local Scheduler = require("ankireview_scheduler")
    return math.max(0, Scheduler.ankiDay(pack, now) - pack.today)
end

return Store
