--[[--
Non-janky Syncthing sync controller & persistent SyncOverlay for Anki review.

Features:
  - Single persistent SyncOverlay updated in-place via "ui" refresh (no close/reopen flicker)
  - 4-step live checklist + ProgressWidget bar
  - Tighter local REST socket timeouts (1.5s / 2.5s) on 127.0.0.1
  - Flushes buffered answers before scanning, remembers PC LAN address, stops Syncthing when idle
]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local ProgressWidget = require("ui/widget/progresswidget")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Ui = require("ankireview_ui")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local logger = require("logger")
local socket = require("socket")
local T = require("ffi/util").template
local _ = require("gettext")
local N_ = _.ngettext
local Screen = Device.screen

local Sync = {}

local SYNC_FOLDER_ID = "anki-kindle"
local SYNC_POLL = 2
local SYNC_START_MAX = 40
local SYNC_FIND_PC_MAX = 90
local SYNC_ANKI_MAX = 60
local SYNC_STOP_POLL = 10
local SYNC_STOP_MAX = 900

local FAST_OPTIONS = {
    reconnectionIntervalS = 10,
    setLowPriority = false,
}
local FAST_FOLDER = {
    fsWatcherEnabled = true,
    fsWatcherDelayS = 1,
    ignorePerms = true,
}

local TAILSCALE_CTL = "/mnt/us/tailscale/tailscale-ctl.sh"

function Sync.ensureTailscale()
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(TAILSCALE_CTL, "mode") == "file" then
        os.execute("sh '" .. TAILSCALE_CTL .. "' ensure >/dev/null 2>&1 &")
    end
end

local shared = package.loaded.ankireview_shared or {}
package.loaded.ankireview_shared = shared

--------------------------------------------------------------------------------
-- Persistent SyncOverlay widget
--------------------------------------------------------------------------------

local STEPS = {
    _("Start Wi-Fi & Syncthing"),
    _("Connect to PC"),
    _("Send answers"),
    _("Receive fresh cards"),
}

local SyncOverlay = InputContainer:extend{
    title = _("Syncing with PC"),
    step = 1,          -- 1..4 (5 = all done)
    pct = 0.05,
    status_text = "",
    mode = "running",  -- "running", "done", "failed"
    on_hide = nil,
    on_review = nil,
    on_close = nil,
}

function SyncOverlay:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.box_w = math.min(Screen:scaleBySize(360), self.dimen.w - Screen:scaleBySize(36))
    if Device:hasKeys() then
        self.key_events.Close = { { Device.input.group.Back } }
    end
    if Device:isTouchDevice() then
        self.ges_events.TapOutside = {
            GestureRange:new{ ges = "tap", range = function() return self.dimen end },
        }
    end
    self:_build()
end

function SyncOverlay:_build()
    local pad = Screen:scaleBySize(16)
    local bsize = Size.border.window
    local inner_w = self.box_w - 2 * pad - 2 * bsize

    local title_w = TextWidget:new{
        text = self.mode == "done" and _("Sync Complete")
            or (self.mode == "failed" and _("Sync Failed") or self.title),
        face = Font:getFace("cfont", 22),
        bold = true,
        fgcolor = Blitbuffer.COLOR_BLACK,
        max_width = inner_w,
    }

    local steps_group = VerticalGroup:new{ align = "left" }
    local icon_w = Screen:scaleBySize(22)
    for i, label in ipairs(STEPS) do
        local is_done = self.step > i or self.mode == "done"
        local is_cur = self.step == i and self.mode == "running"
        local icon = is_done and "✓" or (is_cur and "▸" or "○")
        local fg = (is_done or is_cur) and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_GRAY_7
        steps_group[#steps_group + 1] = HorizontalGroup:new{
            align = "center",
            CenterContainer:new{
                dimen = Geom:new{ w = icon_w, h = Screen:scaleBySize(24) },
                TextWidget:new{
                    text = icon,
                    face = Font:getFace("cfont", 18),
                    bold = is_cur or is_done,
                    fgcolor = fg,
                },
            },
            HorizontalSpan:new{ width = Screen:scaleBySize(6) },
            TextWidget:new{
                text = string.format("%d. %s", i, label),
                face = Font:getFace("cfont", 17),
                bold = is_cur,
                fgcolor = fg,
                max_width = inner_w - icon_w - Screen:scaleBySize(6),
            },
        }
        if i < #STEPS then
            steps_group[#steps_group + 1] = VerticalSpan:new{ width = Screen:scaleBySize(4) }
        end
    end

    local prog = ProgressWidget:new{
        width = inner_w,
        height = Screen:scaleBySize(10),
        margin_h = 0,
        margin_v = 0,
        radius = Screen:scaleBySize(4),
        bordersize = Size.border.thin,
        bordercolor = Blitbuffer.COLOR_DARK_GRAY,
        bgcolor = Blitbuffer.COLOR_WHITE,
        fillcolor = Blitbuffer.COLOR_BLACK,
        percentage = math.max(0, math.min(1, self.pct or 0)),
    }

    local status_w = TextBoxWidget:new{
        text = self.status_text or "",
        face = Font:getFace("cfont", 17),
        width = inner_w,
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
    }

    local btn_h = math.max(Screen:scaleBySize(46), Ui.mmToPx(10))
    local buttons_row
    if self.mode == "running" then
        buttons_row = Ui.FastButton:new{
            text = _("Hide (keep syncing)"),
            width = inner_w,
            height = btn_h,
            font_size = 18,
            callback = function()
                if self.on_hide then self.on_hide() end
            end,
        }
    elseif self.mode == "done" then
        local gap = Screen:scaleBySize(8)
        local w1 = math.floor((inner_w - gap) * 0.6)
        local w2 = inner_w - gap - w1
        buttons_row = HorizontalGroup:new{
            align = "center",
            Ui.FastButton:new{
                text = _("Start Reviewing"),
                width = w1,
                height = btn_h,
                font_size = 19,
                primary = true,
                callback = function()
                    if self.on_review then self.on_review() end
                end,
            },
            HorizontalSpan:new{ width = gap },
            Ui.FastButton:new{
                text = _("Close"),
                width = w2,
                height = btn_h,
                font_size = 19,
                callback = function()
                    if self.on_close then self.on_close() end
                end,
            },
        }
    else
        buttons_row = Ui.FastButton:new{
            text = _("Close"),
            width = inner_w,
            height = btn_h,
            font_size = 19,
            primary = true,
            callback = function()
                if self.on_close then self.on_close() end
            end,
        }
    end

    local card = FrameContainer:new{
        width = self.box_w,
        padding = pad,
        margin = 0,
        bordersize = bsize,
        radius = Screen:scaleBySize(10),
        color = Blitbuffer.COLOR_BLACK,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "left",
            title_w,
            VerticalSpan:new{ width = Screen:scaleBySize(8) },
            LineWidget:new{ dimen = Geom:new{ w = inner_w, h = Size.line.thin }, background = Blitbuffer.COLOR_GRAY_B },
            VerticalSpan:new{ width = Screen:scaleBySize(12) },
            steps_group,
            VerticalSpan:new{ width = Screen:scaleBySize(12) },
            prog,
            VerticalSpan:new{ width = Screen:scaleBySize(10) },
            status_w,
            VerticalSpan:new{ width = Screen:scaleBySize(14) },
            buttons_row,
        },
    }
    self.card = card
    self[1] = CenterContainer:new{
        dimen = self.dimen,
        card,
    }
end

function SyncOverlay:updateState(opts)
    local step = opts.step or self.step
    local pct = opts.pct or self.pct
    local txt = opts.status_text ~= nil and opts.status_text or self.status_text
    local mode = opts.mode or self.mode
    if step == self.step and math.abs(pct - self.pct) < 0.01 and txt == self.status_text and mode == self.mode then
        return
    end
    self.step, self.pct, self.status_text, self.mode = step, pct, txt, mode
    self:_build()
    local region = (self.card and self.card.dimen and self.card.dimen.w > 0) and self.card.dimen or self.dimen
    UIManager:setDirty(self, function() return "ui", region end)
end

function SyncOverlay:onTapOutside(_arg, ges)
    if self.card and self.card.dimen and ges and ges.pos and self.card.dimen:contains(ges.pos) then
        return true
    end
    self:onClose()
    return true
end

function SyncOverlay:onClose()
    if self.mode == "running" then
        if self.on_hide then self.on_hide() end
    else
        if self.on_close then self.on_close() end
    end
    return true
end

Sync.SyncOverlay = SyncOverlay

--------------------------------------------------------------------------------
-- Syncthing REST helpers
--------------------------------------------------------------------------------

function Sync.syncthingApi()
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

function Sync.syncthingRequest(api, method, path, body)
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
    socketutil:set_timeout(1.5, 2.5)
    local _ok, code = http.request(req)
    socketutil:reset_timeout()
    if code ~= 200 then return nil, code end
    local text = table.concat(out)
    if text == "" then return {} end
    local ok, data = pcall(rapidjson.decode, text)
    return ok and data or {}
end

local function folderPeers(api)
    local folder, code = Sync.syncthingRequest(api, "GET", "/rest/config/folders/" .. SYNC_FOLDER_ID)
    if not folder then return nil, code end
    local me = (Sync.syncthingRequest(api, "GET", "/rest/system/status") or {}).myID
    local peers = {}
    for _, d in ipairs(folder.devices or {}) do
        if d.deviceID and d.deviceID ~= me then peers[#peers + 1] = d.deviceID end
    end
    return peers
end

local function rememberAddress(api, device_id, conn)
    local ip, port = (conn.address or ""):match("^(%d+%.%d+%.%d+%.%d+):(%d+)$")
    if not ip then return false end
    if not (conn.type or ""):find("client", 1, true) then port = "22000" end
    local addr = "tcp://" .. ip .. ":" .. port
    local dev = Sync.syncthingRequest(api, "GET", "/rest/config/devices/" .. device_id)
    if not dev then return false end
    local addrs, dynamic = { addr }, false
    for _, a in ipairs(dev.addresses or {}) do
        if a == "dynamic" then dynamic = true end
        if not a:match("^tcp4?://%d+%.%d+%.%d+%.%d+") then addrs[#addrs + 1] = a end
    end
    if not dynamic then addrs[#addrs + 1] = "dynamic" end
    if (dev.addresses or {})[1] == addr and #addrs == #(dev.addresses or {}) then return true end
    return Sync.syncthingRequest(api, "PATCH", "/rest/config/devices/" .. device_id, { addresses = addrs }) ~= nil
end

local function allFoldersIdle(api, conns)
    local folders = Sync.syncthingRequest(api, "GET", "/rest/config/folders")
    if type(folders) ~= "table" then return false end
    for _, f in ipairs(folders) do
        if not f.paused then
            local id = f.id or ""
            local status = Sync.syncthingRequest(api, "GET", "/rest/db/status?folder=" .. id)
            if not status or status.state ~= "idle" or (tonumber(status.needFiles) or 0) > 0
                    or (tonumber(status.needBytes) or 0) > 0 then
                return false
            end
            for _, d in ipairs(f.devices or {}) do
                if d.deviceID and conns[d.deviceID] and conns[d.deviceID].connected then
                    local remote = Sync.syncthingRequest(api, "GET",
                        "/rest/db/completion?folder=" .. id .. "&device=" .. d.deviceID) or {}
                    if (tonumber(remote.completion) or 100) < 100 then return false end
                end
            end
        end
    end
    return true
end

function Sync.startSyncthing(ui)
    local st_plugin = ui and ui.syncthing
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

function Sync.cancelSyncthingStop()
    if shared.stop_watch then
        UIManager:unschedule(shared.stop_watch)
        shared.stop_watch = nil
        return true
    end
    return false
end

function Sync.stopSyncthingWhenIdle(ui, api, since)
    local st_plugin = ui and ui.syncthing
    if not (st_plugin and st_plugin.isRunning and (st_plugin.stopPlugin or st_plugin.stop)) then return end
    Sync.cancelSyncthingStop()
    since = since or socket.gettime()
    local function check()
        shared.stop_watch = nil
        if not st_plugin:isRunning() then return end
        local conns = (Sync.syncthingRequest(api, "GET", "/rest/system/connections") or {}).connections or {}
        local connected = false
        for _, c in pairs(conns) do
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

function Sync.withSyncthing(ui, api, progress, fail, fn)
    Sync.startSyncthing(ui)
    local started = socket.gettime()
    local function try()
        if Sync.syncthingRequest(api, "GET", "/rest/system/ping") then return fn() end
        if socket.gettime() - started > SYNC_START_MAX then
            logger.warn("ankireview: Syncthing API not answering")
            return fail{
                _("Syncthing isn't responding."),
                _("Start it from KOReader's Tools → Syncthing menu, then try again."),
            }
        end
        if progress(_("Starting Syncthing on the Kindle…")) ~= false then
            UIManager:scheduleIn(SYNC_POLL, try)
        end
    end
    try()
end

local function noFolderText()
    return {
        T(_("This Kindle's Syncthing has no folder with the ID '%1'."), SYNC_FOLDER_ID),
        _("In Syncthing, accept the folder your PC shares (its folder ID must be anki-kindle), then try again."),
    }
end

--------------------------------------------------------------------------------
-- Guided Sync Workflow
--------------------------------------------------------------------------------

function Sync.run(ctx)
    local api, err = Sync.syncthingApi()
    if not api then
        UIManager:show(InfoMessage:new{
            text = err .. "\n\n" .. _("Set up KOReader's Syncthing plugin (Tools → Syncthing) and pair it with your PC first."),
        })
        return
    end

    local store = ctx.store
    -- Always flush any buffered answers before Syncthing scans!
    store:flush()

    local ours = false
    if ctx.active_sync then
        ours = ctx.active_sync.ours
        ctx.active_sync.ours = false
        ctx.active_sync.stop(true)
    end
    ours = Sync.cancelSyncthingStop() or ours

    local function pendingCount()
        local pack = store:loadPack()
        return pack and #store:pendingEntries(pack, store:loadAck()) or 0
    end

    local sync = {
        started = socket.gettime(),
        answers = pendingCount(),
        ours = ours,
    }
    ctx.active_sync = sync

    local overlay
    local function closeOverlay()
        if overlay then
            UIManager:close(overlay, "ui")
            overlay = nil
        end
    end

    function sync.stop(silent_close)
        if sync.stopped then return end
        sync.stopped = true
        UIManager:unschedule(sync.poll)
        if sync.ours then Sync.stopSyncthingWhenIdle(ctx.ui, api, sync.started) end
        if silent_close then closeOverlay() end
        if ctx.active_sync == sync then ctx.active_sync = nil end
    end

    overlay = SyncOverlay:new{
        step = 1,
        pct = 0.08,
        status_text = _("Starting Syncthing on the Kindle…"),
        mode = "running",
        on_hide = function()
            sync.stop(true)
        end,
        on_review = function()
            closeOverlay()
            if ctx.on_review then ctx.on_review() end
        end,
        on_close = function()
            closeOverlay()
            if ctx.on_done then ctx.on_done() end
        end,
    }
    UIManager:show(overlay)

    local function fail(lines)
        sync.stop(false)
        overlay:updateState{
            mode = "failed",
            pct = 0,
            status_text = table.concat(lines, "\n"),
        }
    end

    local function again()
        UIManager:scheduleIn(SYNC_POLL, sync.poll)
    end

    local peers, delivered_at
    local function elapsed() return socket.gettime() - sync.started end

    function sync.poll()
        if sync.stopped then return end
        local conns = (Sync.syncthingRequest(api, "GET", "/rest/system/connections") or {}).connections or {}
        local pc
        for _, id in ipairs(peers) do
            if conns[id] and conns[id].connected then pc = id end
        end
        if not pc then
            if elapsed() > SYNC_FIND_PC_MAX then
                return fail{
                    _("Couldn't reach your PC."),
                    _("Check that your PC is on, on the same Wi-Fi, with Syncthing running and paired."),
                    _("Your answers are safe on the Kindle; sync again later."),
                }
            end
            local txt = _("Looking for your PC on local Wi-Fi…")
            if elapsed() > 20 then
                txt = _("Still looking for your PC… Ensure Anki & Syncthing are running there.")
            end
            overlay:updateState{ step = 2, pct = 0.22, status_text = txt }
            again()
            return
        end

        if sync.tuned == nil then
            sync.tuned = ctx.settings.syncthing_tuned and rememberAddress(api, pc, conns[pc]) or false
        end

        local status = Sync.syncthingRequest(api, "GET", "/rest/db/status?folder=" .. SYNC_FOLDER_ID) or {}
        local remote = Sync.syncthingRequest(api, "GET",
            "/rest/db/completion?folder=" .. SYNC_FOLDER_ID .. "&device=" .. pc) or {}
        local need, global = tonumber(status.needBytes) or 0, tonumber(status.globalBytes) or 0
        local sent = tonumber(remote.completion) or 100

        if (tonumber(status.needFiles) or 0) > 0 or need > 0 then
            local ratio = global > 0 and math.max(0, 1 - need / global) or 0
            local pct_int = math.floor(ratio * 100)
            overlay:updateState{
                step = 4,
                pct = 0.65 + 0.30 * ratio,
                status_text = T(_("Receiving cards from PC… %1%"), pct_int),
            }
            again()
            return
        elseif sent < 100 then
            local pct_int = math.floor(sent)
            overlay:updateState{
                step = 3,
                pct = 0.35 + 0.25 * (sent / 100),
                status_text = T(_("Sending your answers to PC… %1%"), pct_int),
            }
            again()
            return
        elseif status.state and status.state ~= "idle" then
            overlay:updateState{
                step = 3,
                pct = 0.35,
                status_text = _("Connected to PC. Checking for changes…"),
            }
            again()
            return
        end

        local waiting = pendingCount()
        if waiting > 0 then
            delivered_at = delivered_at or socket.gettime()
            if socket.gettime() - delivered_at < SYNC_ANKI_MAX then
                local txt = T(N_("1 answer on PC. Waiting for Anki to apply…",
                    "%1 answers on PC. Waiting for Anki to apply…", waiting), waiting)
                overlay:updateState{ step = 4, pct = 0.65, status_text = txt }
                again()
                return
            end
        end

        sync.stop(false)
        store:invalidateScheduler()
        local Store = require("ankireview_store")
        local lines = {}
        local applied = sync.answers - waiting
        if applied > 0 then
            lines[#lines + 1] = T(N_("1 answer applied in Anki.", "%1 answers applied in Anki.", applied), applied)
        elseif waiting > 0 then
            lines[#lines + 1] = T(N_("1 answer on PC waiting for Anki.", "%1 answers on PC waiting for Anki.", waiting), waiting)
        else
            lines[#lines + 1] = _("No answers to send.")
        end
        local per, total, pack = store:counts(socket.gettime())
        if per and pack then
            lines[#lines + 1] = T(_("Due now: %1 new · %2 learn · %3 review"), total.new, total.learn, total.review)
            if Store.packAge(pack, socket.gettime()) >= 1 and waiting == 0 then
                lines[#lines + 1] = _("Cards are from an earlier day: open Anki on PC to refresh.")
            end
        end
        overlay:updateState{
            mode = "done",
            step = 5,
            pct = 1.0,
            status_text = table.concat(lines, "\n"),
        }
        if ctx.on_done then ctx.on_done() end
    end

    Sync.ensureTailscale()
    if Sync.startSyncthing(ctx.ui) then sync.ours = true end
    Sync.withSyncthing(ctx.ui, api,
        function(txt)
            if sync.stopped then return false end
            overlay:updateState{ step = 1, pct = 0.12, status_text = txt }
            return true
        end,
        fail,
        function()
            if sync.stopped then return end
            local code
            peers, code = folderPeers(api)
            if not peers then
                if code == 404 then return fail(noFolderText()) end
                peers = {}
            end
            overlay:updateState{ step = 2, pct = 0.20, status_text = _("Checking Kindle files…") }
            Sync.syncthingRequest(api, "POST", "/rest/db/scan?folder=" .. SYNC_FOLDER_ID)
            sync.poll()
        end)
end

function Sync.tuneSyncthing(ui, settings, on_tuned)
    local api, err = Sync.syncthingApi()
    if not api then
        UIManager:show(InfoMessage:new{ text = err })
        return
    end
    UIManager:show(ConfirmBox:new{
        text = _([[Make Syncthing on this Kindle faster at syncing with your PC / Kubuntu?

• Connect to known LAN and Tailscale addresses straight away, and retry every 10 s instead of every 60 s
• Send the Kindle's changes after 1 s instead of 10 s
• Ignore FAT32 permissions and keep remote/Tailscale sync enabled

You can change these back in Syncthing's settings.]]),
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
            Sync.withSyncthing(ui, api, progress, done, function()
                local ok_opt = Sync.syncthingRequest(api, "PATCH", "/rest/config/options", FAST_OPTIONS)
                local ok_folder, code = Sync.syncthingRequest(api, "PATCH", "/rest/config/folders/" .. SYNC_FOLDER_ID, FAST_FOLDER)
                if code == 404 then return done(noFolderText()) end
                if not (ok_opt and ok_folder) then
                    return done{ _("Syncthing didn't accept the new settings."), "", _("Try again in a moment.") }
                end
                settings.syncthing_tuned = true
                G_reader_settings:saveSetting("ankireview", settings)
                if (Sync.syncthingRequest(api, "GET", "/rest/config/restart-required") or {}).requiresRestart then
                    Sync.syncthingRequest(api, "POST", "/rest/system/restart")
                end
                if on_tuned then on_tuned() end
                done{
                    _("Syncthing on this Kindle is set up for fast syncing."), "",
                    _("The PC's address is remembered at the end of the next sync, so later syncs connect at once."),
                }
            end)
        end,
    })
end

return Sync
