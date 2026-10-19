--[[
Kindle: sleep-screen defaults, applied once after 1-kindle-no-ad-screensaver.lua has made KOReader's own
sleep screen available: show the current book's cover, with the "Sleeping" message at the bottom.
KOReader saves "disable" on ad-supported Kindles, so that value doesn't mean the user chose it; later
choices from the menu are left alone. Bump `version` to apply a new default to devices that ran an older one.
(A late patch, because G_reader_settings doesn't exist yet when early patches run.)
]]

local version = 2
local applied = G_reader_settings:readSetting("kindle_no_ad_screensaver_applied")
if applied == true then applied = 1 end -- version 1 stored a boolean
applied = applied or 0
if applied >= version then return end

if applied < 1 then
    local current = G_reader_settings:readSetting("screensaver_type")
    if current == nil or current == "disable" then
        G_reader_settings:saveSetting("screensaver_type", "cover")
    end
end
if applied < 2 then
    if G_reader_settings:readSetting("screensaver_message_vertical_position", 50) == 50 then
        G_reader_settings:saveSetting("screensaver_message_vertical_position", 0)
    end
end
G_reader_settings:saveSetting("kindle_no_ad_screensaver_applied", version)
G_reader_settings:flush()
