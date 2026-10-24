-- Headless run of main.lua's "Sync with PC" against the Kindle's real, running Syncthing (its API key is read
-- from KOReader's settings/syncthing), with a stub in place of the Syncthing plugin that records start/stop.
-- Checks that Syncthing is stopped afterwards only when "Sync with PC" started it.
-- Needs Syncthing running and the PC connected (start a sync from the Kindle first).
--   cd /mnt/us/koreader && ./luajit <this> <plugin dir> <work dir> <exchange folder copy>
require("setupkoenv")
local plugin_dir, work, folder = arg[1], arg[2], arg[3]
assert(plugin_dir and work and folder, "usage: headless_sync.lua <plugin dir> <work dir> <exchange folder copy>")
package.path = plugin_dir .. "/?.lua;" .. package.path

G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(work .. "/settings.reader.lua") -- never the real settings

local logger = require("logger")
local BB = require("ffi/blitbuffer")
local FB = require("ffi/framebuffer")
local fake_fb = {}
function fake_fb:init()
    self.bb = BB.new(1072, 1448, BB.TYPE_BB8)
    self.bb:fill(BB.COLOR_WHITE)
    FB.init(self)
end
local Screen = FB:extend(fake_fb)
local Generic = require("device/generic/device")
local function yes() return true end
local function no() return false end
local Dev = Generic:extend{
    model = "headless", display_dpi = 300,
    isTouchDevice = yes, hasKeys = no, hasKeyboard = no, hasEinkScreen = yes, hasColorScreen = no,
    hasFrontlight = no, isKindle = no, canUseCBB = yes,
}
function Dev:init()
    self.screen = Screen:new{ device = self, debug = logger.dbg }
    self.input = require("device/input"):new{ device = self, input = {} }
    Generic.init(self)
end
package.loaded["device"] = Dev
Dev:init()
require("document/canvascontext"):init(Dev)

local UIManager = require("ui/uimanager")
local ffiutil = require("ffi/util")

local failures, n = 0, 0
local function check(cond, msg)
    n = n + 1
    if cond then print("ok   " .. msg) else failures = failures + 1; print("FAIL " .. msg) end
end
local function topText()
    local w = UIManager._window_stack[#UIManager._window_stack]
    return w and w.widget.text or ""
end
-- Run scheduled tasks for up to `secs` seconds, or until done() is true.
local function runFor(secs, done)
    local t0 = os.time()
    while os.time() - t0 < secs do
        UIManager:_checkTasks()
        if done and done() then return true end
        ffiutil.sleep(0.5)
    end
    return done and done() or false
end

-- Stands in for syncthing.koplugin: the real Syncthing keeps running whatever the plugin under test does.
local function stubSyncthing(running)
    local st = { running = running, starts = 0, stops = 0 }
    function st:isRunning() return self.running end
    function st:start() self.starts = self.starts + 1; self.running = true end
    function st:stopPlugin() self.stops = self.stops + 1; self.running = false; return true end
    return st
end

G_reader_settings:saveSetting("ankireview", { folder = folder })
local AnkiReview = require("main")
local function newPlugin(st)
    return AnkiReview:new{
        ui = { menu = { registerToMainMenu = function() end }, syncthing = st },
        path = "plugins/ankireview.koplugin",
    }
end
local function summaryShown() return topText():find("Synced with your PC", 1, true) ~= nil end

-- 1. Sync with PC starts Syncthing: stopped once the sync is over.
local st = stubSyncthing(false)
local plugin = newPlugin(st)
plugin:syncNow()
check(st.starts == 1, "Sync with PC starts Syncthing when it isn't running")
check(runFor(150, summaryShown), "sync reaches the summary")
check(runFor(25, function() return st.stops > 0 end), "Syncthing it started is stopped after the sync")
check(st.stops == 1, "stopped once")
while UIManager._window_stack[1] do UIManager:close(UIManager._window_stack[#UIManager._window_stack].widget) end

-- 2. Syncthing already running (started by the user): left running.
st = stubSyncthing(true)
plugin = newPlugin(st)
plugin:syncNow()
check(st.starts == 0, "already running: not started again")
check(runFor(150, summaryShown), "sync reaches the summary")
runFor(25)
check(st.stops == 0, "Syncthing the user started is left running")
while UIManager._window_stack[1] do UIManager:close(UIManager._window_stack[#UIManager._window_stack].widget) end

-- 3. Message hidden mid-sync: Syncthing is still stopped once everything is idle.
-- The sync can finish within a second, so tap the first progress message as soon as it is shown.
st = stubSyncthing(false)
plugin = newPlugin(st)
local orig_show, hidden = UIManager.show, false
UIManager.show = function(um, widget, ...)
    local r = orig_show(um, widget, ...)
    if not hidden and widget.dismiss_callback and (widget.text or ""):find("Tap to hide", 1, true) then
        hidden = true
        UIManager:close(widget) -- what tapping it does; closing calls its dismiss_callback
    end
    return r
end
plugin:syncNow()
UIManager.show = orig_show
check(hidden, "hidden message: progress message was tapped away")
check(not summaryShown(), "hidden message: no summary after hiding")
check(runFor(40, function() return st.stops > 0 end), "hidden message: Syncthing still stopped when idle")

print(string.format("%d/%d passed", n - failures, n))
os.exit(failures == 0 and 0 or 1)
