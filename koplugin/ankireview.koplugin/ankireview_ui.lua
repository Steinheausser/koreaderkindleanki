--[[--
E-ink-native UI components for Anki review:
  - buildCss(model_css): normalizes card styles and fixes desktop/MFE media-query font shrinkage
  - FastButton: instant-tap InputContainer button (no blocking forceRePaint/yieldToEPDC double flash)
  - TopBar: persistent reviewer header with back, deck title, active queue badge, undo, options, progress bar
  - RatingBar: persistent bottom bar with 14mm+ single/two-line rating buttons
  - CardView: single-document MuPDF card viewer with zero-recreate vertical centering & multi-page support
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
local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local ProgressWidget = require("ui/widget/progresswidget")
local RightContainer = require("ui/widget/container/rightcontainer")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalScrollBar = require("ui/widget/verticalscrollbar")
local VerticalSpan = require("ui/widget/verticalspan")
local _ = require("gettext")
local Screen = Device.screen

local Ui = {}

local NORMALIZE_CSS = [[
@page { margin: 0; }
html, body {
  margin: 0 !important;
  padding: 0 !important;
  font-size: 1em !important;
  line-height: 1.45;
  color: #000 !important;
  background-color: transparent !important;
}
body .card {
  font-size: 1em !important;
  line-height: 1.45;
  color: #000 !important;
  background-color: transparent !important;
  max-width: 100% !important;
  width: auto !important;
  margin: 0 !important;
  padding: 0 !important;
}
.mfe-wrap {
  max-width: 100% !important;
  width: 100% !important;
  margin: 0 !important;
  padding: 0 !important;
}
.cloze {
  font-weight: bold !important;
  color: #000 !important;
  border-bottom: 2px solid #000;
  padding-bottom: 1px;
}
.cloze-inactive { color: #222; }
img { max-width: 100% !important; height: auto; }
img.mj { vertical-align: middle; }
.mj-display { text-align: center; margin: 0.5em 0; }
hr, hr#answer, .mfe-divider {
  border: 0;
  border-top: 2px solid #444;
  margin: 0.85em 0;
}
.mfe-extra {
  font-size: 0.92em;
  color: #222 !important;
  line-height: 1.45;
}
]]

function Ui.buildCss(model_css)
    return (model_css or "") .. "\n" .. NORMALIZE_CSS
end

function Ui.mmToPx(mm)
    return math.floor(Screen:getDPI() * mm / 25.4 + 0.5)
end

--------------------------------------------------------------------------------
-- FastButton: instant e-ink tap without synchronous forceRePaint + yieldToEPDC
--------------------------------------------------------------------------------

local FastButton = InputContainer:extend{
    text = "",
    sub_text = nil,
    width = nil,
    height = nil,
    font_size = 22,
    sub_font_size = 16,
    bold = true,
    enabled = true,
    primary = false,
    accent = false,
    bordersize = nil,
    radius = nil,
    bordercolor = nil,
    background = nil,
    fgcolor = nil,
    padding_h = nil,
    align = "center",
    callback = nil,
    show_parent = nil,
}

function FastButton:init()
    self.bordersize = self.bordersize ~= nil and self.bordersize or Size.border.button
    self.radius = self.radius ~= nil and self.radius or Screen:scaleBySize(6)
    self.padding_h = self.padding_h ~= nil and self.padding_h or Screen:scaleBySize(8)
    self:_build()
    if Device:isTouchDevice() then
        self.ges_events = {
            TapFastButton = {
                GestureRange:new{
                    ges = "tap",
                    range = function() return self.dimen end,
                },
            },
        }
    end
end

function FastButton:_build()
    local fg = self.fgcolor or (self.enabled and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_GRAY_7)
    local sub_fg = self.enabled and Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_GRAY_9
    local bg = self.background
    if not bg then
        bg = self.primary and Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_WHITE
    end
    local bc = self.bordercolor
    if not bc then
        bc = self.enabled and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_GRAY_B
    end
    local bsize = self.bordersize
    if self.accent and self.enabled then
        bsize = math.max(bsize, Screen:scaleBySize(2))
    end

    local inner_w = self.width and math.max(10, self.width - 2 * bsize - 2 * self.padding_h) or nil
    local main_w = TextWidget:new{
        text = self.text or "",
        face = Font:getFace("cfont", self.font_size),
        bold = self.bold,
        fgcolor = fg,
        max_width = inner_w,
    }

    local content = main_w
    if self.sub_text and self.sub_text ~= "" then
        local sub_w = TextWidget:new{
            text = self.sub_text,
            face = Font:getFace("cfont", self.sub_font_size),
            bold = false,
            fgcolor = sub_fg,
            max_width = inner_w,
        }
        content = VerticalGroup:new{
            align = self.align == "left" and "left" or "center",
            sub_w,
            VerticalSpan:new{ width = Screen:scaleBySize(2) },
            main_w,
        }
    end

    local box_w = self.width and (self.width - 2 * bsize) or (content:getSize().w + 2 * self.padding_h)
    local box_h = self.height and (self.height - 2 * bsize) or (content:getSize().h + Screen:scaleBySize(10))

    local inner_container
    if self.align == "left" then
        inner_container = LeftContainer:new{
            dimen = Geom:new{ w = box_w - 2 * self.padding_h, h = box_h },
            content,
        }
    else
        inner_container = CenterContainer:new{
            dimen = Geom:new{ w = box_w, h = box_h },
            content,
        }
    end

    local frame = FrameContainer:new{
        width = self.width,
        height = self.height,
        padding_top = 0,
        padding_bottom = 0,
        padding_left = self.align == "left" and self.padding_h or 0,
        padding_right = self.align == "left" and self.padding_h or 0,
        margin = 0,
        bordersize = bsize,
        radius = self.radius,
        color = bc,
        background = bg,
        inner_container,
    }
    self[1] = frame
    self.dimen = Geom:new(frame:getSize())
end

function FastButton:setText(text, sub_text)
    self.text = text
    self.sub_text = sub_text
    self:_build()
end

function FastButton:setEnabled(enabled)
    if self.enabled == enabled then return end
    self.enabled = enabled
    self:_build()
end

function FastButton:onTapFastButton()
    if self.enabled and self.callback then
        self.callback()
    end
    return true
end

Ui.FastButton = FastButton

--------------------------------------------------------------------------------
-- TopBar: persistent reviewer header (back, title, N/L/R, undo, menu, progress)
--------------------------------------------------------------------------------

local TopBar = InputContainer:extend{
    width = nil,
    title = "",
    counts = nil,
    active_kind = nil, -- "new", "learn", "dayLearn", "review"
    can_undo = false,
    progress = 0,
    on_back = nil,
    on_undo = nil,
    on_menu = nil,
}

function TopBar:init()
    self.bar_h = math.max(Screen:scaleBySize(44), Ui.mmToPx(7))
    self.prog_h = Screen:scaleBySize(3)
    self.line_h = Size.line.thin
    self:_build()
end

function TopBar:_queuePill(letter, count, is_active)
    local txt = TextWidget:new{
        text = string.format("%s %d", letter, count or 0),
        face = Font:getFace("cfont", 17),
        bold = is_active,
        fgcolor = is_active and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_DARK_GRAY,
    }
    local sz = txt:getSize()
    if is_active then
        return VerticalGroup:new{
            align = "center",
            txt,
            LineWidget:new{
                dimen = Geom:new{ w = sz.w, h = Screen:scaleBySize(2) },
                background = Blitbuffer.COLOR_BLACK,
            },
        }
    end
    return txt
end

function TopBar:_build()
    local w = self.width
    local btn_w = math.max(Screen:scaleBySize(44), Ui.mmToPx(7.5))
    local h = self.bar_h

    local back_btn = FastButton:new{
        text = "←",
        width = btn_w,
        height = h,
        font_size = 24,
        bold = true,
        bordersize = 0,
        radius = 0,
        callback = self.on_back,
    }
    local undo_btn = FastButton:new{
        text = "↩",
        width = btn_w,
        height = h,
        font_size = 22,
        bold = true,
        enabled = self.can_undo,
        bordersize = 0,
        radius = 0,
        callback = self.on_undo,
    }
    local menu_btn = FastButton:new{
        text = "☰",
        width = btn_w,
        height = h,
        font_size = 22,
        bold = false,
        bordersize = 0,
        radius = 0,
        callback = self.on_menu,
    }

    local c = self.counts or { new = 0, learn = 0, review = 0 }
    local k = self.active_kind
    local counts_group = HorizontalGroup:new{
        align = "center",
        self:_queuePill("N", c.new, k == "new"),
        HorizontalSpan:new{ width = Screen:scaleBySize(8) },
        self:_queuePill("L", c.learn, k == "learn"),
        HorizontalSpan:new{ width = Screen:scaleBySize(8) },
        self:_queuePill("R", c.review, k == "review" or k == "dayLearn"),
    }
    local counts_w = counts_group:getSize().w
    local right_pad = Screen:scaleBySize(6)
    local title_max_w = math.max(Screen:scaleBySize(60), w - btn_w * 3 - counts_w - right_pad * 3)

    local title_w = TextWidget:new{
        text = self.title or _("All decks"),
        face = Font:getFace("cfont", 19),
        bold = true,
        max_width = title_max_w,
        fgcolor = Blitbuffer.COLOR_BLACK,
    }

    local row = HorizontalGroup:new{
        align = "center",
        back_btn,
        LeftContainer:new{
            dimen = Geom:new{ w = title_max_w + right_pad, h = h },
            title_w,
        },
        RightContainer:new{
            dimen = Geom:new{ w = counts_w + right_pad, h = h },
            counts_group,
        },
        undo_btn,
        menu_btn,
    }

    local prog = ProgressWidget:new{
        width = w,
        height = self.prog_h,
        margin_h = 0,
        margin_v = 0,
        radius = 0,
        bordersize = 0,
        bgcolor = Blitbuffer.COLOR_GRAY_E,
        fillcolor = Blitbuffer.COLOR_BLACK,
        percentage = math.max(0, math.min(1, self.progress or 0)),
    }

    self[1] = FrameContainer:new{
        width = w,
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "left",
            row,
            LineWidget:new{
                dimen = Geom:new{ w = w, h = self.line_h },
                background = Blitbuffer.COLOR_GRAY_B,
            },
            prog,
        },
    }
    self.dimen = Geom:new(self[1]:getSize())
end

function TopBar:update(opts)
    if opts.title ~= nil then self.title = opts.title end
    if opts.counts ~= nil then self.counts = opts.counts end
    self.active_kind = opts.active_kind
    if opts.can_undo ~= nil then self.can_undo = opts.can_undo end
    if opts.progress ~= nil then self.progress = opts.progress end
    self:_build()
end

function TopBar:getHeight()
    return self.dimen.h
end

Ui.TopBar = TopBar

--------------------------------------------------------------------------------
-- RatingBar: persistent bottom action area (14mm+ buttons)
--------------------------------------------------------------------------------

local RATING_NAMES = { _("Again"), _("Hard"), _("Good"), _("Easy") }

local RatingBar = InputContainer:extend{
    width = nil,
    button_mm = 14,
}

function RatingBar:init()
    self.pad_h = Screen:scaleBySize(10)
    self.pad_v = Screen:scaleBySize(8)
    self.gap = Screen:scaleBySize(7)
    self.line_h = Size.line.thin
    self:updateHeight(self.button_mm)
    self:setQuestionMode(function() end)
end

function RatingBar:updateHeight(mm)
    self.button_mm = mm or 14
    self.btn_h = math.max(Screen:scaleBySize(56), Ui.mmToPx(self.button_mm))
    self.total_h = self.line_h + self.pad_v * 2 + self.btn_h
end

function RatingBar:_wrap(content)
    self[1] = FrameContainer:new{
        width = self.width,
        height = self.total_h,
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "center",
            LineWidget:new{
                dimen = Geom:new{ w = self.width, h = self.line_h },
                background = Blitbuffer.COLOR_GRAY_B,
            },
            VerticalSpan:new{ width = self.pad_v },
            content,
            VerticalSpan:new{ width = self.pad_v },
        },
    }
    self.dimen = Geom:new(self[1]:getSize())
end

function RatingBar:setQuestionMode(on_reveal)
    local btn_w = self.width - 2 * self.pad_h
    local btn = FastButton:new{
        text = _("Show Answer"),
        sub_text = _("Tap anywhere on card to reveal"),
        width = btn_w,
        height = self.btn_h,
        font_size = 24,
        sub_font_size = 15,
        bold = true,
        primary = true,
        callback = on_reveal,
    }
    self:_wrap(btn)
end

function RatingBar:setAnswerMode(labels, on_rate)
    local inner_w = self.width - 2 * self.pad_h
    local btn_w = math.floor((inner_w - 3 * self.gap) / 4)
    local rem = inner_w - btn_w * 4 - 3 * self.gap
    local row = HorizontalGroup:new{ align = "center" }
    for r = 1, 4 do
        if r > 1 then
            row[#row + 1] = HorizontalSpan:new{ width = self.gap }
        end
        local lbl = labels and labels[r]
        local sub = (lbl and lbl ~= "" and lbl ~= "✓" and lbl ~= "—") and lbl or nil
        local w = btn_w + (r == 3 and rem or 0)
        row[#row + 1] = FastButton:new{
            text = RATING_NAMES[r],
            sub_text = sub,
            width = w,
            height = self.btn_h,
            font_size = 22,
            sub_font_size = 17,
            bold = true,
            primary = (r == 3),
            accent = (r == 3),
            callback = function()
                if on_rate then on_rate(r) end
            end,
        }
    end
    self:_wrap(row)
end

function RatingBar:setDoneMode(can_undo, on_decks, on_sync, on_undo)
    local inner_w = self.width - 2 * self.pad_h
    local btn_w = math.floor((inner_w - 2 * self.gap) / 3)
    local rem = inner_w - btn_w * 3 - 2 * self.gap
    local row = HorizontalGroup:new{
        align = "center",
        FastButton:new{
            text = _("Decks"),
            width = btn_w,
            height = self.btn_h,
            font_size = 21,
            primary = true,
            callback = on_decks,
        },
        HorizontalSpan:new{ width = self.gap },
        FastButton:new{
            text = _("Sync"),
            width = btn_w + rem,
            height = self.btn_h,
            font_size = 21,
            callback = on_sync,
        },
        HorizontalSpan:new{ width = self.gap },
        FastButton:new{
            text = _("Undo"),
            width = btn_w,
            height = self.btn_h,
            font_size = 21,
            enabled = can_undo,
            callback = on_undo,
        },
    }
    self:_wrap(row)
end

function RatingBar:getSize()
    return self.dimen
end

Ui.RatingBar = RatingBar

--------------------------------------------------------------------------------
-- CardView: single-document MuPDF viewer with zero-recreate vertical centering
--------------------------------------------------------------------------------

local CardView = InputContainer:extend{
    html = "",
    css = "",
    media_dir = nil,
    font_size = 26,
    width = 0,
    height = 0,
    align = "center", -- "center" or "top"
    dialog = nil,
    on_reveal = nil,
    on_rate = nil,
    tap_zones = "tb", -- "tb" (top=Again/bottom=Good), "lr" (left=Again/right=Good), or "off"
    is_revealed = false,
}

function CardView:_tapZoneMode()
    local tz = self.tap_zones
    if tz == false or tz == "off" or tz == nil then return "off" end
    if tz == "tb" then return "tb" end
    return "lr"
end

function CardView:init()
    self.pad_h = Screen:scaleBySize(14)
    self.pad_v = Screen:scaleBySize(10)
    self.hint_h = (self.is_revealed and self:_tapZoneMode() ~= "off") and Screen:scaleBySize(24) or 0
    self.scroll_w = Screen:scaleBySize(6)
    self.scroll_gap = Screen:scaleBySize(8)
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }

    local inner_w = self.width - 2 * self.pad_h
    local inner_h = math.max(60, self.height - 2 * self.pad_v - self.hint_h)
    self.inner_w = inner_w
    self.inner_h = inner_h

    -- First probe layout without scrollbar reserved? We reserve thin scrollbar space only if needed,
    -- or reserve a minimal margin cleanly; keeping a consistent width lets single-page cards stay centered.
    self.box_w = inner_w - self.scroll_w - self.scroll_gap
    self.htmlbox_widget = HtmlBoxWidget:new{
        dimen = Geom:new{ w = self.box_w, h = inner_h },
        dialog = self.dialog,
        highlight_text_selection = false,
    }
    self.htmlbox_widget:setContent(
        '<div class="card">' .. (self.html or "") .. "</div>",
        self.css,
        Screen:scaleBySize(self.font_size),
        false,
        nil,
        self.media_dir
    )

    self.page_count = self.htmlbox_widget.page_count or 1
    self.single_h = nil
    self.top_pad = 0
    if self.page_count == 1 and self.align == "center" then
        local used = self.htmlbox_widget:getSinglePageHeight()
        if used and used > 0 and used < inner_h then
            self.single_h = used
            self.top_pad = math.floor((inner_h - used) * 0.35)
        end
    end

    if self.page_count > 1 then
        self.v_scroll_bar = VerticalScrollBar:new{
            enable = true,
            width = self.scroll_w,
            height = inner_h,
            scroll_callback = function(ratio)
                self:scrollToRatio(ratio)
            end,
        }
        self:_updateScrollBar(false)
    end

    if Device:isTouchDevice() then
        self.ges_events = {
            TapCard = {
                GestureRange:new{
                    ges = "tap",
                    range = function() return self.dimen end,
                },
            },
            SwipeCard = {
                GestureRange:new{
                    ges = "swipe",
                    range = function() return self.dimen end,
                },
            },
        }
    end

    if Device:hasKeys() then
        self.key_events = {
            ScrollDown = { { Device.input.group.PgFwd } },
            ScrollUp = { { Device.input.group.PgBack } },
        }
    end
end

function CardView:prepareRender()
    if self.htmlbox_widget then
        self.htmlbox_widget:_render()
    end
end

function CardView:_updateScrollBar(draw)
    if not self.v_scroll_bar then return end
    local hb = self.htmlbox_widget
    local low = (hb.page_number - 1) / hb.page_count
    local high = hb.page_number / hb.page_count
    self.v_scroll_bar:set(low, high)
    if draw and self.v_scroll_bar.dimen then
        UIManager:setDirty(self.dialog or self, function()
            return "ui", self.dimen
        end)
    end
end

function CardView:scrollToRatio(ratio)
    local hb = self.htmlbox_widget
    local target = math.max(1, math.min(hb.page_count, math.floor(ratio * hb.page_count) + 1))
    if target ~= hb.page_number then
        hb:gotoPage(target)
        self:_updateScrollBar(true)
    end
end

function CardView:turnPage(delta)
    local hb = self.htmlbox_widget
    local target = hb.page_number + delta
    if target < 1 or target > hb.page_count then
        return false
    end
    hb:gotoPage(target)
    self:_updateScrollBar(true)
    return true
end

function CardView:onTapCard(_arg, ges)
    local rel_x = (ges and ges.pos) and (ges.pos.x - self.dimen.x) or nil
    local rel_y = (ges and ges.pos) and (ges.pos.y - self.dimen.y) or nil
    if not self.is_revealed then
        if self.page_count > 1 and rel_x then
            if rel_x < self.dimen.w * 0.30 then
                if self:turnPage(-1) then return true end
            else
                if self:turnPage(1) then return true end
            end
        end
        if self.on_reveal then
            self.on_reveal()
        end
        return true
    end

    -- Answer side: paginate long multi-page cards first, then support tap zones.
    if self.page_count > 1 and rel_x then
        if rel_x < self.dimen.w * 0.30 then
            if self:turnPage(-1) then return true end
        else
            if self:turnPage(1) then return true end
        end
    end
    local tz_mode = self:_tapZoneMode()
    if tz_mode == "tb" and self.on_rate and rel_y then
        if rel_y < self.dimen.h * 0.45 then
            self.on_rate(1) -- Again
        elseif rel_y > self.dimen.h * 0.55 then
            self.on_rate(3) -- Good
        end
    elseif tz_mode == "lr" and self.on_rate and rel_x then
        if rel_x < self.dimen.w * 0.45 then
            self.on_rate(1) -- Again
        elseif rel_x > self.dimen.w * 0.55 then
            self.on_rate(3) -- Good
        end
    end
    return true
end

function CardView:onSwipeCard(_arg, ges)
    if not ges then return false end
    if self.page_count > 1 then
        if ges.direction == "north" or ges.direction == "west" then
            if self:turnPage(1) then return true end
        elseif ges.direction == "south" or ges.direction == "east" then
            if self:turnPage(-1) then return true end
        end
    end
    if (ges.direction == "west" or ges.direction == "east") and not self.is_revealed and self.on_reveal then
        self.on_reveal()
        return true
    end
    return false
end

function CardView:onScrollDown()
    if self.page_count > 1 and self:turnPage(1) then
        return true
    end
    return false
end

function CardView:onScrollUp()
    if self.page_count > 1 and self:turnPage(-1) then
        return true
    end
    return false
end

function CardView:getSize()
    return self.dimen
end

function CardView:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    bb:paintRect(x, y, self.dimen.w, self.dimen.h, Blitbuffer.COLOR_WHITE)

    local hb = self.htmlbox_widget
    hb:_render()
    local hx = x + self.pad_h + (self.page_count == 1 and math.floor((self.scroll_w + self.scroll_gap) / 2) or 0)
    local hy = y + self.pad_v + self.top_pad
    hb.dimen.x = hx
    hb.dimen.y = hy
    local max_h = math.max(1, self.dimen.h - self.pad_v - self.hint_h - self.top_pad)
    local draw_h = math.min(hb.dimen.h, max_h)
    bb:blitFrom(hb.bb, hx, hy, 0, 0, hb.dimen.w, draw_h)

    if self.page_count > 1 and self.v_scroll_bar then
        local sx = x + self.dimen.w - self.pad_h - self.scroll_w
        local sy = y + self.pad_v
        self.v_scroll_bar:paintTo(bb, sx, sy)

        local badge = TextWidget:new{
            text = string.format("%d / %d", hb.page_number, self.page_count),
            face = Font:getFace("cfont", 14),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        }
        local bsz = badge:getSize()
        local bx = sx - bsz.w - Screen:scaleBySize(6)
        local by = y + self.dimen.h - self.pad_v - self.hint_h - bsz.h
        bb:paintRect(bx - 4, by - 2, bsz.w + 8, bsz.h + 4, Blitbuffer.COLOR_WHITE)
        badge:paintTo(bb, bx, by)
    end

    local tz_mode = self:_tapZoneMode()
    if self.is_revealed and tz_mode ~= "off" and self.hint_h > 0 then
        local again_txt = tz_mode == "tb" and _("▲ Tap top: Again") or _("◀ Tap left: Again")
        local good_txt = tz_mode == "tb" and _("Tap bottom: Good ▼") or _("Tap right: Good ▶")
        local left_hint = TextWidget:new{
            text = again_txt,
            face = Font:getFace("cfont", 13),
            fgcolor = Blitbuffer.COLOR_GRAY_7,
        }
        local right_hint = TextWidget:new{
            text = good_txt,
            face = Font:getFace("cfont", 13),
            fgcolor = Blitbuffer.COLOR_GRAY_7,
        }
        local hy_hint = y + self.dimen.h - self.hint_h + math.floor((self.hint_h - left_hint:getSize().h) / 2)
        left_hint:paintTo(bb, x + self.pad_h, hy_hint)
        right_hint:paintTo(bb, x + self.dimen.w - self.pad_h - right_hint:getSize().w, hy_hint)
    end
end

function CardView:free()
    if self.htmlbox_widget then
        self.htmlbox_widget:free()
        self.htmlbox_widget = nil
    end
end

Ui.CardView = CardView

return Ui
