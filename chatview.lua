-- Full-screen chat window, drawn in the style of Twitch Chat Neo.
local Device = require("device")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local IconWidget = require("ui/widget/iconwidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local Widget = require("ui/widget/widget")
local UI = require("kindlerino_theme")
local Render = require("kindlerino_render")
local _ = require("gettext")
local Screen = Device.screen

-- A real Widget, so KOReader's event propagation is safe with it.
local Surface = Widget:extend{}
function Surface:getSize() return self.view.dimen end
function Surface:paintTo(bb, x, y) self.view:paint(bb, x, y) end

local ChatView = InputContainer:extend{
    client = nil,
    plugin = nil,
    covers_fullscreen = true,
}

function ChatView:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    if Device:hasKeys() then
        self.key_events.Close = { { Device.input.group.Back } }
        self.key_events.Older = { { Device.input.group.PgBack } }
        self.key_events.Newer = { { Device.input.group.PgFwd } }
        self.key_events.OpenMenu = { { "Menu" } }
    end
    if Device:isTouchDevice() then
        for name, gesture in pairs({ Tap = "tap", Hold = "hold", Swipe = "swipe" }) do
            self.ges_events[name] = { GestureRange:new{ ges = gesture, range = self.dimen } }
        end
    end
    self.renderer = Render:new()
    self.pad = Size.padding.large
    self.page_start = setmetatable({}, { __mode = "k" })
    self.page_height = setmetatable({}, { __mode = "k" })
    -- laid-out copies of messages, one set for channel tabs and one for Mentions
    self.records = { setmetatable({}, { __mode = "k" }), setmetatable({}, { __mode = "k" }) }
    self.pages_turned = 0
    self.last_render = 0
    self.tick = function() self:poll() end
    self[1] = Surface:new{ view = self }
    self:build()
end

-- Layout ------------------------------------------------------------------

-- Show emotes as :name: on screen only. The message itself is not changed.
function ChatView:markEmotes(text, m)
    if not text or not self.plugin.settings:nilOrTrue("emote_colons") then return text end
    local third_party = self.plugin:emoteLookup(m.channel)
    -- Twitch sends no emote positions for our own messages, so use the names seen in chat.
    local twitch = m.own and self.client.seen_emotes or m.emotes or {}
    return (text:gsub("%S+", function(word)
        if word:match("^[%w_]+$") and (third_party[word] or twitch[word]) then
            return ":" .. word .. ":"
        end
    end))
end

function ChatView:twelveHour()
    local choice = self.plugin.settings:readSetting("clock12")
    if choice == nil then choice = G_reader_settings:readSetting("twelve_hour_clock") end -- KOReader's own choice
    return choice == true
end

function ChatView:clockText(time)
    if not self:twelveHour() then return os.date("%H:%M", time) end
    local t = os.date("*t", time)
    return string.format("%d:%02d %s", (t.hour - 1) % 12 + 1, t.min, t.hour < 12 and "AM" or "PM")
end

function ChatView:record(m)
    local mentions = self.client.active == self.client.MENTIONS
    local cache = self.records[mentions and 2 or 1]
    local rec = cache[m]
    -- emote lists arrive after the first messages, so lay those out again
    local version = m.kind == "system" and ""
        or (self.plugin.settings:nilOrTrue("emote_colons") and self.plugin:emoteVersion(m.channel) or "off")
    if m.kind ~= "system" then version = version .. (self:twelveHour() and "/12" or "/24") end
    if rec and rec.deleted == (m.deleted or false) and rec.version == version then return rec end
    if m.kind == "system" then
        rec = { kind = "system", text = m.text, deleted = false }
    else
        local body = m.deleted and "<message deleted>" or self:markEmotes(m.text, m)
        rec = {
            kind = m.own and "own" or "chat",
            user = (mentions and ("#" .. m.channel .. " ") or "") .. m.name,
            time = self:clockText(m.time),
            light = (mentions and m.light_mention) or (not mentions and m.light),
            badges = m.badges,
            display = (m.action and not m.deleted) and ("* " .. body) or body,
            reply = m.reply_to and { user_login = m.reply_to, snippet = self:markEmotes(m.reply_body, m) },
            highlight = m.mention,
            deleted = m.deleted or false,
        }
    end
    rec.version = version
    rec.message = m
    cache[m] = rec
    return rec
end

-- Rows for one message, preceded by a date line when the day changes.
function ChatView:rowsFor(messages, i)
    local m, before = messages[i], messages[i - 1]
    local rows = {}
    local day = os.date("%Y-%m-%d", m.time)
    if before and os.date("%Y-%m-%d", before.time) ~= day then
        for __, row in ipairs(self.renderer:layout({ kind = "sep", text = day })) do table.insert(rows, row) end
    end
    for __, row in ipairs(self.renderer:layout(self:record(m))) do table.insert(rows, row) end
    return rows
end

-- The live page fills from the top. A message that no longer fits starts a new one.
function ChatView:livePage(buf)
    local messages = buf.messages
    local first = 1
    local previous = self.page_start[buf]
    for i, m in ipairs(messages) do
        if m == previous then first = i break end
    end
    local shrunk = (self.page_height[buf] or 0) > self.lines_per_page
    self.page_height[buf] = self.lines_per_page
    if shrunk then
        local used, keep = 0, #messages + 1
        while keep > first do
            local n = #self:rowsFor(messages, keep - 1)
            if used > 0 and used + n > self.lines_per_page then break end
            used, keep = used + n, keep - 1
        end
        first = math.max(1, math.min(keep, #messages))
    end
    local page, turned = {}, false
    for i = first, #messages do
        local rows = self:rowsFor(messages, i)
        if #page > 0 and #page + #rows > self.lines_per_page then
            page, turned, first = {}, true, i
        end
        for __, row in ipairs(rows) do table.insert(page, row) end
    end
    self.page_start[buf] = messages[first]
    return page, turned
end

function ChatView:historyRows(buf)
    local rows = {}
    for i = 1, #buf.messages do
        for __, row in ipairs(self:rowsFor(buf.messages, i)) do table.insert(rows, row) end
    end
    return rows
end

function ChatView:tabs()
    local client, face = self.client, self.renderer.face
    local height = self.renderer.glyph_h + 2 * Screen:scaleBySize(7)
    local gap = Screen:scaleBySize(6)
    local names = { client.MENTIONS }
    for __, n in ipairs(client.order) do table.insert(names, n) end
    table.insert(names, "+") -- not a valid channel name, so it cannot clash
    local tabs, x, row = {}, self.pad, 0
    for __, name in ipairs(names) do
        local buf = client.buffers[name]
        local label = name == client.MENTIONS and _("Mentions") or name
        if buf and buf.unread > 0 and name ~= client.active then
            label = label .. " " .. (buf.unread > 99 and "99+" or buf.unread)
        end
        local width = UI.textWidth(label, face, true) + 2 * Screen:scaleBySize(name == "+" and 20 or 12)
        width = math.min(width, self.dimen.w - 2 * self.pad)
        if x + width > self.dimen.w - self.pad and x > self.pad then
            x, row = self.pad, row + 1
        end
        table.insert(tabs, {
            name = name, label = label,
            rect = { x = x, y = self.arrow_h + gap + row * (height + gap), w = width, h = height },
        })
        x = x + width + gap
    end
    return tabs, (row + 1) * (height + gap) + gap
end

function ChatView:build()
    local client, settings = self.client, self.plugin.settings
    if not client.buffers[client.active] then
        client:setActive(client.order[1] or client.MENTIONS)
    end
    local buf = client.buffers[client.active]
    buf.unread = 0

    self.renderer:setStyle{
        show_time = settings:nilOrTrue("timestamps"),
        show_badges = settings:nilOrTrue("badges"),
        use_colors = settings:nilOrTrue("shaded_names"),
    }
    self.renderer:configure{
        width = self.dimen.w - 2 * self.pad,
        font_size = settings:readSetting("font_size") or 20,
        density = settings:isTrue("compact") and "compact" or "comfortable",
    }
    self.top_h = math.max(Screen:scaleBySize(46), self.renderer.glyph_h + 2 * Screen:scaleBySize(10))
    self.bottom_h = math.max(Screen:scaleBySize(54), self.renderer.glyph_h + 2 * Screen:scaleBySize(16))
    -- the tab drawer only takes up room while it is open
    -- from the top: arrow bar, tab drawer (if open), channel bar, messages
    self.arrow_h = math.max(Screen:scaleBySize(32), self.renderer.glyph_h + Screen:scaleBySize(8))
    local tabs, tabs_h = {}, 0
    if settings:isTrue("tabs_open") then tabs, tabs_h = self:tabs() end
    self.tab_list = tabs
    self.info_y = self.arrow_h + tabs_h
    self.canvas_y = self.info_y + self.top_h + Screen:scaleBySize(4)
    self.canvas_h = self.dimen.h - self.canvas_y - self.bottom_h
    self.lines_per_page = math.max(1, math.floor(self.canvas_h / self.renderer.line_h))

    local turned = false
    if self.history then
        local all = self:historyRows(buf)
        self.history_bottom = math.min(self.history_bottom or #all, #all)
        self.history_total = #all
        self.rows = {}
        for i = math.max(1, self.history_bottom - self.lines_per_page + 1), self.history_bottom do
            table.insert(self.rows, all[i])
        end
    else
        self.rows, turned = self:livePage(buf)
    end
    client.dirty = false
    self.last_render = os.time()
    return turned
end

-- force: redraw even while the reader is looking at history
function ChatView:render(force)
    if self.closed or (self.history and not force) then return end
    local mode = "ui"
    if self:build() then
        -- A flashing refresh now and then clears e-ink ghosting.
        local every = self.plugin.settings:readSetting("full_refresh_pages") or 5
        self.pages_turned = self.pages_turned + 1
        if every > 0 and self.pages_turned >= every then
            self.pages_turned = 0
            mode = "full"
        end
    end
    UIManager:setDirty(self, mode)
end

-- Painting ----------------------------------------------------------------

function ChatView:paint(bb, x, y)
    local r, client, C = self.renderer, self.client, UI.COLOR
    local width, height, face, pad = self.dimen.w, self.dimen.h, r.face, self.pad
    bb:paintRect(x, y, width, height, C.bg)

    -- top bar: only the drawer arrow. The whole bar can be tapped.
    local open = self.plugin.settings:isTrue("tabs_open")
    -- KOReader's own chevron (the one that closes its top menu), flipped when shut
    local size = self.arrow_h - Screen:scaleBySize(2)
    local arrow_x = math.floor((width - size) / 2)
    local chevron = IconWidget:new{
        icon = "chevron.up",
        width = size,
        height = size,
        rotation_angle = open and 0 or 180,
        alpha = true,
    }
    chevron:paintTo(bb, x + arrow_x, y + math.floor((self.arrow_h - size) / 2))
    chevron:free()
    -- with the drawer shut, still say when someone has mentioned you
    local mentions = client.buffers[client.MENTIONS].unread
    if not open and mentions > 0 and client.active ~= client.MENTIONS then
        local text_y = y + math.floor((self.arrow_h - r.glyph_h) / 2)
        UI.paintText(bb, x + arrow_x + size + Size.padding.large, text_y, "@" .. mentions, face, C.text, true)
    end
    bb:paintRect(x, y + self.arrow_h - 1, width, 1, C.rule)
    self.drawer_rect = { x = 0, y = 0, w = width, h = self.arrow_h }

    -- channel bar: connection dot, channel, live status, clock, menu, close
    local bar_top = y + self.info_y
    local ty = bar_top + math.floor((self.top_h - r.glyph_h) / 2)
    local dot = client.state == "ready" and C.text or C.faint
    local dot_w = UI.paintText(bb, x + pad, ty, UI.GLYPH.dot, face, dot)
    local title = client.active == client.MENTIONS and _("Mentions") or (client.active and "#" .. client.active or _("Kindlerino"))

    local chip = Screen:scaleBySize(34)
    local cy = bar_top + math.floor((self.top_h - chip) / 2)
    local right = width - pad - chip
    self.close_rect = UI.paintChip(bb, x + right, cy, chip, chip, UI.GLYPH.close, face)
    right = right - chip - Size.padding.default
    self.menu_rect = UI.paintChip(bb, x + right, cy, chip, chip, UI.GLYPH.menu, face)
    local clock = self:clockText(os.time())
    right = right - Size.padding.large - UI.textWidth(clock, face)
    UI.paintText(bb, x + right, ty, clock, face, C.dim)

    local status
    local stream = self.plugin:streamFor(client)
    if client.state ~= "ready" then
        status = client.status
    elseif stream then
        status = stream.live and ("LIVE " .. UI.GLYPH.bullet .. " " .. stream.viewers) or _("offline")
    elseif client:anonymous() then
        status = _("read-only")
    end
    local title_x = x + pad + dot_w + Size.padding.default
    local title_w = UI.paintText(bb, title_x, ty, r:elide(title, math.max(10, right - title_x - pad)), face, C.text, true)
    -- tapping the channel name or live status shows the channel's details
    self.title_rect = { x = 0, y = self.info_y, w = right - Size.padding.large, h = self.top_h }
    if status then
        local room = right - (title_x + title_w - x) - 2 * Size.padding.large
        if room > Screen:scaleBySize(40) then
            status = r:elide(status, room)
            local w = UI.textWidth(status, face)
            UI.paintText(bb, x + right - Size.padding.large - w, ty, status, face,
                (stream and stream.live) and C.text or C.dim, stream and stream.live)
        end
    end
    bb:paintRect(x, bar_top + self.top_h - 1, width, 1, C.rule)

    -- channel tabs: the open one is filled, not-yet-opened ones are faint
    for __, tab in ipairs(self.tab_list) do
        local rect = tab.rect
        if tab.name == "+" then
            UI.paintPill(bb, x + rect.x, y + rect.y, rect.w, rect.h, tab.label, face)
        elseif tab.name == client.active then
            UI.paintChip(bb, x + rect.x, y + rect.y, rect.w, rect.h, tab.label, face)
        else
            local joined = tab.name == client.MENTIONS or client.opened[tab.name]
            UI.paintPill(bb, x + rect.x, y + rect.y, rect.w, rect.h, tab.label, face,
                { fg = joined and C.text or C.faint, bold = joined and true or false })
        end
    end
    if open then bb:paintRect(x, y + self.info_y - 1, width, 1, C.rule) end

    -- messages
    local top = y + self.canvas_y
    if #self.rows == 0 then
        local text = #client.order == 0 and _("Open the menu to join a channel.") or _("Waiting for messages…")
        UI.paintText(bb, x + math.floor((width - UI.textWidth(text, face)) / 2),
            top + math.floor(self.canvas_h / 2), text, face, C.faint)
    end
    for i = 1, math.min(#self.rows, self.lines_per_page) do
        local row = self.rows[i]
        local row_y = top + (i - 1) * r.line_h
        if row.hl then bb:paintRect(x, row_y, width, r.line_h, C.bg_alt) end
        local text_y = row_y + math.floor((r.line_h - r.glyph_h) / 2)
        for __, seg in ipairs(row.segs) do
            UI.paintText(bb, x + pad + seg.x, text_y, seg.text, face, seg.color, seg.bold)
        end
    end

    -- bottom bar
    local bar_y = height - self.bottom_h
    bb:paintRect(x, y + bar_y, width, 1, C.rule)
    local pill_h = Screen:scaleBySize(38)
    local pill_y = bar_y + math.floor((self.bottom_h - pill_h) / 2)
    local right_edge = width - pad
    self.live_rect = nil
    if self.history then
        local label = UI.GLYPH.down .. " " .. _("Live")
        local w = UI.textWidth(label, face, true) + 2 * Screen:scaleBySize(14)
        right_edge = right_edge - w
        UI.paintChip(bb, x + right_edge, y + pill_y, w, pill_h, label, face)
        self.live_rect = { x = right_edge, y = pill_y, w = w, h = pill_h }
        right_edge = right_edge - Size.padding.default
    end
    local emotes_w = UI.textWidth(_("Emotes"), face, true) + 2 * Screen:scaleBySize(16)
    right_edge = right_edge - emotes_w
    UI.paintPill(bb, x + right_edge, y + pill_y, emotes_w, pill_h, _("Emotes"), face)
    self.emotes_rect = { x = right_edge, y = pill_y, w = emotes_w, h = pill_h }
    local write_w = right_edge - Size.padding.default - pad
    UI.paintPill(bb, x + pad, y + pill_y, write_w, pill_h, _("Write a message…"), face, { fg = C.dim, bold = false })
    self.write_rect = { x = pad, y = pill_y, w = write_w, h = pill_h }
end

-- Input -------------------------------------------------------------------

function ChatView:openTab(name)
    self.client:setActive(name)
    if name ~= self.client.MENTIONS then self.plugin:save("last_channel", name) end
    self.history, self.history_bottom = false, nil
    self:render(true)
end

function ChatView:toggleDrawer()
    self.plugin:save("tabs_open", not self.plugin.settings:isTrue("tabs_open"))
    self:render(true)
end

function ChatView:older()
    if not self.history then
        -- start one page back from the newest message
        self.history = true
        self.history_bottom = nil
        self:build()
        self.history_bottom = self.history_total
    end
    self.history_bottom = math.max(math.min(self.lines_per_page, self.history_total),
        self.history_bottom - self.lines_per_page)
    self:render(true)
end

function ChatView:newer()
    if not self.history then return end
    self.history_bottom = self.history_bottom + self.lines_per_page
    if self.history_bottom >= self.history_total then return self:goLive() end
    self:render(true)
end

function ChatView:goLive()
    self.history, self.history_bottom = false, nil
    self:render(true)
end

-- Some input patches send gestures without a full position, so check it.
local function position(ges)
    local pos = ges and ges.pos
    if pos and type(pos.x) == "number" and type(pos.y) == "number" then return pos end
end

-- Returns the chat message at `pos`, and whether the sender's name was hit.
function ChatView:messageAt(pos)
    if pos.y < self.canvas_y or pos.y >= self.dimen.h - self.bottom_h then return end
    local row = self.rows[math.floor((pos.y - self.canvas_y) / self.renderer.line_h) + 1]
    local message = row and row.rec.message
    if not message or message.kind ~= "chat" then return end
    local x, slack = pos.x - self.pad, Screen:scaleBySize(8)
    for __, seg in ipairs(row.segs) do
        if seg.name and x >= seg.x - slack
                and x <= seg.x + self.renderer:widthOf(seg.text, seg.bold) + slack then
            return message, true
        end
    end
    return message, false
end

function ChatView:onTap(_arg, ges)
    local pos = position(ges)
    if not pos then return true end
    if UI.inRect(pos, self.close_rect) then return self:onClose() end
    if UI.inRect(pos, self.menu_rect) then self.plugin:showChannelMenu() return true end
    if UI.inRect(pos, self.drawer_rect) then self:toggleDrawer() return true end
    if UI.inRect(pos, self.title_rect) then self.plugin:showChannelInfo() return true end
    for __, tab in ipairs(self.tab_list) do
        if UI.inRect(pos, tab.rect) then
            if tab.name == "+" then self.plugin:promptChannel() else self:openTab(tab.name) end
            return true
        end
    end
    if UI.inRect(pos, self.live_rect) then self:goLive() return true end
    if UI.inRect(pos, self.emotes_rect) then self.plugin:openEmotes() return true end
    if UI.inRect(pos, self.write_rect) then self.plugin:compose() return true end
    local message, on_name = self:messageAt(pos)
    if on_name then self.plugin:showMessageActions(message) end
    return true
end

function ChatView:onHold(_arg, ges)
    local pos = position(ges)
    local message = pos and self:messageAt(pos)
    if message then self.plugin:showMessageActions(message) end
    return true
end

function ChatView:onSwipe(_arg, ges)
    local direction = ges and ges.direction
    if direction == "south" or direction == "east" then self:older()
    elseif direction == "north" or direction == "west" then self:newer()
    end
    return true
end

function ChatView:onOlder() self:older() return true end
function ChatView:onNewer() self:newer() return true end
function ChatView:onOpenMenu() self.plugin:showChannelMenu() return true end

-- Lifecycle ---------------------------------------------------------------

function ChatView:poll()
    if self.closed then return end
    local ok, err = pcall(self.client.step, self.client)
    if not ok then
        require("logger").warn("Kindlerino:", err)
        self.client:fail("internal error")
    end
    self.plugin:updateStream(self.client)
    -- not while the message box is open, so typing never stalls
    if UIManager:getTopmostVisibleWidget() == self then self.plugin:preloadEmotes(self.client) end
    local interval = self.plugin.settings:readSetting("refresh_seconds") or 3
    if self.client.dirty and os.time() - self.last_render >= interval
            and UIManager:getTopmostVisibleWidget() == self then
        self:render()
    end
    UIManager:scheduleIn(1, self.tick)
end

function ChatView:onShow()
    UIManager:preventStandby()
    UIManager:setDirty(self, "full")
    UIManager:scheduleIn(0.1, self.tick)
    return true
end

function ChatView:onSuspend()
    UIManager:unschedule(self.tick)
    self.client:disconnect()
end

function ChatView:onResume()
    UIManager:unschedule(self.tick)
    self.client.wanted = true
    self.client.retry_at = os.time() + 5 -- give Wi-Fi a moment
    UIManager:scheduleIn(5, self.tick)
end

function ChatView:onNetworkConnected()
    if self.client.state == "off" and self.client.wanted then self.client.retry_at = os.time() end
end

function ChatView:onSetRotationMode()
    self:onClose()
end

function ChatView:onClose()
    UIManager:close(self)
    return true
end

function ChatView:onCloseWidget()
    if self.closed then return end
    self.closed = true
    UIManager:unschedule(self.tick)
    UIManager:allowStandby()
    self.client:disconnect()
    self.plugin:onViewClosed()
    UIManager:setDirty(nil, "full")
end

return ChatView
