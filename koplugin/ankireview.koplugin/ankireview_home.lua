--[[--
Full-screen Anki Home / Deck Browser for KOReader.

Features:
  - Header with title, pack freshness, pending answer count, Sync, Settings, Close
  - Hero summary card (New / Learn / Review big counters + Study All Decks button)
  - Spacious paginated deck list (9.5mm+ rows, collapsible finished decks)
  - Shared live Scheduler via Store:getScheduler() so entering/exiting decks is instantaneous
]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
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
local RightContainer = require("ui/widget/container/rightcontainer")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Ui = require("ankireview_ui")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local lfs = require("libs/libkoreader-lfs")
local socket = require("socket")
local T = require("ffi/util").template
local _ = require("gettext")
local N_ = _.ngettext
local Screen = Device.screen

local AnkiHome = InputContainer:extend{
    store = nil,
    settings = nil,
    on_sync = nil,
    on_tune_syncthing = nil,
    on_status = nil,
    on_folder_changed = nil,
    on_close = nil,
    covers_fullscreen = true,
}

local function relativeAge(ms)
    if not ms then return "" end
    local diff = math.max(0, math.floor(socket.gettime() - ms / 1000))
    if diff < 60 then return _("just now") end
    if diff < 3600 then return T(_("%1m ago"), math.floor(diff / 60)) end
    if diff < 86400 then return T(_("%1h ago"), math.floor(diff / 3600)) end
    return T(_("%1d ago"), math.floor(diff / 86400))
end

local DeckRow = InputContainer:extend{
    name = "",
    counts_text = "",
    width = 0,
    height = 0,
    finished = false,
    callback = nil,
}

function DeckRow:init()
    local pad_h = Screen:scaleBySize(14)
    local bsize = Size.border.thin
    local radius = Screen:scaleBySize(6)
    local chev_w = Screen:scaleBySize(24)
    local inner_w = self.width - 2 * pad_h - 2 * bsize - chev_w

    local title_w = TextWidget:new{
        text = self.name,
        face = Font:getFace("cfont", self.finished and 19 or 21),
        bold = not self.finished,
        fgcolor = self.finished and Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK,
        max_width = inner_w,
    }
    local sub_w = TextWidget:new{
        text = self.counts_text,
        face = Font:getFace("cfont", 16),
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        max_width = inner_w,
    }
    local left = VerticalGroup:new{
        align = "left",
        title_w,
        VerticalSpan:new{ width = Screen:scaleBySize(3) },
        sub_w,
    }
    local chev = TextWidget:new{
        text = "›",
        face = Font:getFace("cfont", 24),
        bold = true,
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
    }

    local box_w = self.width - 2 * bsize
    local box_h = self.height - 2 * bsize
    local row = HorizontalGroup:new{
        align = "center",
        HorizontalSpan:new{ width = pad_h },
        LeftContainer:new{
            dimen = Geom:new{ w = inner_w, h = box_h },
            left,
        },
        CenterContainer:new{
            dimen = Geom:new{ w = chev_w, h = box_h },
            chev,
        },
        HorizontalSpan:new{ width = pad_h },
    }
    self[1] = FrameContainer:new{
        width = self.width,
        height = self.height,
        padding = 0,
        margin = 0,
        bordersize = bsize,
        radius = radius,
        color = Blitbuffer.COLOR_GRAY_B,
        background = self.finished and Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_WHITE,
        row,
    }
    self.dimen = Geom:new(self[1]:getSize())

    if Device:isTouchDevice() then
        self.ges_events = {
            TapDeckRow = {
                GestureRange:new{ ges = "tap", range = function() return self.dimen end },
            },
        }
    end
end

function DeckRow:onTapDeckRow()
    if self.callback then self.callback() end
    return true
end

function AnkiHome:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.page = 1
    self.show_finished = false
    if Device:hasKeys() then
        self.key_events.Close = { { Device.input.group.Back } }
        self.key_events.Forward = { { Device.input.group.PgFwd } }
        self.key_events.Backward = { { Device.input.group.PgBack } }
    end
    self:buildUI("partial")
end

function AnkiHome:refresh()
    self:buildUI("ui")
end

function AnkiHome:openReviewer(did, deck_name)
    local Reviewer = require("ankireview_reviewer")
    local pack, err, detail = self.store:loadPack()
    if not pack then
        local Store = require("ankireview_store")
        UIManager:show(InfoMessage:new{ text = Store.errorText(err, detail, self.store.folder) })
        return
    end
    UIManager:show(Reviewer:new{
        store = self.store,
        did = did,
        deck_name = deck_name,
        settings = self.settings,
        on_sync = self.on_sync,
        on_close = function()
            self:refresh()
        end,
    })
end

function AnkiHome:_statColumn(col_w, num, label)
    return CenterContainer:new{
        dimen = Geom:new{ w = col_w, h = Screen:scaleBySize(56) },
        VerticalGroup:new{
            align = "center",
            TextWidget:new{
                text = tostring(num or 0),
                face = Font:getFace("cfont", 28),
                bold = true,
                fgcolor = (num or 0) > 0 and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_GRAY_7,
            },
            VerticalSpan:new{ width = Screen:scaleBySize(2) },
            TextWidget:new{
                text = label,
                face = Font:getFace("cfont", 15),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            },
        },
    }
end

function AnkiHome:buildUI(refresh_mode)
    local w, h = self.dimen.w, self.dimen.h
    local pad_h = Screen:scaleBySize(14)
    local inner_w = w - 2 * pad_h
    local Store = require("ankireview_store")
    local now = socket.gettime()

    local pack, err, detail = self.store:loadPack()
    local ack, per, total, pending_n = nil, nil, { new = 0, learn = 0, review = 0 }, 0
    if pack then
        ack = self.store:loadAck()
        self.store:cleanup(pack, ack)
        per, total = self.store:counts(now)
        pending_n = #self.store:pendingEntries(pack, ack)
    end

    -- 1. Top Header
    local icon_w = math.max(Screen:scaleBySize(42), Ui.mmToPx(7))
    local sync_btn_w = math.max(Screen:scaleBySize(72), Ui.mmToPx(12))
    local hdr_h = math.max(Screen:scaleBySize(48), Ui.mmToPx(8))

    local sub_text
    if pack then
        local age = Store.packAge(pack, now)
        if age >= 1 then
            sub_text = T(N_("1 day old · %2 cards", "%1 days old · %2 cards", age), age, #pack.cards)
        else
            sub_text = T(_("Updated %1 · %2 cards"), relativeAge(pack.generated_at), #pack.cards)
        end
        if pending_n > 0 then
            sub_text = sub_text .. T(_(" · %1 unsynced"), pending_n)
        end
    else
        sub_text = self.store.folder
    end

    local title_area_w = inner_w - sync_btn_w - icon_w * 2 - Screen:scaleBySize(14)
    local title_block = VerticalGroup:new{
        align = "left",
        TextWidget:new{
            text = _("Anki"),
            face = Font:getFace("cfont", 26),
            bold = true,
            fgcolor = Blitbuffer.COLOR_BLACK,
        },
        TextWidget:new{
            text = sub_text,
            face = Font:getFace("cfont", 15),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = title_area_w,
        },
    }

    local header = FrameContainer:new{
        width = w,
        padding_left = pad_h,
        padding_right = pad_h,
        padding_top = Screen:scaleBySize(8),
        padding_bottom = Screen:scaleBySize(8),
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        HorizontalGroup:new{
            align = "center",
            LeftContainer:new{
                dimen = Geom:new{ w = title_area_w, h = hdr_h },
                title_block,
            },
            HorizontalSpan:new{ width = Screen:scaleBySize(6) },
            Ui.FastButton:new{
                text = _("Sync"),
                width = sync_btn_w,
                height = hdr_h,
                font_size = 18,
                callback = function()
                    if self.on_sync then self.on_sync(function() self:refresh() end) end
                end,
            },
            HorizontalSpan:new{ width = Screen:scaleBySize(4) },
            Ui.FastButton:new{
                text = "⚙",
                width = icon_w,
                height = hdr_h,
                font_size = 22,
                bordersize = 0,
                callback = function() self:openSettings() end,
            },
            Ui.FastButton:new{
                text = "✕",
                width = icon_w,
                height = hdr_h,
                font_size = 22,
                bordersize = 0,
                callback = function() self:onClose() end,
            },
        },
    }

    -- 2. Bottom Bar (Sync + Settings)
    local bot_btn_h = math.max(Screen:scaleBySize(52), Ui.mmToPx(12.5))
    local bot_pad_v = Screen:scaleBySize(8)
    local bot_gap = Screen:scaleBySize(8)
    local bot_w1 = math.floor((inner_w - bot_gap) * 0.62)
    local bot_w2 = inner_w - bot_gap - bot_w1
    local sync_label = pending_n > 0 and T(_("Sync with PC (%1)"), pending_n) or _("Sync with PC")

    local bottom_bar = FrameContainer:new{
        width = w,
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "center",
            LineWidget:new{ dimen = Geom:new{ w = w, h = Size.line.thin }, background = Blitbuffer.COLOR_GRAY_B },
            VerticalSpan:new{ width = bot_pad_v },
            HorizontalGroup:new{
                align = "center",
                Ui.FastButton:new{
                    text = sync_label,
                    width = bot_w1,
                    height = bot_btn_h,
                    font_size = 20,
                    primary = pending_n > 0,
                    callback = function()
                        if self.on_sync then self.on_sync(function() self:refresh() end) end
                    end,
                },
                HorizontalSpan:new{ width = bot_gap },
                Ui.FastButton:new{
                    text = _("Settings"),
                    width = bot_w2,
                    height = bot_btn_h,
                    font_size = 20,
                    callback = function() self:openSettings() end,
                },
            },
            VerticalSpan:new{ width = bot_pad_v },
        },
    }

    local header_h = header:getSize().h + Size.line.thin
    local bottom_h = bottom_bar:getSize().h
    local body_h = h - header_h - bottom_h

    local body
    if not pack then
        -- Empty / syncing state
        local msg_text = Store.errorText(err, detail, self.store.folder)
        local empty_btn_h = math.max(Screen:scaleBySize(56), Ui.mmToPx(13))
        body = CenterContainer:new{
            dimen = Geom:new{ w = w, h = body_h },
            VerticalGroup:new{
                align = "center",
                TextWidget:new{
                    text = _("No Card Pack Ready"),
                    face = Font:getFace("cfont", 24),
                    bold = true,
                    fgcolor = Blitbuffer.COLOR_BLACK,
                },
                VerticalSpan:new{ width = Screen:scaleBySize(14) },
                TextBoxWidget:new{
                    text = msg_text,
                    face = Font:getFace("cfont", 19),
                    width = inner_w - Screen:scaleBySize(20),
                    alignment = "center",
                    fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                },
                VerticalSpan:new{ width = Screen:scaleBySize(24) },
                Ui.FastButton:new{
                    text = _("Sync with PC"),
                    width = math.floor(inner_w * 0.72),
                    height = empty_btn_h,
                    font_size = 22,
                    primary = true,
                    callback = function()
                        if self.on_sync then self.on_sync(function() self:refresh() end) end
                    end,
                },
            },
        }
    else
        -- Hero Card
        local total_due = total.new + total.learn + total.review
        local hero_pad = Screen:scaleBySize(12)
        local hero_inner_w = inner_w - 2 * hero_pad - 2 * Size.border.default
        local col_w = math.floor(hero_inner_w / 3)
        local hero_btn_h = math.max(Screen:scaleBySize(54), Ui.mmToPx(12.5))

        local hero_btn = Ui.FastButton:new{
            text = total_due > 0 and _("Study All Decks") or _("All Caught Up — Sync with PC"),
            width = hero_inner_w,
            height = hero_btn_h,
            font_size = 22,
            primary = true,
            accent = total_due > 0,
            callback = function()
                if total_due > 0 then
                    self:openReviewer(nil, nil)
                elseif self.on_sync then
                    self.on_sync(function() self:refresh() end)
                end
            end,
        }
        local hero_card = FrameContainer:new{
            width = inner_w,
            padding = hero_pad,
            margin = 0,
            bordersize = Size.border.default,
            radius = Screen:scaleBySize(8),
            color = Blitbuffer.COLOR_BLACK,
            background = Blitbuffer.COLOR_WHITE,
            VerticalGroup:new{
                align = "center",
                HorizontalGroup:new{
                    align = "center",
                    self:_statColumn(col_w, total.new, _("New")),
                    self:_statColumn(col_w, total.learn, _("Learn")),
                    self:_statColumn(col_w, total.review, _("Review")),
                },
                VerticalSpan:new{ width = Screen:scaleBySize(10) },
                hero_btn,
            },
        }

        -- Build deck items
        local active, finished = {}, {}
        for did_str, d in pairs(pack.decks or {}) do
            local did = tonumber(did_str)
            local c = per and per[did]
            if c then
                active[#active + 1] = { did = did, name = d.name, c = c, finished = false }
            else
                finished[#finished + 1] = { did = did, name = d.name, c = { new = 0, learn = 0, review = 0 }, finished = true }
            end
        end
        local function byName(a, b) return a.name < b.name end
        table.sort(active, byName)
        table.sort(finished, byName)

        local entries = {}
        for _i, d in ipairs(active) do
            entries[#entries + 1] = {
                kind = "deck",
                did = d.did,
                name = d.name,
                counts_text = T(_("%1 new · %2 learn · %3 review"), d.c.new, d.c.learn, d.c.review),
                finished = false,
            }
        end
        if #finished > 0 then
            entries[#entries + 1] = {
                kind = "toggle_finished",
                count = #finished,
            }
            if self.show_finished then
                for _i, d in ipairs(finished) do
                    entries[#entries + 1] = {
                        kind = "deck",
                        did = d.did,
                        name = d.name,
                        counts_text = _("Nothing due now"),
                        finished = true,
                    }
                end
            end
        end

        local hero_h = hero_card:getSize().h
        local top_gap = Screen:scaleBySize(12)
        local sec_lbl = TextWidget:new{
            text = _("Decks"),
            face = Font:getFace("cfont", 17),
            bold = true,
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        }
        local sec_h = sec_lbl:getSize().h + Screen:scaleBySize(8)
        local pag_h = math.max(Screen:scaleBySize(40), Ui.mmToPx(7.5))
        local row_h = math.max(Screen:scaleBySize(54), Ui.mmToPx(9.5))
        local row_gap = Screen:scaleBySize(6)

        local avail_list_h = body_h - top_gap - hero_h - Screen:scaleBySize(12) - sec_h - Screen:scaleBySize(8)
        local per_page_no_pag = math.max(1, math.floor((avail_list_h + row_gap) / (row_h + row_gap)))
        local need_pag = #entries > per_page_no_pag
        local list_h = need_pag and (avail_list_h - pag_h - Screen:scaleBySize(6)) or avail_list_h
        local per_page = math.max(1, math.floor((list_h + row_gap) / (row_h + row_gap)))
        local total_pages = math.max(1, math.ceil(#entries / per_page))
        self.total_pages = total_pages
        if self.page > total_pages then self.page = total_pages end
        if self.page < 1 then self.page = 1 end

        local list_group = VerticalGroup:new{ align = "left" }
        local start_i = (self.page - 1) * per_page + 1
        local end_i = math.min(#entries, start_i + per_page - 1)
        for i = start_i, end_i do
            if i > start_i then
                list_group[#list_group + 1] = VerticalSpan:new{ width = row_gap }
            end
            local it = entries[i]
            if it.kind == "toggle_finished" then
                local arrow = self.show_finished and "▾" or "▸"
                list_group[#list_group + 1] = Ui.FastButton:new{
                    text = T(_("Finished decks (%1)  %2"), it.count, arrow),
                    width = inner_w,
                    height = math.floor(row_h * 0.72),
                    font_size = 18,
                    bold = false,
                    align = "left",
                    bordercolor = Blitbuffer.COLOR_GRAY_B,
                    background = Blitbuffer.COLOR_GRAY_E,
                    callback = function()
                        self.show_finished = not self.show_finished
                        self:buildUI("ui")
                    end,
                }
            else
                list_group[#list_group + 1] = DeckRow:new{
                    name = it.name,
                    counts_text = it.counts_text,
                    width = inner_w,
                    height = row_h,
                    finished = it.finished,
                    callback = function()
                        self:openReviewer(it.did, it.name)
                    end,
                }
            end
        end

        local deck_section = VerticalGroup:new{
            align = "left",
            VerticalSpan:new{ width = top_gap },
            hero_card,
            VerticalSpan:new{ width = Screen:scaleBySize(12) },
            sec_lbl,
            VerticalSpan:new{ width = Screen:scaleBySize(6) },
            FrameContainer:new{
                width = inner_w,
                height = list_h,
                padding = 0,
                margin = 0,
                bordersize = 0,
                list_group,
            },
        }

        if need_pag then
            local pbtn_w = math.floor(inner_w * 0.30)
            local plbl_w = inner_w - 2 * pbtn_w
            deck_section[#deck_section + 1] = VerticalSpan:new{ width = Screen:scaleBySize(6) }
            deck_section[#deck_section + 1] = HorizontalGroup:new{
                align = "center",
                Ui.FastButton:new{
                    text = _("◀ Prev"),
                    width = pbtn_w,
                    height = pag_h,
                    font_size = 18,
                    enabled = self.page > 1,
                    callback = function()
                        self.page = self.page - 1
                        self:buildUI("ui")
                    end,
                },
                CenterContainer:new{
                    dimen = Geom:new{ w = plbl_w, h = pag_h },
                    TextWidget:new{
                        text = T(_("Page %1 / %2"), self.page, total_pages),
                        face = Font:getFace("cfont", 17),
                        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                    },
                },
                Ui.FastButton:new{
                    text = _("Next ▶"),
                    width = pbtn_w,
                    height = pag_h,
                    font_size = 18,
                    enabled = self.page < total_pages,
                    callback = function()
                        self.page = self.page + 1
                        self:buildUI("ui")
                    end,
                },
            }
        end

        body = FrameContainer:new{
            width = w,
            height = body_h,
            padding_left = pad_h,
            padding_right = pad_h,
            padding_top = 0,
            padding_bottom = 0,
            margin = 0,
            bordersize = 0,
            background = Blitbuffer.COLOR_WHITE,
            deck_section,
        }
    end

    self[1] = FrameContainer:new{
        width = w,
        height = h,
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "left",
            header,
            LineWidget:new{ dimen = Geom:new{ w = w, h = Size.line.thin }, background = Blitbuffer.COLOR_GRAY_B },
            body,
            bottom_bar,
        },
    }
    UIManager:setDirty(self, function() return refresh_mode or "ui", self.dimen end)
end

function AnkiHome:openSettings()
    local ButtonDialog = require("ui/widget/buttondialog")
    local Reviewer = require("ankireview_reviewer")
    local dialog
    local buttons = {
        {{
            text = T(_("Card font size: %1"), Reviewer.fontSize(self.settings)),
            callback = function()
                UIManager:close(dialog)
                Reviewer.showFontSizeDialog(self.settings, function()
                    self:refresh()
                end)
            end,
        }},
        {{
            text = T(_("Answer button height: %1 mm"), Reviewer.buttonMm(self.settings)),
            callback = function()
                UIManager:close(dialog)
                Reviewer.showButtonSizeDialog(self.settings, function()
                    self:refresh()
                end)
            end,
        }},
        {{
            text = T(_("Tap zones: %1"), Reviewer.tapZonesLabel(self.settings)),
            callback = function()
                UIManager:close(dialog)
                self.settings.tap_zones = Reviewer.cycleTapZones(self.settings)
                G_reader_settings:saveSetting("ankireview", self.settings)
                self:openSettings()
            end,
        }},
        {{
            text = T(_("Card alignment: %1"), Reviewer.cardAlign(self.settings) == "center" and _("Centered") or _("Top")),
            callback = function()
                UIManager:close(dialog)
                self.settings.card_align = Reviewer.cardAlign(self.settings) == "center" and "top" or "center"
                G_reader_settings:saveSetting("ankireview", self.settings)
                self:openSettings()
            end,
        }},
        {{
            text = T(_("Full refresh: every %1 cards"), Reviewer.fullRefreshEvery(self.settings)),
            callback = function()
                UIManager:close(dialog)
                Reviewer.showFullRefreshDialog(self.settings, function()
                    self:refresh()
                end)
            end,
        }},
        {{
            text = (self.settings.syncthing_tuned and "✓ " or "") .. _("Speed up Syncthing on this Kindle"),
            callback = function()
                UIManager:close(dialog)
                if self.on_tune_syncthing then self.on_tune_syncthing() end
            end,
        }},
        {{
            text = T(_("Exchange folder: %1"), self.store.folder),
            callback = function()
                UIManager:close(dialog)
                local PathChooser = require("ui/widget/pathchooser")
                UIManager:show(PathChooser:new{
                    select_file = false,
                    path = lfs.attributes(self.store.folder, "mode") == "directory" and self.store.folder or "/mnt/us",
                    onConfirm = function(path)
                        if self.on_folder_changed then
                            self.store = self.on_folder_changed(path)
                        else
                            self.settings.folder = path
                            G_reader_settings:saveSetting("ankireview", self.settings)
                        end
                        self:refresh()
                    end,
                })
            end,
        }},
        {{
            text = _("Pack & sync status"),
            callback = function()
                UIManager:close(dialog)
                if self.on_status then
                    UIManager:show(InfoMessage:new{ text = self.on_status() })
                end
            end,
        }},
    }
    dialog = ButtonDialog:new{ title = _("Anki Settings"), buttons = buttons }
    UIManager:show(dialog)
end

function AnkiHome:onForward()
    if self.total_pages and self.page < self.total_pages then
        self.page = self.page + 1
        self:buildUI("ui")
    end
    return true
end

function AnkiHome:onBackward()
    if self.page > 1 then
        self.page = self.page - 1
        self:buildUI("ui")
    end
    return true
end

function AnkiHome:onClose()
    UIManager:close(self, "full")
    if self.on_close then self.on_close() end
    return true
end

return AnkiHome
