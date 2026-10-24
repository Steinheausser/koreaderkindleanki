--[[--
Anki review: offline spaced-repetition reviews of cards exported by the Anki Desktop "kindle_review" add-on.

@module koplugin.ankireview
]]

local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local socket = require("socket")
local T = require("ffi/util").template
local _ = require("gettext")
local N_ = _.ngettext

local DEFAULT_FOLDER = "/mnt/us/anki-kindle"

local AnkiReview = WidgetContainer:extend{
    name = "ankireview",
    is_doc_only = false,
}

function AnkiReview:init()
    self.settings = G_reader_settings:readSetting("ankireview", {})
    if not self.settings.device_id then
        self.settings.device_id = string.format("%s-%x", (Device.model or "kindle"):gsub("[^%w]", ""), os.time())
        G_reader_settings:saveSetting("ankireview", self.settings)
    end
    self.ui.menu:registerToMainMenu(self)
end

function AnkiReview:folder()
    return self.settings.folder or DEFAULT_FOLDER
end

function AnkiReview:getStore()
    local Store = require("ankireview_store")
    local folder = self:folder()
    if not self.store or self.store.folder ~= folder then
        self.store = Store.new(folder, self.settings.device_id)
    end
    return self.store
end

function AnkiReview:showNoPack(err, detail)
    local Store = require("ankireview_store")
    UIManager:show(InfoMessage:new{ text = Store.errorText(err, detail, self:folder()) })
end

function AnkiReview:openReviewer(did, deck_name)
    local store = self:getStore()
    local pack, err, detail = store:loadPack()
    if not pack then return self:showNoPack(err, detail) end
    local Reviewer = require("ankireview_reviewer")
    UIManager:show(Reviewer:new{
        store = store,
        did = did,
        deck_name = deck_name,
        settings = self.settings,
    })
end

--- "  (cards N days old)" when the pack is from an earlier Anki day, else "".
local function staleSuffix(pack)
    local Store = require("ankireview_store")
    local age = Store.packAge(pack, socket.gettime())
    if age < 1 then return "" end
    return T(N_("  (cards 1 day old)", "  (cards %1 days old)", age), age)
end

function AnkiReview:deckItems()
    local store = self:getStore()
    local pack, err, detail = store:loadPack()
    if not pack then
        return {{
            text = _("No card pack yet"),
            keep_menu_open = true,
            callback = function() self:showNoPack(err, detail) end,
        }}
    end
    store:cleanup(pack, store:loadAck())
    local per, total = store:counts(socket.gettime())
    -- counts first, so long deck names can't push them out of sight
    local function label(name, c)
        return T(_("%1 · %2 · %3    %4"), c.new, c.learn, c.review, name)
    end
    local items = {{
        text = label(_("All decks"), total) .. "  " .. _("(new · learn · review)") .. staleSuffix(pack),
        callback = function() self:openReviewer(nil, nil) end,
        separator = true,
    }}
    local active, finished = {}, {}
    for did, d in pairs(pack.decks) do
        local c = per[tonumber(did)]
        table.insert(c and active or finished, { did = tonumber(did), name = d.name, c = c })
    end
    local function byName(a, b) return a.name < b.name end
    table.sort(active, byName)
    table.sort(finished, byName)
    for _i, d in ipairs(active) do
        table.insert(items, {
            text = label(d.name, d.c),
            callback = function() self:openReviewer(d.did, d.name) end,
        })
    end
    if #finished > 0 then
        local sub = {}
        for _i, d in ipairs(finished) do
            table.insert(sub, {
                text = d.name,
                callback = function() self:openReviewer(d.did, d.name) end,
            })
        end
        items[#items].separator = true
        table.insert(items, {
            text = T(_("Finished decks (%1)"), #finished),
            sub_item_table = sub,
        })
    end
    if #items == 1 then
        items[1].separator = nil
    end
    return items
end

function AnkiReview:statusText()
    local Store = require("ankireview_store")
    local store = self:getStore()
    local pack, err, detail = store:loadPack()
    if not pack then
        return T(_("Exchange folder: %1"), self:folder()) .. "\n\n" .. Store.errorText(err, detail, self:folder())
    end
    local ack = store:loadAck()
    local waiting = #store:pendingEntries(pack, ack)
    local skipped = 0
    for _ in pairs(ack.skipped) do skipped = skipped + 1 end
    local lines = {
        T(_("Exchange folder: %1"), self:folder()),
        T(_("Card pack from %1 (%2 cards)."), os.date("%Y-%m-%d %H:%M", math.floor(pack.generated_at / 1000)), #pack.cards),
    }
    local age = Store.packAge(pack, socket.gettime())
    if age >= 1 then
        table.insert(lines, T(N_("The cards are 1 day old: sync soon so Anki can send fresh ones.",
            "The cards are %1 days old: sync soon so Anki can send fresh ones.", age), age))
    end
    if store.pack_waiting == "syncing" then
        table.insert(lines, _("A newer card pack is still arriving from the PC."))
    elseif store.pack_waiting == "format" then
        table.insert(lines, _("A newer card pack arrived in a format this plugin doesn't know: update the plugin or the Anki add-on."))
    elseif store.pack_waiting then
        table.insert(lines, _("A newer card pack could not be read yet (it may still be syncing)."))
    end
    table.insert(lines, T(_("Answers not yet in Anki: %1"), waiting))
    if ack.updated_at then
        table.insert(lines, T(_("Anki last confirmed answers at %1."), os.date("%Y-%m-%d %H:%M", math.floor(ack.updated_at / 1000))))
    end
    if skipped > 0 then
        table.insert(lines, T(_("%1 answers were not applied (card changed elsewhere)."), skipped))
    end
    return table.concat(lines, "\n")
end

-- Talk to the Syncthing instance run by KOReader's Syncthing plugin (REST API on this device).
local SYNC_FOLDER_ID = "anki-kindle"
local SYNC_POLL = 2          -- seconds between status checks while syncing
local SYNC_START_MAX = 40    -- seconds to wait for Syncthing's API after starting it
local SYNC_FIND_PC_MAX = 90  -- seconds to look for the PC before giving up
local SYNC_ANKI_MAX = 60     -- seconds to wait, once answers are on the PC, for Anki to apply them and send cards
local SYNC_STOP_POLL = 10    -- seconds between idle checks before stopping the Syncthing we started
local SYNC_STOP_MAX = 900    -- give up stopping it (leave it running) if folders are still busy after this

-- "Speed up Syncthing": settings for a Kindle syncing with a PC on the same network. Retry the PC often, notice
-- our own changes within a second, skip relays / global discovery / NAT traversal (slow to set up, and they cost
-- the Kindle CPU and Wi-Fi time), don't run at low priority, and no permission bits (the Kindle's disk is FAT).
-- After each sync, the PC's address is also remembered so the next one connects straight away.
local FAST_OPTIONS = {
    reconnectionIntervalS = 10, relaysEnabled = false, globalAnnounceEnabled = false, natEnabled = false,
    setLowPriority = false,
}
local FAST_FOLDER = { fsWatcherEnabled = true, fsWatcherDelayS = 1, ignorePerms = true }

local function syncthingApi()
    local DataStorage = require("datastorage")
    local f = io.open(DataStorage:getSettingsDir() .. "/syncthing/config.xml", "r")
    if not f then return nil, _("Syncthing is not set up in KOReader.") end
    local xml = f:read("*a")
    f:close()
    local gui = xml:match("<gui.->(.-)</gui>") or ""
    local key = gui:match("<apikey>(.-)</apikey>")
    local port = (gui:match("<address>.-:(%d+)</address>")) or "8384"
    if not key then return nil, _("Could not read Syncthing's API key.") end
    return { base = "http://127.0.0.1:" .. port, key = key }
end

--- One REST call; `body` (a table) is sent as JSON. Returns the decoded reply ({} if empty), or nil + HTTP code
--- (or socket error such as "timeout" / "connection refused").
local function syncthingRequest(api, method, path, body)
    local http = require("socket.http")
    local ltn12 = require("ltn12")
    local rapidjson = require("rapidjson")
    local socketutil = require("socketutil")
    local out = {}
    local req = {
        url = api.base .. path,
        method = method,
        headers = { ["X-API-Key"] = api.key },
        sink = ltn12.sink.table(out),
    }
    if body then
        local data = rapidjson.encode(body)
        req.source = ltn12.source.string(data)
        req.headers["Content-Type"] = "application/json"
        req.headers["Content-Length"] = tostring(#data)
    end
    socketutil:set_timeout(3, 6)
    local _ok, code = http.request(req)
    socketutil:reset_timeout()
    if code ~= 200 then return nil, code end
    local text = table.concat(out)
    if text == "" then return {} end
    local ok, data = pcall(rapidjson.decode, text)
    return ok and data or {}
end

--- IDs of the devices (other than this Kindle) the exchange folder is shared with, or nil + HTTP code
--- (404: no such folder).
local function folderPeers(api)
    local folder, code = syncthingRequest(api, "GET", "/rest/config/folders/" .. SYNC_FOLDER_ID)
    if not folder then return nil, code end
    local me = (syncthingRequest(api, "GET", "/rest/system/status") or {}).myID
    local peers = {}
    for _i, d in ipairs(folder.devices or {}) do
        if d.deviceID and d.deviceID ~= me then table.insert(peers, d.deviceID) end
    end
    return peers
end

--- Store the connected PC's current IPv4 address in its device entry (ahead of "dynamic"), so Syncthing dials it
--- at once next time instead of waiting for LAN discovery. Replaces any fixed IPv4 address it had.
local function rememberAddress(api, device_id, conn)
    local ip, port = (conn.address or ""):match("^(%d+%.%d+%.%d+%.%d+):(%d+)$")
    if not ip then return false end
    -- when the PC dialed us, the port is its outgoing one: assume Syncthing's default listen port then
    if not (conn.type or ""):find("client", 1, true) then port = "22000" end
    local addr = "tcp://" .. ip .. ":" .. port
    local dev = syncthingRequest(api, "GET", "/rest/config/devices/" .. device_id)
    if not dev then return false end
    local addrs, dynamic = { addr }, false
    for _i, a in ipairs(dev.addresses or {}) do
        if a == "dynamic" then dynamic = true end
        if not a:match("^tcp4?://%d+%.%d+%.%d+%.%d+") then table.insert(addrs, a) end
    end
    if not dynamic then table.insert(addrs, "dynamic") end
    if (dev.addresses or {})[1] == addr and #addrs == #(dev.addresses or {}) then return true end
    return syncthingRequest(api, "PATCH", "/rest/config/devices/" .. device_id, { addresses = addrs }) ~= nil
end

--- Start Syncthing if it isn't running. Returns true when this call started it.
function AnkiReview:startSyncthing()
    -- KOReader registers plugins under their folder name (syncthing.koplugin -> self.ui.syncthing).
    local st_plugin = self.ui.syncthing
    if st_plugin and st_plugin.isRunning and st_plugin.start then
        if not st_plugin:isRunning() then
            logger.info("ankireview: starting Syncthing")
            st_plugin:start()
            return true
        end
    else
        logger.warn("ankireview: Syncthing plugin not found; cannot start it")
    end
    return false
end

--- True when every Syncthing folder (not just ours: Books shares this instance) is idle with nothing left to
--- receive, and every connected device that shares it has all we have.
local function allFoldersIdle(api, conns)
    local folders = syncthingRequest(api, "GET", "/rest/config/folders")
    if type(folders) ~= "table" then return false end
    for _i, f in ipairs(folders) do
        if not f.paused then
            local id = f.id or ""
            local status = syncthingRequest(api, "GET", "/rest/db/status?folder=" .. id)
            if not status or status.state ~= "idle" or (tonumber(status.needFiles) or 0) > 0
                    or (tonumber(status.needBytes) or 0) > 0 then
                return false
            end
            for _j, d in ipairs(f.devices or {}) do
                if d.deviceID and conns[d.deviceID] and conns[d.deviceID].connected then
                    local remote = syncthingRequest(api, "GET",
                        "/rest/db/completion?folder=" .. id .. "&device=" .. d.deviceID) or {}
                    if (tonumber(remote.completion) or 100) < 100 then return false end
                end
            end
        end
    end
    return true
end

-- The pending idle check that stops Syncthing. KOReader dofile()s this file again for every Reader and
-- FileManager, so it lives in package.loaded: a check scheduled by an old instance must be found by the new one.
local shared = package.loaded.ankireview_shared or {}
package.loaded.ankireview_shared = shared

--- Cancel a pending stopSyncthingWhenIdle(). Returns true if there was one (so "Sync with PC" started Syncthing).
function AnkiReview:cancelSyncthingStop()
    if shared.stop_watch then
        UIManager:unschedule(shared.stop_watch)
        shared.stop_watch = nil
        return true
    end
    return false
end

--- Stop the Syncthing that "Sync with PC" started (saves battery and Wi-Fi) once a device is connected and all
--- folders are idle, or once no device has connected for SYNC_FIND_PC_MAX since `since`. Leaves it running if
--- folders are still busy after SYNC_STOP_MAX.
function AnkiReview:stopSyncthingWhenIdle(api, since)
    local st_plugin = self.ui.syncthing
    -- stopPlugin() stops it without stop()'s "Syncthing stopped." popup (an e-ink refresh in the middle of reading)
    if not (st_plugin and st_plugin.isRunning and (st_plugin.stopPlugin or st_plugin.stop)) then return end
    self:cancelSyncthingStop()
    since = since or socket.gettime()
    local function check()
        shared.stop_watch = nil
        if not st_plugin:isRunning() then return end
        local conns = (syncthingRequest(api, "GET", "/rest/system/connections") or {}).connections or {}
        local connected = false
        for _id, c in pairs(conns) do
            if c.connected then connected = true end
        end
        local elapsed = socket.gettime() - since
        if connected and allFoldersIdle(api, conns) or not connected and elapsed > SYNC_FIND_PC_MAX then
            logger.info("ankireview: Syncthing has nothing left to sync; stopping it")
            if st_plugin.stopPlugin then st_plugin:stopPlugin(false) else st_plugin:stop() end
        elseif elapsed < SYNC_STOP_MAX then
            shared.stop_watch = check
            UIManager:scheduleIn(SYNC_STOP_POLL, check)
        else
            logger.info("ankireview: Syncthing folders still busy; leaving Syncthing running")
        end
    end
    check()
end

--- Start Syncthing if needed (it doesn't autostart by default) and call fn() once its API answers.
--- `progress(text)` shows what is going on; `fail(lines)` explains why it never answered.
function AnkiReview:withSyncthing(api, progress, fail, fn)
    self:startSyncthing()
    local started = socket.gettime()
    local function try()
        if syncthingRequest(api, "GET", "/rest/system/ping") then return fn() end
        if socket.gettime() - started > SYNC_START_MAX then
            logger.warn("ankireview: Syncthing API not answering")
            return fail{ _("Syncthing isn't responding."), "",
                         _("Start it from KOReader's Tools → Syncthing menu, then try again.") }
        end
        if progress(_("Starting Syncthing on the Kindle…")) ~= false then UIManager:scheduleIn(SYNC_POLL, try) end
    end
    try()
end

local function noFolderText()
    return { T(_("This Kindle's Syncthing has no folder with the ID '%1'."), SYNC_FOLDER_ID), "",
             _("In Syncthing, accept the folder your PC shares (its folder ID must be anki-kindle), then try again.") }
end

--- "Sync with PC": one message that follows the sync step by step (start Syncthing, find the PC, send answers,
--- receive cards) until both sides have the same files. If answers went to the PC, it then waits a while for Anki
--- there to apply them and send fresh cards, and ends with a summary.
function AnkiReview:syncNow()
    local api, err = syncthingApi()
    if not api then
        UIManager:show(InfoMessage:new{
            text = err .. "\n\n" .. _("Set up KOReader's Syncthing plugin (Tools → Syncthing) and pair it with your PC first."),
        })
        return
    end
    -- Did an earlier "Sync with PC" start Syncthing? Then this one owns it, and stops it when done.
    local ours = false
    if self.sync then
        ours = self.sync.ours
        self.sync.ours = false
        self.sync.stop()
    end
    ours = self:cancelSyncthingStop() or ours
    local store = self:getStore()
    local function pending()
        local pack = store:loadPack()
        return pack and #store:pendingEntries(pack, store:loadAck()) or 0
    end
    local sync = { started = socket.gettime(), answers = pending(), ours = ours }
    self.sync = sync

    -- Also when the user hides the message: if we started Syncthing, it is stopped once nothing is left to sync.
    function sync.stop()
        if sync.stopped then return end
        sync.stopped = true
        UIManager:unschedule(sync.poll)
        if sync.ours then self:stopSyncthingWhenIdle(api, sync.started) end
        if sync.msg then
            sync.msg.dismiss_callback = nil
            UIManager:close(sync.msg)
            sync.msg = nil
        end
        if self.sync == sync then self.sync = nil end
    end
    -- Replace the progress message (only when its text changes: every redraw is an e-ink refresh).
    -- Returns false once the user has closed it: Syncthing keeps syncing, we just stop following it.
    local function show(text)
        if sync.stopped then return false end
        if text == sync.text then return true end
        sync.text = text
        local old = sync.msg
        sync.msg = InfoMessage:new{
            text = text .. "\n\n" .. _("(Tap to hide: syncing carries on in the background.)"),
            dismiss_callback = function()
                sync.msg = nil
                sync.stop()
            end,
        }
        if old then
            old.dismiss_callback = nil
            UIManager:close(old)
        end
        UIManager:show(sync.msg)
        return true
    end
    local function fail(lines)
        sync.stop()
        UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n") })
    end
    local function again()
        UIManager:scheduleIn(SYNC_POLL, sync.poll)
    end

    local peers, delivered_at
    local function elapsed() return socket.gettime() - sync.started end
    function sync.poll()
        if sync.stopped then return end
        -- the PC connected?
        local conns = (syncthingRequest(api, "GET", "/rest/system/connections") or {}).connections or {}
        local pc
        for _i, id in ipairs(peers) do
            if conns[id] and conns[id].connected then pc = id end
        end
        if not pc then
            if elapsed() > SYNC_FIND_PC_MAX then
                return fail{
                    _("Couldn't reach your PC."), "",
                    _("Check that:"),
                    _("• the PC is on and Syncthing is running there"),
                    _("• the PC and the Kindle are on the same Wi-Fi network"),
                    _("• this Kindle is paired with the PC in Syncthing"), "",
                    _("Your answers are safe on the Kindle; sync again later."),
                }
            end
            local text = _("Looking for your PC…")
            if elapsed() > 20 then
                text = text .. "\n\n" .. _("Is the PC on, on the same Wi-Fi, with Syncthing running?")
            end
            if show(text) then again() end
            return
        end
        if sync.tuned == nil then
            sync.tuned = self.settings.syncthing_tuned and rememberAddress(api, pc, conns[pc]) or false
        end
        -- files still moving?
        local status = syncthingRequest(api, "GET", "/rest/db/status?folder=" .. SYNC_FOLDER_ID) or {}
        local remote = syncthingRequest(api, "GET",
            "/rest/db/completion?folder=" .. SYNC_FOLDER_ID .. "&device=" .. pc) or {}
        local need, global = tonumber(status.needBytes) or 0, tonumber(status.globalBytes) or 0
        local sent = tonumber(remote.completion) or 100
        local text
        if (tonumber(status.needFiles) or 0) > 0 or need > 0 then
            local pct = global > 0 and math.floor(math.max(0, 1 - need / global) * 10) * 10 or 0
            text = T(_("Receiving cards from your PC… %1%"), pct)
        elseif sent < 100 then
            text = T(_("Sending your answers to the PC… %1%"), math.floor(sent / 10) * 10)
        elseif status.state and status.state ~= "idle" then
            text = _("Connected to your PC. Checking for changes…")
        end
        if text then
            if show(text) then again() end
            return
        end
        -- in sync: answers still waiting for Anki?
        local waiting = pending()
        if waiting > 0 then
            delivered_at = delivered_at or socket.gettime()
            if socket.gettime() - delivered_at < SYNC_ANKI_MAX then
                local t = T(N_("Your answer is on the PC.", "Your %1 answers are on the PC.", waiting), waiting)
                    .. "\n" .. _("Waiting for Anki there to apply them and send fresh cards…")
                    .. "\n\n" .. _("(This needs Anki open on the PC.)")
                if show(t) then again() end
                return
            end
        end
        sync.stop()
        self:showSyncSummary(sync.answers, waiting)
    end

    if self:startSyncthing() then sync.ours = true end
    self:withSyncthing(api, show, fail, function()
        if sync.stopped then return end
        local code
        peers, code = folderPeers(api)
        if not peers then
            if code == 404 then return fail(noFolderText()) end
            peers = {}
        end
        -- Look at our folder now instead of waiting for the file watcher. Syncthing answers when the scan is
        -- done; a timeout just means it is still scanning.
        if not show(_("Checking the Kindle's files…")) then return end
        syncthingRequest(api, "POST", "/rest/db/scan?folder=" .. SYNC_FOLDER_ID)
        sync.poll()
    end)
end

--- End of "Sync with PC": what reached Anki, and the cards now on the Kindle.
function AnkiReview:showSyncSummary(answers_before, waiting)
    local Store = require("ankireview_store")
    local store = self:getStore()
    local lines = { _("Synced with your PC."), "" }
    local applied = answers_before - waiting
    if applied > 0 then
        table.insert(lines, T(N_("1 answer applied in Anki.", "%1 answers applied in Anki.", applied), applied))
    end
    if waiting > 0 then
        table.insert(lines, T(N_("1 answer is on the PC, waiting for Anki.", "%1 answers are on the PC, waiting for Anki.",
            waiting), waiting))
        table.insert(lines, _("Open Anki on the PC: it applies them within seconds and sends fresh cards. Sync again after that."))
    elseif answers_before == 0 then
        table.insert(lines, _("No answers to send."))
    end
    local per, total, pack = store:counts(socket.gettime())
    if per then
        table.insert(lines, "")
        table.insert(lines, T(_("Cards from %1: %2 new · %3 learn · %4 review due now."),
            os.date("%Y-%m-%d %H:%M", math.floor(pack.generated_at / 1000)), total.new, total.learn, total.review))
        if Store.packAge(pack, socket.gettime()) >= 1 and waiting == 0 then
            table.insert(lines, _("These cards are from an earlier day: open Anki on the PC so it sends today's cards."))
        end
    end
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = table.concat(lines, "\n"),
        icon = "notice-info",
        ok_text = _("Review now"),
        ok_callback = function() self:openReviewer(nil, nil) end,
        cancel_text = _("Close"),
    })
end

--- "Speed up Syncthing": apply FAST_OPTIONS / FAST_FOLDER to this Kindle's Syncthing, after asking.
function AnkiReview:tuneSyncthing()
    local api, err = syncthingApi()
    if not api then
        UIManager:show(InfoMessage:new{ text = err })
        return
    end
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = _([[Make Syncthing on this Kindle faster at syncing with your PC?

• Connect to the PC's last known address straight away, and retry every 10 s instead of every 60 s
• Send the Kindle's changes after 1 s instead of 10 s
• Turn off relays, global discovery and NAT traversal

Because of the last point, the Kindle then only syncs while it is on the same network as the PC (the usual setup). You can change these back in Syncthing's settings.]]),
        ok_text = _("Speed up"),
        ok_callback = function()
            local waiting_msg
            local function progress(text)
                if not waiting_msg then
                    waiting_msg = InfoMessage:new{ text = text }
                    UIManager:show(waiting_msg)
                end
            end
            local function done(lines)
                if waiting_msg then UIManager:close(waiting_msg) end
                UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n") })
            end
            self:withSyncthing(api, progress, done, function()
                local ok_opt = syncthingRequest(api, "PATCH", "/rest/config/options", FAST_OPTIONS)
                local ok_folder, code = syncthingRequest(api, "PATCH", "/rest/config/folders/" .. SYNC_FOLDER_ID, FAST_FOLDER)
                if code == 404 then return done(noFolderText()) end
                if not (ok_opt and ok_folder) then
                    return done{ _("Syncthing didn't accept the new settings."), "", _("Try again in a moment.") }
                end
                self.settings.syncthing_tuned = true
                G_reader_settings:saveSetting("ankireview", self.settings)
                if (syncthingRequest(api, "GET", "/rest/config/restart-required") or {}).requiresRestart then
                    syncthingRequest(api, "POST", "/rest/system/restart")
                end
                done{ _("Syncthing on this Kindle is set up for fast syncing."), "",
                      _("The PC's address is remembered at the end of the next sync, so later syncs connect at once.") }
            end)
        end,
    })
end

-- Our own tab in the top menu bar, right after Tools, in both the file browser and the reader.
local TAB_ITEMS = { "ankireview_review_all", "ankireview_decks", "----------------------------",
                    "ankireview_sync", "ankireview_status", "ankireview_font_size", "ankireview_button_size",
                    "----------------------------", "ankireview_sync_tune", "ankireview_folder" }

function AnkiReview:addTab()
    -- addToMainMenu runs before the menu is sorted, so the (shared, cached) order table can be extended here.
    local order = require(self.ui.document and "ui/elements/reader_menu_order" or "ui/elements/filemanager_menu_order")
    local buttons = order["KOMenu:menu_buttons"]
    for _i, id in ipairs(buttons) do
        if id == "ankireview" then return end
    end
    local pos = #buttons + 1
    for i, id in ipairs(buttons) do
        if id == "tools" then pos = i + 1 end
    end
    table.insert(buttons, pos, "ankireview")
    order.ankireview = TAB_ITEMS
end

function AnkiReview:addToMainMenu(menu_items)
    self:addTab()
    menu_items.ankireview = {
        -- Icons are looked up relative to KOReader's icon folders; this resolves to our own plugin folder.
        icon = self.path and self.path:sub(1, 1) ~= "/" and ("../../../" .. self.path .. "/appbar.ankireview")
            or "appbar.tools",
        text = _("Anki review"),
    }
    menu_items.ankireview_review_all = {
        text_func = function()
            local per, total, pack = self:getStore():counts(socket.gettime())
            if not per then return _("Review all decks (no cards yet)") end
            return T(_("Review all decks  —  %1 new · %2 learn · %3 review"), total.new, total.learn, total.review)
                .. staleSuffix(pack)
        end,
        callback = function() self:openReviewer(nil, nil) end,
    }
    menu_items.ankireview_decks = {
        text = _("Decks"),
        sub_item_table_func = function() return self:deckItems() end,
    }
    menu_items.ankireview_sync = {
        text = _("Sync with PC"),
        help_text = _([[Sends your answers to the PC and fetches fresh cards, through Syncthing (Wi-Fi is turned on if needed).

Anki must be open on the PC for your answers to be applied: it does that within seconds of them arriving, then sends a new set of cards, which this sync waits for.]]),
        keep_menu_open = true,
        callback = function()
            local NetworkMgr = require("ui/network/manager")
            NetworkMgr:runWhenOnline(function() self:syncNow() end)
        end,
    }
    menu_items.ankireview_status = {
        text = _("Status"),
        keep_menu_open = true,
        callback = function() UIManager:show(InfoMessage:new{ text = self:statusText() }) end,
    }
    menu_items.ankireview_font_size = {
        text_func = function()
            local Reviewer = require("ankireview_reviewer")
            return T(_("Card font size: %1"), Reviewer.fontSize(self.settings))
        end,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            local Reviewer = require("ankireview_reviewer")
            Reviewer.showFontSizeDialog(self.settings, function()
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end)
        end,
    }
    menu_items.ankireview_button_size = {
        text_func = function()
            local Reviewer = require("ankireview_reviewer")
            return T(_("Answer button height: %1 mm"), Reviewer.buttonMm(self.settings))
        end,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            local Reviewer = require("ankireview_reviewer")
            Reviewer.showButtonSizeDialog(self.settings, function()
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end)
        end,
    }
    menu_items.ankireview_sync_tune = {
        text = _("Speed up Syncthing on this Kindle"),
        checked_func = function() return self.settings.syncthing_tuned == true end,
        keep_menu_open = true,
        callback = function() self:tuneSyncthing() end,
    }
    menu_items.ankireview_folder = {
        text_func = function() return T(_("Exchange folder: %1"), self:folder()) end,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            local PathChooser = require("ui/widget/pathchooser")
            UIManager:show(PathChooser:new{
                select_file = false,
                path = lfs.attributes(self:folder(), "mode") == "directory" and self:folder() or "/mnt/us",
                onConfirm = function(path)
                    self.settings.folder = path
                    G_reader_settings:saveSetting("ankireview", self.settings)
                    if touchmenu_instance then touchmenu_instance:updateItems() end
                end,
            })
        end,
    }
end

return AnkiReview
