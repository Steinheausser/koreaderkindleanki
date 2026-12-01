-- Store tests with KOReader's libraries (rapidjson, lfs, ffi/zlib):
-- pack formats 1, 2, and 3 (.zbin / .zpak / state.zlib / tmpfs media), pack cache,
-- shared scheduler, counts memo, session log / debounced flush / undo / cleanup.
--   cd /mnt/us/koreader && ./luajit <this> <plugin dir> <scratch dir>
require("setupkoenv")
package.path = arg[1] .. "/?.lua;" .. package.path
local bit = require("bit")
local rapidjson = require("rapidjson")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")
local zlib = require("ffi/zlib")
local Store = require("ankireview_store")
local root = assert(arg[2], "usage: test_store.lua <plugin dir> <scratch dir>")

local failures, n = 0, 0
local function test(name, fn)
    n = n + 1
    local ok, err = pcall(fn)
    if ok then print("ok   " .. name) else failures = failures + 1; print("FAIL " .. name .. ": " .. tostring(err)) end
end
local function eq(a, b, msg)
    if a ~= b then error((msg or "") .. " expected " .. tostring(b) .. ", got " .. tostring(a), 2) end
end
local function write(path, data)
    local f = assert(io.open(path, "wb")); f:write(data); f:close()
end
local function packU32(v)
    return string.char(
        bit.band(v, 0xff),
        bit.band(bit.rshift(v, 8), 0xff),
        bit.band(bit.rshift(v, 16), 0xff),
        bit.band(bit.rshift(v, 24), 0xff)
    )
end

local bump = os.time() - 1000
local function touch(path)
    bump = bump + 1
    lfs.touch(path, bump, bump)
end

local CUTOFF = os.time() + 3600
local function makePack(id, fmt, html)
    local cards = {
        { cid = 1, nid = 1, did = 1, mid = "m", queue = 0, type = 0, new_pos = 1, q = html .. " Q1", a = html .. " Q1<hr id=answer>A1" },
        { cid = 2, nid = 2, did = 1, mid = "m", queue = 2, type = 2, due_day = 0, q = "Q2 ünïcødé", a = "Q2 ünïcødé<hr id=answer>A2" },
    }
    local pack = {
        format = fmt, pack_id = id, generated_at = os.time() * 1000, today = 10, day_cutoff = CUTOFF,
        applied = rapidjson.array({}), css = { m = ".card{}" },
        decks = { ["1"] = { name = "D", new_today = 5, rev_today = 5, new_per_day = 5, rev_per_day = 5,
                            learn_steps = { 60, 600 }, relearn_steps = { 600 } } },
        cards = cards,
    }
    local bin
    if fmt == 2 then
        local parts, off = {}, 0
        for _, c in ipairs(cards) do
            c.qo, c.ql = off, #c.q; table.insert(parts, c.q); off = off + #c.q
            c.ao, c.al = off, #c.a; table.insert(parts, c.a); off = off + #c.a
            c.q, c.a = nil, nil
        end
        pack.cards_file = "cards-" .. id .. ".bin"
        bin = table.concat(parts)
    end
    return pack, bin
end

local folder = root .. "/store-test"
local tmp_media = root .. "/store-tmp-media"
os.execute("rm -rf '" .. folder .. "' '" .. tmp_media .. "'")
util.makePath(folder .. "/pack/media")
local pack_path = folder .. "/pack/pack.json"

test("no pack: 'missing', and no reviews folder is created", function()
    local s = Store.new(folder, "dev", tmp_media)
    local p, err = s:loadPack()
    eq(p, nil); eq(err, "missing")
    eq(lfs.attributes(folder .. "/reviews"), nil)
    local text = Store.errorText(err, nil, folder)
    assert(text:find("No card pack yet", 1, true))
end)

test("format 1 pack: card HTML from the fields", function()
    local pack = makePack("100", 1, "one")
    write(pack_path, rapidjson.encode(pack)); touch(pack_path)
    local s = Store.new(folder, "dev", tmp_media)
    local p = assert(s:loadPack())
    eq(p.format, 1)
    local q, a = s:cardHtml(p.cards[2], p)
    eq(q, "Q2 ünïcødé"); eq(a, "Q2 ünïcødé<hr id=answer>A2")
    eq(Store.new(folder, "other", tmp_media):loadPack(), p, "parsed pack shared between Store instances")
end)

test("format 2 pack.json before its cards file: old pack stays, then the new one is used", function()
    local s = Store.new(folder, "dev", tmp_media)
    local old = assert(s:loadPack())
    local pack, bin = makePack("200", 2, "two")
    write(pack_path, rapidjson.encode(pack)); touch(pack_path)
    eq(s:loadPack(), old, "keeps the loaded pack")
    eq(s.pack_waiting, "syncing")
    write(folder .. "/pack/cards-200.bin", bin:sub(1, 10))
    eq(s:loadPack(), old, "partial cards file: still the old pack")
    write(folder .. "/pack/cards-200.bin", bin)
    local p = assert(s:loadPack())
    eq(p.pack_id, "200"); eq(s.pack_waiting, false)
    local q, a = s:cardHtml(p.cards[1], p)
    eq(q, "two Q1"); eq(a, "two Q1<hr id=answer>A1")
    q, a = s:cardHtml(p.cards[2], p)
    eq(q, "Q2 ünïcødé"); eq(a, "Q2 ünïcødé<hr id=answer>A2")
    s:closeHandles()
end)

test("format 3 pack: state.zlib, zbin blocks, zpak tmpfs media, partial sync safety", function()
    local f3 = root .. "/store-f3"
    os.execute("rm -rf '" .. f3 .. "' '" .. tmp_media .. "'")
    util.makePath(f3 .. "/pack/media")
    write(f3 .. "/pack/media/pic.png", "PNGDATA")

    local q1 = 'Hello <img src="math-abc.svg"> <img src="pic.png">'
    local a1 = 'Answer üñîçødé'
    local raw_blk = q1 .. a1
    local comp_blk = zlib.zlib_compress(raw_blk)
    local zbin_hdr = "AKC1" .. packU32(1) .. packU32(8 + 12) .. packU32(#comp_blk) .. packU32(#raw_blk)
    local zbin_name = "cards-1-deadbeef.zbin"
    local zbin_bytes = zbin_hdr .. comp_blk
    write(f3 .. "/pack/" .. zbin_name, zbin_bytes)

    local svg_raw = "<svg><rect/></svg>"
    local svg_comp = zlib.zlib_compress(svg_raw)
    local zpak_idx_raw = rapidjson.encode({ { "math-abc.svg", 0, #svg_comp, #svg_raw } })
    local zpak_idx_comp = zlib.zlib_compress(zpak_idx_raw)
    local zpak_hdr = "AKM1" .. packU32(1) .. packU32(#zpak_idx_comp) .. packU32(#zpak_idx_raw)
    local zpak_name = "math-00-cafebabe.zpak"
    local zpak_bytes = zpak_hdr .. zpak_idx_comp .. svg_comp

    local state_obj = {
        dids = { 1 },
        mids = { "m" },
        labels = { { "<1m", "<6m", "<10m", "4d" } },
        cards = {
            { 101, 201, 0, 0, 0, 0, 0, 1, 0, 0, 0, #q1, #q1, #a1 },
        },
    }
    local state_raw = rapidjson.encode(state_obj)
    local state_comp = zlib.zlib_compress(state_raw)
    write(f3 .. "/pack/state.zlib", state_comp)

    local pack3 = {
        format = 3, pack_id = "300", generated_at = os.time() * 1000, today = 10, day_cutoff = CUTOFF,
        applied = rapidjson.array({}), css = { m = ".card{}" },
        decks = { ["1"] = { name = "D", new_today = 5, rev_today = 5, new_per_day = 5, rev_per_day = 5,
                            learn_steps = { 60, 600 }, relearn_steps = { 600 } } },
        state_file = "state.zlib", state_raw_len = #state_raw, state_hash = "12345678",
        card_bundles = { ["1"] = { file = zbin_name, size = #zbin_bytes } },
        media_bundles = { { file = zpak_name, size = #zpak_bytes } },
    }
    write(f3 .. "/pack/pack.json", rapidjson.encode(pack3)); touch(f3 .. "/pack/pack.json")

    local s = Store.new(f3, "dev", tmp_media)
    -- Missing zpak -> syncing
    local p, err = s:loadPack()
    eq(p, nil); eq(err, "syncing")

    -- Partial zpak -> syncing
    write(f3 .. "/pack/" .. zpak_name, zpak_bytes:sub(1, 10))
    p, err = s:loadPack()
    eq(p, nil); eq(err, "syncing")

    -- Complete zpak -> loads cleanly
    write(f3 .. "/pack/" .. zpak_name, zpak_bytes)
    p, err = s:loadPack()
    assert(p, tostring(err))
    eq(p.format, 3)
    eq(#p.cards, 1)
    eq(p.cards[1].did, 1)
    eq(p.cards[1].labels[4], "4d")

    local q, a = s:cardHtml(p.cards[1], p)
    eq(q, q1); eq(a, a1)
    local mdir = s:prepareMedia(q, p)
    eq(mdir, tmp_media)
    local fsvg = assert(io.open(tmp_media .. "/math-abc.svg", "rb"))
    eq(fsvg:read("*a"), svg_raw); fsvg:close()
    local fpng = assert(io.open(tmp_media .. "/pic.png", "rb"))
    eq(fpng:read("*a"), "PNGDATA"); fpng:close()
    s:closeHandles()
    os.execute("rm -rf '" .. f3 .. "' '" .. tmp_media .. "'")
end)

test("session log, shared scheduler, debounced flush, undo, cleanup", function()
    local s = Store.new(folder, "dev", tmp_media)
    local p = assert(s:loadPack())
    local now = os.time()
    local per, total = s:counts(now)
    eq(total.new, 1); eq(total.review, 1)
    local sched1 = assert(s:getScheduler())
    eq(s:getScheduler(), sched1, "scheduler cached across calls")
    s:startSession()
    eq(lfs.attributes(folder .. "/reviews", "mode"), "directory")
    local e = assert(s:append{ cid = 2, rating = 3, answered_at_ms = now * 1000, taken_ms = 1000, pack_id = p.pack_id })
    eq(s:flushIfNeeded(false), false, "single answer deferred by flushIfNeeded(false)")
    local _, total2 = s:counts(now)
    eq(total2.review, 0, "memo invalidated by a new answer")
    eq(s:undo(), e)
    eq(s:undo(), nil)
    local _, total3 = s:counts(now)
    eq(total3.review, 1, "memo invalidated by undo")
    write(folder .. "/reviews/old.jsonl", rapidjson.encode({ id = "old-1", cid = 1, rating = 3, answered_at_ms = 1 }) .. "\n")
    local e2 = s:append{ cid = 1, rating = 3, answered_at_ms = now * 1000, taken_ms = 1, pack_id = p.pack_id }
    p.applied = { "old-1" }
    eq(s:cleanup(p, s:loadAck()), 1)
    assert(s:flush())
    local other = Store.new(folder, "dev", tmp_media)
    local on_disk = other:loadEntries()
    eq(#on_disk, 1); eq(on_disk[1].id, e2.id)
end)

os.execute("rm -rf '" .. folder .. "' '" .. tmp_media .. "'")
print(string.format("%d/%d passed", n - failures, n))
os.exit(failures == 0 and 0 or 1)
