--[[
Kindle: let KOReader draw its own sleep screen (book cover) on ad-supported ("Special Offers") Kindles.

KOReader decides a Kindle is ad-supported when the framework's `ad_screensaver` blanket module is loaded,
and then hides its screensaver settings and leaves sleep to the stock ad screen. Unloading that module
before the device module is required makes KOReader treat the Kindle as ad-free.

The module stays unloaded until the Kindle reboots, so the stock UI shows no ads in the meantime either.
Reloading it on exit was tried and raced the next start, bringing the ads back.
]]

local logger = require("logger")

local ok, lipc = pcall(require, "liblipclua")
if not ok then
    return -- not a Kindle
end

local handle = lipc.init("com.github.koreader.noads")
if not handle then return end

local loaded = handle:get_string_property("com.lab126.blanket", "load")
if loaded and loaded:find("ad_screensaver", 1, true) then
    handle:set_string_property("com.lab126.blanket", "unload", "ad_screensaver")
    logger.info("kindle-no-ad-screensaver: unloaded ad_screensaver")
end
handle:close()

-- koreader.sh SIGSTOPs the window manager so the stock status bar (clock, battery) can't draw over us, but
-- only on a cold start. Exiting while the Kindle still counted as ad-supported SIGCONTs it, and "Restart
-- KOReader" relaunches without stopping it again, so the status bar pops up (e.g. when going to sleep).
if os.getenv("AWESOME_STOPPED") == "yes" then
    os.execute("killall -STOP awesome")
end
