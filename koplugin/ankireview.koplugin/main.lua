--[[--
Anki review: offline spaced-repetition reviews of cards exported by the Anki Desktop "kindle_review" add-on.

@module koplugin.ankireview
]]

local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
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
        if self.store then self.store:closeHandles() end
        self.store = Store.new(folder, self.settings.device_id)
    end
    return self.store
end

function AnkiReview:showNoPack(err, detail)
    local Store = require("ankireview_store")
    UIManager:show(InfoMessage:new{ text = Store.errorText(err, detail, self:folder()) })
end

function AnkiReview:openHome()
    local AnkiHome = require("ankireview_home")
    local store = self:getStore()
    local home
    home = AnkiHome:new{
        store = store,
        settings = self.settings,
        on_sync = function(on_done)
            self:syncWithCallback(on_done, function()
                self:openReviewer(nil, nil)
            end)
        end,
        on_tune_syncthing = function()
            local Sync = require("ankireview_sync")
            Sync.tuneSyncthing(self.ui, self.settings, function()
                if home then home:refresh() end
            end)
        end,
        on_status = function()
            return self:statusText()
        end,
        on_folder_changed = function(path)
            self.settings.folder = path
            G_reader_settings:saveSetting("ankireview", self.settings)
            return self:getStore()
        end,
    }
    UIManager:show(home)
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
        on_sync = function(on_done)
            self:syncWithCallback(on_done)
        end,
    })
end

function AnkiReview:syncWithCallback(on_done, on_review)
    local NetworkMgr = require("ui/network/manager")
    local Sync = require("ankireview_sync")
    NetworkMgr:runWhenOnline(function()
        Sync.run{
            ui = self.ui,
            store = self:getStore(),
            settings = self.settings,
            on_done = on_done,
            on_review = on_review or function() self:openReviewer(nil, nil) end,
        }
    end)
end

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
    for _, d in ipairs(active) do
        table.insert(items, {
            text = label(d.name, d.c),
            callback = function() self:openReviewer(d.did, d.name) end,
        })
    end
    if #finished > 0 then
        local sub = {}
        for _, d in ipairs(finished) do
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
        T(_("Card pack v%1 from %2 (%3 cards)."),
            pack.format or 1,
            os.date("%Y-%m-%d %H:%M", math.floor(pack.generated_at / 1000)),
            #pack.cards),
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

local TAB_ITEMS = {
    "ankireview_home",
    "ankireview_review_all",
    "ankireview_decks",
    "----------------------------",
    "ankireview_sync",
    "ankireview_status",
    "ankireview_font_size",
    "ankireview_button_size",
    "----------------------------",
    "ankireview_sync_tune",
    "ankireview_folder",
}

function AnkiReview:addTab()
    local order = require(self.ui.document and "ui/elements/reader_menu_order" or "ui/elements/filemanager_menu_order")
    local buttons = order["KOMenu:menu_buttons"]
    for _, id in ipairs(buttons) do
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
        icon = self.path and self.path:sub(1, 1) ~= "/" and ("../../../" .. self.path .. "/appbar.ankireview")
            or "appbar.tools",
        text = _("Anki review"),
    }
    menu_items.ankireview_home = {
        text_func = function()
            local per, total, pack = self:getStore():counts(socket.gettime())
            if not per then return _("Open Anki Home (no cards yet)") end
            return T(_("Open Anki Home  —  %1 new · %2 learn · %3 review"), total.new, total.learn, total.review)
                .. staleSuffix(pack)
        end,
        callback = function() self:openHome() end,
    }
    menu_items.ankireview_review_all = {
        text = _("Study all decks"),
        callback = function() self:openReviewer(nil, nil) end,
    }
    menu_items.ankireview_decks = {
        text = _("Decks"),
        sub_item_table_func = function() return self:deckItems() end,
    }
    menu_items.ankireview_sync = {
        text = _("Sync with PC"),
        keep_menu_open = true,
        callback = function() self:syncWithCallback() end,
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
        callback = function()
            local Sync = require("ankireview_sync")
            Sync.tuneSyncthing(self.ui, self.settings)
        end,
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

function AnkiReview:onSuspend()
    if self.store then
        self.store:flush()
    end
end

function AnkiReview:onCloseWidget()
    if self.store then
        self.store:flush()
        self.store:closeHandles()
    end
end

return AnkiReview
