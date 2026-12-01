-- Headless UI test & benchmark on a fake 1072x1448 300 dpi Kindle screen:
-- Drives AnkiHome, Reviewer (with two-line rating buttons, instant undo, options popover, MFE math cards,
-- multi-page scrolling, done screen), SyncOverlay, and main.lua's menu.
-- Writes PNG screenshots into <work dir> and benchmarks Format 2 vs Format 3 packs if provided.
--   cd /mnt/us/koreader && ./luajit <this> <plugin dir> <work dir> <f3 folder> [f2=<f2 folder>]
require("setupkoenv")
local plugin_dir, work, f3_folder = arg[1], arg[2], arg[3]
local f2_folder
for i = 4, #arg do
    if arg[i]:match("^f2=") then f2_folder = arg[i]:sub(4) end
end
assert(plugin_dir and work and f3_folder, "usage: headless_ui.lua <plugin dir> <work dir> <f3 folder> [f2=<f2 folder>]")
package.path = plugin_dir .. "/?.lua;" .. package.path

G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(work .. "/settings.reader.lua")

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
    model = "KindleBasic5", display_dpi = 300,
    isTouchDevice = yes, hasKeys = no, hasKeyboard = no, hasEinkScreen = yes, hasColorScreen = no,
    hasFrontlight = no, isKindle = yes, canUseCBB = yes,
}
function Dev:init()
    self.screen = Screen:new{ device = self, debug = logger.dbg }
    self.input = require("device/input"):new{ device = self, input = {} }
    Generic.init(self)
end
package.loaded["device"] = Dev
Dev:init()
require("document/canvascontext"):init(Dev)

local Event = require("ui/event")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")
local time = require("ui/time")
local socket = require("socket")
local HtmlBoxWidget = require("ui/widget/htmlboxwidget")

local open_docs = 0
local orig_setContent, orig_free = HtmlBoxWidget.setContent, HtmlBoxWidget.free
HtmlBoxWidget.setContent = function(self, ...)
    if self.document then open_docs = open_docs - 1; self.document:close(); self.document = nil end
    orig_setContent(self, ...)
    open_docs = open_docs + 1
end
HtmlBoxWidget.free = function(self, ...)
    if self.document then open_docs = open_docs - 1 end
    return orig_free(self, ...)
end

local failures, n = 0, 0
local function check(cond, msg)
    n = n + 1
    if cond then print("ok   " .. msg) else failures = failures + 1; print("FAIL " .. msg) end
end
local function ms(t) return (socket.gettime() - t) * 1000 end
local shot_n = 0
local function shot(name)
    UIManager:forceRePaint()
    shot_n = shot_n + 1
    local path = string.format("%s/%02d-%s.png", work, shot_n, name)
    Dev.screen.bb:writePNG(path)
end
local function runTasks()
    for _ = 1, 6 do
        UIManager:_checkTasks()
        UIManager:_repaint()
    end
end
local function tap(widget, x, y)
    return widget:handleEvent(Event:new("Gesture", { ges = "tap", pos = Geom:new{ x = x, y = y, w = 0, h = 0 }, time = time.now() }))
end
local function topWidget()
    for i = #UIManager._window_stack, 1, -1 do
        local w = UIManager._window_stack[i].widget
        if not w.toast then return w end
    end
end
local function closeTop() UIManager:close(topWidget()) end

local AnkiHome = require("ankireview_home")
local Reviewer = require("ankireview_reviewer")
local Store = require("ankireview_store")
local Sync = require("ankireview_sync")

-- 1. splitAnswer utility
do
    local q, a = Reviewer.splitAnswer('la maison\n\n<hr id=answer>\n\nthe house')
    check(q == "la maison\n\n" and a == "\n\nthe house", "splitAnswer: basic")
    check(Reviewer.splitAnswer('<div> </div><hr id=answer>A') == nil, "splitAnswer: blank before rule")
end

local W, H = Dev.screen:getWidth(), Dev.screen:getHeight()
local settings = { font_size = 26, button_mm = 14, card_align = "center", device_id = "headless" }
G_reader_settings:saveSetting("ankireview", settings)

-- 2. AnkiHome empty state
do
    local empty_dir = work .. "/empty_store"
    require("util").makePath(empty_dir)
    local estore = Store.new(empty_dir, "headless", work .. "/tmp_media_e")
    local home = AnkiHome:new{ store = estore, settings = settings }
    UIManager:show(home)
    shot("home-nopack")
    home:onClose()
    runTasks()
end

-- 3. Full-screen AnkiHome + Reviewer on Format 3 pack
local store = Store.new(f3_folder, "headless", work .. "/tmp_media_f3")
local t0 = socket.gettime()
local home = AnkiHome:new{
    store = store,
    settings = settings,
    on_status = function() return "Status OK" end,
}
UIManager:show(home)
UIManager:forceRePaint()
print(string.format("perf: open AnkiHome (cold Format 3 load + counts): %.0f ms", ms(t0)))
shot("home")

-- Open MFE deck specifically to verify math SVG + CSS normalization + two-line rating buttons
local mfe_did
for did_str, d in pairs(store:loadPack().decks) do
    if d.name == "MFE" then mfe_did = tonumber(did_str); break end
end
t0 = socket.gettime()
home:openReviewer(mfe_did, "MFE")
UIManager:forceRePaint()
print(string.format("perf: open Reviewer from Home (shared scheduler): %.0f ms", ms(t0)))
local r = topWidget()
check(r ~= home and r.current ~= nil, "MFE reviewer opened")
shot("mfe-question")

-- Run background prefetch for answer, then reveal via card tap (zero guard)
runTasks()
check(r.prefetch ~= nil and r.prefetch.kind == "answer", "answer prefetched in background")
t0 = socket.gettime()
tap(r, W / 2, r.content_region.y + r.content_region.h / 2)
UIManager:forceRePaint()
print(string.format("perf: tap card -> reveal answer painted: %.0f ms", ms(t0)))
check(r.revealed, "card tap reveals answer")
shot("mfe-answer")

-- Options popover
r:openMenu()
shot("options")
closeTop()
runTasks()

-- Verify tap zones on answer side: center dead-zone ignored, left=Again (1), undo, right=Good (3)
local tz_cid = r.current.card.cid
r.button_guard_until = 0
local cy = r.content_region.y + r.content_region.h / 2
tap(r, W * 0.50, cy) -- center dead zone
check(r.current and r.current.card.cid == tz_cid and r.revealed, "tap center dead-zone does not rate")
tap(r, W * 0.20, cy) -- left side = Again
check(r.tally[1] == 1 and r.tally.n == 1, "tap left side of answer rates Again")
r:onUndo()
runTasks()
check(r.current and r.current.card.cid == tz_cid and r.revealed and r.tally.n == 0, "undo after left-tap Again")
r.button_guard_until = 0
tap(r, W * 0.80, cy) -- right side = Good
check(r.tally[3] == 1 and r.tally.n == 1, "tap right side of answer rates Good")
r:onUndo()
runTasks()

-- Answer with Good, then Undo (should hit undo_cache)
local answered_cid = r.current.card.cid
r.button_guard_until = 0
t0 = socket.gettime()
r:answer(3)
UIManager:forceRePaint()
print(string.format("perf: answer -> next question painted: %.0f ms", ms(t0)))
check(r.undo_cache ~= nil and r.undo_cache.cid == answered_cid, "undo_cache kept answered card")
check(store.dirty, "single answer deferred (not fsynced immediately)")

t0 = socket.gettime()
r:onUndo()
UIManager:forceRePaint()
print(string.format("perf: undo -> restored answer painted: %.0f ms", ms(t0)))
check(r.current and r.current.card.cid == answered_cid and r.revealed, "undo restores undone card answer side")
runTasks()

-- Answer 10 more cards (mix cold/warm) and measure timings
local rev_times, ans_times = {}, {}
for i = 1, 10 do
    if r._prefetch_task then
        UIManager:unschedule(r._prefetch_task)
        r._prefetch_task()
    end
    t0 = socket.gettime(); r:reveal(false); UIManager:forceRePaint(); rev_times[#rev_times + 1] = ms(t0)
    r.button_guard_until = 0
    if r._prefetch_task then
        UIManager:unschedule(r._prefetch_task)
        r._prefetch_task()
    end
    t0 = socket.gettime(); r:answer(3); UIManager:forceRePaint(); ans_times[#ans_times + 1] = ms(t0)
    if not r.current then break end
end
local function avg(xs)
    local s = 0; for _, v in ipairs(xs) do s = s + v end; return s / math.max(1, #xs)
end
print(string.format("perf: warm reveal avg %.1f ms | warm answer avg %.1f ms | open_docs=%d",
    avg(rev_times), avg(ans_times), open_docs))
check(open_docs <= 3, "open MuPDF docs bounded <= 3 (now " .. open_docs .. ")")

-- Test Done screen rendering by forcing nil current briefly
r:dropPrefetch(); r:dropUndoCache()
r.current = nil; r.revealed = false; r:render("ui")
shot("done")

r:onClose()
runTasks()
check(open_docs == 0, "all MuPDF docs freed on Reviewer close (open=" .. open_docs .. ")")

-- Test SyncOverlay screenshot
local ov = Sync.SyncOverlay:new{
    step = 3,
    pct = 0.52,
    status_text = "Sending your answers to PC… 52%",
    mode = "running",
    on_hide = function() end,
}
UIManager:show(ov)
shot("sync-running")
ov:updateState{
    mode = "done",
    step = 5,
    pct = 1.0,
    status_text = "12 answers applied in Anki.\nDue now: 3388 new · 40 learn · 532 review",
}
shot("sync-done")
UIManager:close(ov)

home:onClose()
runTasks()
check(open_docs == 0, "all MuPDF docs freed at end (open=" .. open_docs .. ")")

-- 4. Compare Format 2 vs Format 3 cold load + cardHtml benchmark if f2 provided
if f2_folder then
    local s2 = Store.new(f2_folder, "b2", work .. "/tmp_media_f2")
    local t = socket.gettime()
    local p2 = assert(s2:loadPack())
    local l2 = ms(t)
    t = socket.gettime()
    for i = 1, math.min(200, #p2.cards) do s2:cardHtml(p2.cards[i], p2) end
    local h2 = ms(t)
    s2:closeHandles()

    local s3 = Store.new(f3_folder, "b3", work .. "/tmp_media_f3_b")
    t = socket.gettime()
    local p3 = assert(s3:loadPack())
    local l3 = ms(t)
    t = socket.gettime()
    for i = 1, math.min(200, #p3.cards) do s3:cardHtml(p3.cards[i], p3) end
    local h3 = ms(t)
    s3:closeHandles()
    print(string.format("bench F2 vs F3: load %.0f ms vs %.0f ms | 200x cardHtml %.1f ms vs %.1f ms", l2, l3, h2, h3))
end

local main_mod = require("main")
local plugin = main_mod:new{ ui = { menu = { registerToMainMenu = function() end } }, path = "plugins/ankireview.koplugin" }
local items = {}
plugin:addToMainMenu(items)
check(items.ankireview_home ~= nil and items.ankireview_sync ~= nil, "main.lua menu items registered")

print(string.format("%d/%d passed", n - failures, n))
os.exit(failures == 0 and 0 or 1)
