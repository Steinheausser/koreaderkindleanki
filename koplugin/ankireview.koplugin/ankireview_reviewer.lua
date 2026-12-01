--[[--
High-speed full-screen offline reviewer:
  - Persistent TopBar + CardContainer + RatingBar (swaps only the card view)
  - Single-document CardView per side with CSS normalization & vertical centering
  - 1-card Undo cache (instant <15ms restore), background prefetch, smart reveal guard
  - Debounced disk flush (5s idle / every 10 answers) and throttled pack check
]]

local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local InputContainer = require("ui/widget/container/inputcontainer")
local Notification = require("ui/widget/notification")
local Scheduler = require("ankireview_scheduler")
local Size = require("ui/size")
local Store = require("ankireview_store")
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

local REVEAL_BUTTON_GUARD = 0.22 -- prevents accidental double-tap rating right after reveal
local PACK_CHECK_INTERVAL = 60   -- seconds between pack.json mtime checks while reviewing
local FLUSH_IDLE_SECS = 5        -- write answers after 5s idle (or every 10 answers)

local FONT_DEFAULT, FONT_MIN, FONT_MAX = 26, 16, 48
local BUTTON_MM_DEFAULT, BUTTON_MM_MIN, BUTTON_MM_MAX = 14, 10, 22
local FULL_REFRESH_DEFAULT, FULL_REFRESH_MIN, FULL_REFRESH_MAX = 15, 5, 50

local RATING_NAMES = { _("Again"), _("Hard"), _("Good"), _("Easy") }

local Reviewer = InputContainer:extend{
    store = nil,
    did = nil,
    deck_name = nil,
    settings = nil,
    on_sync = nil,
    on_close = nil,
    covers_fullscreen = true,
}

function Reviewer.fontSize(settings)
    local fs = tonumber(settings and settings.font_size) or FONT_DEFAULT
    return math.max(FONT_MIN, math.min(FONT_MAX, fs))
end

function Reviewer.buttonMm(settings)
    local mm = tonumber(settings and settings.button_mm) or BUTTON_MM_DEFAULT
    return math.max(BUTTON_MM_MIN, math.min(BUTTON_MM_MAX, mm))
end

function Reviewer.cardAlign(settings)
    return (settings and settings.card_align == "top") and "top" or "center"
end

function Reviewer.tapZones(settings)
    local v = settings and settings.tap_zones
    if v == false or v == "off" then return "off" end
    if v == "lr" then return "lr" end
    return "tb"
end

function Reviewer.cycleTapZones(settings)
    local cur = Reviewer.tapZones(settings)
    if cur == "tb" then return "lr" end
    if cur == "lr" then return "off" end
    return "tb"
end

function Reviewer.tapZonesLabel(settings)
    local mode = Reviewer.tapZones(settings)
    if mode == "tb" then return _("Top=Again / Bottom=Good") end
    if mode == "lr" then return _("Left=Again / Right=Good") end
    return _("Off")
end

function Reviewer.fullRefreshEvery(settings)
    local n = tonumber(settings and settings.full_refresh_every) or FULL_REFRESH_DEFAULT
    return math.max(FULL_REFRESH_MIN, math.min(FULL_REFRESH_MAX, n))
end

function Reviewer.showFontSizeDialog(settings, on_change)
    local SpinWidget = require("ui/widget/spinwidget")
    UIManager:show(SpinWidget:new{
        title_text = _("Card font size"),
        value = Reviewer.fontSize(settings),
        value_min = FONT_MIN,
        value_max = FONT_MAX,
        value_step = 1,
        value_hold_step = 4,
        default_value = FONT_DEFAULT,
        callback = function(spin)
            settings.font_size = spin.value
            G_reader_settings:saveSetting("ankireview", settings)
            if on_change then on_change() end
        end,
    })
end

function Reviewer.showButtonSizeDialog(settings, on_change)
    local SpinWidget = require("ui/widget/spinwidget")
    UIManager:show(SpinWidget:new{
        title_text = _("Answer button height (mm)"),
        value = Reviewer.buttonMm(settings),
        value_min = BUTTON_MM_MIN,
        value_max = BUTTON_MM_MAX,
        value_step = 1,
        value_hold_step = 3,
        default_value = BUTTON_MM_DEFAULT,
        callback = function(spin)
            settings.button_mm = spin.value
            G_reader_settings:saveSetting("ankireview", settings)
            if on_change then on_change() end
        end,
    })
end

function Reviewer.showFullRefreshDialog(settings, on_change)
    local SpinWidget = require("ui/widget/spinwidget")
    UIManager:show(SpinWidget:new{
        title_text = _("Full e-ink refresh every N cards"),
        value = Reviewer.fullRefreshEvery(settings),
        value_min = FULL_REFRESH_MIN,
        value_max = FULL_REFRESH_MAX,
        value_step = 5,
        value_hold_step = 10,
        default_value = FULL_REFRESH_DEFAULT,
        callback = function(spin)
            settings.full_refresh_every = spin.value
            G_reader_settings:saveSetting("ankireview", settings)
            if on_change then on_change() end
        end,
    })
end

--- Keep helper exported for compatibility/tests.
function Reviewer.splitAnswer(html)
    local s, e = html:find("<[hH][rR]%s+[^>]-[iI][dD]%s*=%s*[\"']?[aA][nN][sS][wW][eE][rR]")
    if not s or not html:sub(e + 1, e + 1):find("^[\"'%s/>]") then return nil end
    e = html:find(">", e + 1, true)
    if not e then return nil end
    local q = html:sub(1, s - 1)
    local visible = q:find("<[iI][mM][gG][%s>]") or q:find("<[sS][vV][gG][%s>]")
        or q:gsub("<[^>]*>", ""):gsub("&nbsp;", ""):gsub("%s+", "") ~= ""
    if not visible then return nil end
    return q, html:sub(e + 1)
end

function Reviewer:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.settings = self.settings or G_reader_settings:readSetting("ankireview", {})
    self.answers_shown = 0
    self.tally = { 0, 0, 0, 0, n = 0, ms = 0 }
    self.session_started = false
    self.css_cache = {}
    self.live_view = nil
    self.undo_cache = nil
    self.prefetch = nil
    self._last_pack_check = socket.gettime()

    if Device:hasKeys() then
        self.key_events.Close = { { Device.input.group.Back } }
        self.key_events.Forward = { { Device.input.group.PgFwd } }
        self.key_events.Backward = { { Device.input.group.PgBack } }
    end

    self._flush_task = function() self:flushAnswers(true) end

    local w = self.dimen.w
    self.topbar = Ui.TopBar:new{
        width = w,
        title = self.deck_name or _("All decks"),
        on_back = function() self:onClose() end,
        on_undo = function() self:onUndo() end,
        on_menu = function() self:openMenu() end,
    }
    self.ratingbar = Ui.RatingBar:new{
        width = w,
        button_mm = Reviewer.buttonMm(self.settings),
    }
    self:_recomputeRegions()

    self.card_slot = FrameContainer:new{
        width = w,
        height = self.content_h,
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalSpan:new{ width = self.content_h },
    }
    self[1] = FrameContainer:new{
        width = w,
        height = self.dimen.h,
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "center",
            self.topbar,
            self.card_slot,
            self.ratingbar,
        },
    }

    self:reload()
end

function Reviewer:_recomputeRegions()
    local w, h = self.dimen.w, self.dimen.h
    local tb_h = self.topbar:getHeight()
    local rb_h = self.ratingbar:getSize().h
    self.tb_h = tb_h
    self.content_w = w
    self.content_h = math.max(100, h - tb_h - rb_h)
    self.content_region = Geom:new{ x = 0, y = tb_h, w = w, h = self.content_h }
    if self.card_slot then
        self.card_slot.height = self.content_h
    end
end

function Reviewer:flushAnswers(force)
    if self._flush_task then
        UIManager:unschedule(self._flush_task)
    end
    local ok, err = self.store:flushIfNeeded(force)
    if ok == true then
        self.flush_failed = false
    elseif ok == nil and not self.flush_failed then
        self.flush_failed = true
        logger.err("ankireview: cannot save answers:", err)
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new{
            text = T(_("Could not save your answers: %1\n\nSaving is tried again after each answer."), tostring(err)),
        })
    end
    return ok
end

function Reviewer:_scheduleFlush()
    UIManager:unschedule(self._flush_task)
    if self.store.unflushed_count >= 10 then
        UIManager:tickAfterNext(self._flush_task)
    else
        UIManager:scheduleIn(FLUSH_IDLE_SECS, self._flush_task)
    end
end

function Reviewer:dropUndoCache()
    if self.undo_cache then
        if self.undo_cache.card_view and self.undo_cache.card_view ~= self.live_view then
            self.undo_cache.card_view:free()
        end
        self.undo_cache = nil
    end
end

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

function Reviewer:reload(undone_cid, force_rebuild)
    UIManager:unschedule(self._wake)
    self:dropPrefetch()
    if not undone_cid then
        self:dropUndoCache()
    end

    local pack, err, detail = self.store:loadPack()
    self._last_pack_check = socket.gettime()
    if not pack then
        self.pack, self.sched, self.current = nil, nil, nil
        self.message = { title = _("No cards to review"), text = Store.errorText(err, detail, self.store.folder) }
        return self:render("ui")
    end
    self.message = nil
    if pack ~= self.pack then
        self.pack = pack
        self.css_cache = {}
        self:dropUndoCache()
    end
    if not self.session_started then
        self.store:cleanup(pack, self.store:loadAck())
        self.store:startSession()
        self.session_started = true
    end
    local sched, _, ack = self.store:getScheduler(force_rebuild)
    self.ack = ack
    self.sched = sched
    self:showNext(undone_cid)
end

function Reviewer:showNext(undone_cid)
    UIManager:unschedule(self._wake)
    local now = socket.gettime()
    local st, q = self.sched:queue(now, self.did)
    if undone_cid then
        local u = self.sched.cards[undone_cid]
        if u and not u.done and (not self.did or u.card.did == self.did) then st = u end
    end
    if self.nothing_due_at_start == nil then
        self.nothing_due_at_start = (st == nil)
        self.initial_total = q.new + q.learn + q.review
    end
    self.counts = q
    self.current = st
    self.revealed = st ~= nil and undone_cid ~= nil and st.card.cid == undone_cid
    self.button_guard_until = nil
    self.labels = st and self.sched:labels(st)

    local mode = "ui"
    if st then
        self.shown_at = now
        local full_every = Reviewer.fullRefreshEvery(self.settings)
        if self.answers_shown > 0 and self.answers_shown % full_every == 0 and not self.revealed then
            mode = "full"
        end
    elseif q.next_learn then
        local wait = math.max(1, math.floor(q.next_learn - now))
        self._wake = self._wake or function() self:reload() end
        UIManager:scheduleIn(wait + 1, self._wake)
    end
    self:render(mode)
end

function Reviewer:reveal(from_button)
    if not self.current or self.revealed then return end
    self.revealed = true
    local need_guard = from_button or (Reviewer.tapZones(self.settings) ~= "off")
    self.button_guard_until = need_guard and (socket.gettime() + REVEAL_BUTTON_GUARD) or nil
    self:render("ui", true)
end

function Reviewer:answer(rating)
    local st = self.current
    if not st or not self.revealed then return end
    local now = socket.gettime()
    if self.button_guard_until and now < self.button_guard_until then return end

    local entry = self.store:append{
        cid = st.card.cid,
        rating = rating,
        answered_at_ms = math.floor(now * 1000),
        taken_ms = math.floor((now - (self.shown_at or now)) * 1000),
        pack_id = self.pack.pack_id,
    }

    -- Save current answer CardView in 1-card Undo cache before moving on
    self:dropUndoCache()
    if self.live_view and self.live_view.is_revealed then
        self.undo_cache = {
            cid = st.card.cid,
            w = self.content_w,
            h = self.content_h,
            font = Reviewer.fontSize(self.settings),
            align = Reviewer.cardAlign(self.settings),
            tap_zones = Reviewer.tapZones(self.settings),
            card_view = self.live_view,
        }
    end

    self.tally[rating] = self.tally[rating] + 1
    self.tally.n = self.tally.n + 1
    self.tally.ms = self.tally.ms + entry.taken_ms
    self.answers_shown = self.answers_shown + 1
    self.sched:answer(st, rating, entry.answered_at_ms / 1000, entry)
    self.store:syncScheduler(self.sched)
    self:_scheduleFlush()

    if now - (self._last_pack_check or 0) >= PACK_CHECK_INTERVAL then
        self._last_pack_check = now
        local pack = self.store:loadPack()
        if pack and pack ~= self.pack then
            return self:reload()
        end
    end
    self:showNext()
end

function Reviewer:onUndo()
    if not self.ack or not self.store:canUndo(self.ack) then return true end
    local entry = self.store:undo()
    if not entry then return true end
    local r = entry.rating
    if self.tally[r] and self.tally[r] > 0 then
        self.tally[r] = self.tally[r] - 1
        self.tally.n = self.tally.n - 1
        self.tally.ms = math.max(0, self.tally.ms - (entry.taken_ms or 0))
    end
    self:reload(entry.cid)
    UIManager:show(Notification:new{
        text = T(_("Undid last answer (%1)"), RATING_NAMES[r] or tostring(r)),
    })
    return true
end

--------------------------------------------------------------------------------
-- Rendering
--------------------------------------------------------------------------------

function Reviewer:cssFor(mid)
    local css = self.css_cache[mid]
    if not css then
        css = Ui.buildCss(self.pack and self.pack.css and self.pack.css[mid])
        self.css_cache[mid] = css
    end
    return css
end

function Reviewer:buildCardView(st, is_answer, width, height)
    local q, a = self.store:cardHtml(st.card, self.pack)
    local html = is_answer and a or q
    local media_dir = self.store:prepareMedia(html, self.pack)
    return Ui.CardView:new{
        html = html,
        css = self:cssFor(st.card.mid),
        media_dir = media_dir,
        font_size = Reviewer.fontSize(self.settings),
        width = width,
        height = height,
        align = Reviewer.cardAlign(self.settings),
        dialog = self,
        is_revealed = is_answer,
        tap_zones = Reviewer.tapZones(self.settings),
        on_reveal = function() self:reveal(false) end,
        on_rate = function(r) self:answer(r) end,
    }
end

function Reviewer:doneContent(width, height)
    local lines = {}
    local title
    if self.message then
        title = self.message.title
        lines[#lines + 1] = self.message.text
    else
        title = _("Session Complete")
        local t = self.tally
        if t.n > 0 then
            local mins = t.ms / 60000
            local time_str = mins >= 1 and T(_("%1 min"), math.floor(mins + 0.5))
                or T(_("%1 s"), math.floor(t.ms / 1000 + 0.5))
            local avg_s = string.format("%.1fs/card", (t.ms / 1000) / t.n)
            lines[#lines + 1] = T(_("Reviewed %1 · %2 (%3)"), t.n, time_str, avg_s)
            lines[#lines + 1] = T(_("Again %1 · Hard %2 · Good %3 · Easy %4"), t[1], t[2], t[3], t[4])
            lines[#lines + 1] = ""
        end
        if self.nothing_due_at_start and t.n == 0 then
            lines[#lines + 1] = _("No cards were due in this pack. Sync with your PC to get new cards.")
        else
            lines[#lines + 1] = _("No more cards due right now.")
        end
        local next_learn = self.counts and self.counts.next_learn
        if next_learn then
            local wait = math.max(1, math.floor(next_learn - socket.gettime()))
            lines[#lines + 1] = T(_("Next learning card in %1."), Scheduler.formatDelay(wait))
        end
        lines[#lines + 1] = ""
        local waiting = #self.sched.pending
        if waiting > 0 then
            lines[#lines + 1] = T(N_("1 answer waiting to reach Anki.",
                "%1 answers waiting to reach Anki.", waiting), waiting)
        end
    end

    local inner_w = width - Screen:scaleBySize(40)
    return CenterContainer:new{
        dimen = Geom:new{ w = width, h = height },
        VerticalGroup:new{
            align = "center",
            TextWidget:new{
                text = title,
                face = Font:getFace("cfont", 26),
                bold = true,
                fgcolor = Blitbuffer.COLOR_BLACK,
            },
            VerticalSpan:new{ width = Screen:scaleBySize(16) },
            TextBoxWidget:new{
                text = table.concat(lines, "\n"),
                face = Font:getFace("cfont", 19),
                width = inner_w,
                alignment = "center",
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            },
        },
    }
end

function Reviewer:render(refresh, partial_region)
    local can_undo = self.ack ~= nil and self.store:canUndo(self.ack)
    local rem = self.counts and (self.counts.new + self.counts.learn + self.counts.review) or 0
    local denom = math.max(1, self.tally.n + rem)
    local prog = self.tally.n / denom

    self.topbar:update{
        title = self.deck_name or _("All decks"),
        counts = self.counts,
        active_kind = self.current and self.current.kind or nil,
        can_undo = can_undo,
        progress = prog,
    }

    if self.current and self.revealed then
        self.ratingbar:setAnswerMode(self.labels, function(r) self:answer(r) end)
    elseif self.current then
        self.ratingbar:setQuestionMode(function() self:reveal(true) end)
    else
        self.ratingbar:setDoneMode(
            can_undo,
            function() self:onClose() end,
            function()
                self:flushAnswers(true)
                if self.on_sync then self.on_sync(function() self:reload(nil, true) end) end
            end,
            function() self:onUndo() end
        )
    end
    self:_recomputeRegions()

    local old_live = self.live_view
    local new_view, content_widget
    if self.current then
        local want_kind = self.revealed and "answer" or "question"
        local p = self:takePrefetch(want_kind, self.current, self.content_w, self.content_h)
        if p then
            new_view = p.card_view
        elseif self.revealed and self.undo_cache and self.undo_cache.cid == self.current.card.cid
                and self.undo_cache.w == self.content_w and self.undo_cache.h == self.content_h
                and self.undo_cache.font == Reviewer.fontSize(self.settings)
                and self.undo_cache.align == Reviewer.cardAlign(self.settings)
                and self.undo_cache.tap_zones == Reviewer.tapZones(self.settings) then
            new_view = self.undo_cache.card_view
            self.undo_cache = nil
        else
            new_view = self:buildCardView(self.current, self.revealed, self.content_w, self.content_h)
        end
        content_widget = new_view
    else
        self:dropPrefetch()
        content_widget = self:doneContent(self.content_w, self.content_h)
    end

    if old_live and old_live ~= new_view and not (self.undo_cache and self.undo_cache.card_view == old_live) then
        old_live:free()
    end
    self.live_view = new_view

    self.card_slot[1] = content_widget
    self.card_slot.dimen = Geom:new{ w = self.content_w, h = self.content_h }

    local region = partial_region
        and Geom:new{ x = 0, y = self.tb_h, w = self.dimen.w, h = self.dimen.h - self.tb_h }
        or self.dimen
    UIManager:setDirty(self, function() return refresh or "ui", region end)
    if self.current then
        self:schedulePrefetch()
    end
end

--------------------------------------------------------------------------------
-- Background prefetch
--------------------------------------------------------------------------------

function Reviewer:schedulePrefetch()
    self:dropPrefetch()
    local st, revealed = self.current, self.revealed
    self._prefetch_task = function()
        self._prefetch_task = nil
        if self.closed or self.current ~= st or self.revealed ~= revealed then return end
        local kind, target, is_ans = "answer", st, true
        if revealed then
            kind, is_ans = "question", false
            target = self.sched:predictNext(socket.gettime(), self.did, st)
            if not target then return end
        end
        local ok, cv = pcall(self.buildCardView, self, target, is_ans, self.content_w, self.content_h)
        if not ok then
            logger.warn("ankireview: prefetch failed:", cv)
            return
        end
        cv:prepareRender()
        self.prefetch = {
            kind = kind,
            st = target,
            w = self.content_w,
            h = self.content_h,
            font = Reviewer.fontSize(self.settings),
            align = Reviewer.cardAlign(self.settings),
            tap_zones = Reviewer.tapZones(self.settings),
            card_view = cv,
        }
    end
    UIManager:scheduleIn(revealed and 0.15 or 0.08, self._prefetch_task)
end

function Reviewer:takePrefetch(kind, st, w, h)
    local p = self.prefetch
    self.prefetch = nil
    if not p then return nil end
    if p.kind == kind and p.st == st and p.w == w and p.h == h
            and p.font == Reviewer.fontSize(self.settings)
            and p.align == Reviewer.cardAlign(self.settings)
            and p.tap_zones == Reviewer.tapZones(self.settings) then
        return p
    end
    p.card_view:free()
    return nil
end

function Reviewer:dropPrefetch()
    if self._prefetch_task then
        UIManager:unschedule(self._prefetch_task)
        self._prefetch_task = nil
    end
    if self.prefetch then
        self.prefetch.card_view:free()
        self.prefetch = nil
    end
end

--------------------------------------------------------------------------------
-- Options Popover
--------------------------------------------------------------------------------

function Reviewer:openMenu()
    local dialog
    local function changeFont(delta)
        local cur = Reviewer.fontSize(self.settings)
        local nxt = math.max(FONT_MIN, math.min(FONT_MAX, cur + delta))
        if nxt ~= cur then
            self.settings.font_size = nxt
            G_reader_settings:saveSetting("ankireview", self.settings)
            self:dropPrefetch()
            self:dropUndoCache()
            self:render("ui")
        end
        UIManager:close(dialog)
        self:openMenu()
    end
    local function changeBtn(delta)
        local cur = Reviewer.buttonMm(self.settings)
        local nxt = math.max(BUTTON_MM_MIN, math.min(BUTTON_MM_MAX, cur + delta))
        if nxt ~= cur then
            self.settings.button_mm = nxt
            G_reader_settings:saveSetting("ankireview", self.settings)
            self.ratingbar:updateHeight(nxt)
            self:_recomputeRegions()
            self:dropPrefetch()
            self:dropUndoCache()
            self:render("ui")
        end
        UIManager:close(dialog)
        self:openMenu()
    end

    local fs = Reviewer.fontSize(self.settings)
    local mm = Reviewer.buttonMm(self.settings)
    local align_lbl = Reviewer.cardAlign(self.settings) == "center" and _("Centered") or _("Top")
    local tz_lbl = Reviewer.tapZonesLabel(self.settings)

    dialog = ButtonDialog:new{
        title = _("Review Options"),
        buttons = {
            {
                { text = "A−", callback = function() changeFont(-2) end },
                { text = T(_("Font: %1"), fs), enabled = false },
                { text = "A+", callback = function() changeFont(2) end },
            },
            {
                { text = "−", callback = function() changeBtn(-1) end },
                { text = T(_("Buttons: %1 mm"), mm), enabled = false },
                { text = "+", callback = function() changeBtn(1) end },
            },
            {{
                text = T(_("Tap zones: %1"), tz_lbl),
                callback = function()
                    self.settings.tap_zones = Reviewer.cycleTapZones(self.settings)
                    G_reader_settings:saveSetting("ankireview", self.settings)
                    self:dropPrefetch()
                    self:dropUndoCache()
                    self:render("ui")
                    UIManager:close(dialog)
                    self:openMenu()
                end,
            }},
            {{
                text = T(_("Card alignment: %1"), align_lbl),
                callback = function()
                    self.settings.card_align = Reviewer.cardAlign(self.settings) == "center" and "top" or "center"
                    G_reader_settings:saveSetting("ankireview", self.settings)
                    self:dropPrefetch()
                    self:dropUndoCache()
                    self:render("ui")
                    UIManager:close(dialog)
                    self:openMenu()
                end,
            }},
            {{
                text = _("Full refresh (clear ghosting)"),
                callback = function()
                    UIManager:close(dialog)
                    self:render("full")
                end,
            }},
            {{
                text = _("Refresh pack from disk"),
                callback = function()
                    UIManager:close(dialog)
                    self:reload(nil, true)
                end,
            }},
            {{
                text = _("Sync with PC"),
                callback = function()
                    UIManager:close(dialog)
                    self:flushAnswers(true)
                    if self.on_sync then self.on_sync(function() self:reload(nil, true) end) end
                end,
            }},
            {{
                text = _("Back to Decks"),
                callback = function()
                    UIManager:close(dialog)
                    self:onClose()
                end,
            }},
        },
    }
    UIManager:show(dialog)
end

--------------------------------------------------------------------------------
-- Input & Lifecycle
--------------------------------------------------------------------------------

function Reviewer:onForward()
    if not self.current then return true end
    if self.live_view and self.live_view:onScrollDown() then return true end
    if self.revealed then self:answer(Scheduler.GOOD) else self:reveal(false) end
    return true
end

function Reviewer:onBackward()
    if self.live_view and self.live_view:onScrollUp() then return true end
    return self:onUndo()
end

function Reviewer:onClose()
    UIManager:close(self, "full")
    if self.on_close then self.on_close() end
    return true
end

function Reviewer:onCloseWidget()
    self.closed = true
    if self.session_started then self:flushAnswers(true) end
    UIManager:unschedule(self._wake)
    UIManager:unschedule(self._flush_task)
    self:dropPrefetch()
    self:dropUndoCache()
    if self.live_view then
        self.live_view:free()
        self.live_view = nil
    end
    self.store:closeHandles()
end

return Reviewer
