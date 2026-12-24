-- Message layout (wrapping, alternating name colors), carried over from
-- Twitch Chat Neo (neo_render.lua). Turns messages into rows of text segments;
-- wrapped lines start at the left edge.
local UI = require("kindlerino_theme")

local Render = {}

local WORD_CACHE_MAX = 4000

-- Iterates UTF-8 codepoints. Two portability traps avoided:
--  * no %z — removed in newer Lua versions;
--  * no literal \0 in the class — LuaJIT patterns are NUL-terminated C
--    strings, so "[\0\1-\127…]" truncates to "[" and throws
--    "malformed pattern (missing ']')" the moment a hard-break or an
--    elide runs (a long URL in chat was enough to kill the app).
--    IRC text cannot contain NUL bytes, so starting the class at \1
--    is lossless.
local function utf8chars(s)
    return s:gmatch("[\1-\127\194-\244][\128-\191]*")
end

function Render:new()
    local o = {
        width = 0,
        font_size = 20,
        density = "comfortable",
        style = { show_time = true, show_badges = true, use_colors = true },
        style_v = 0,
        face = nil,
        glyph_h = 0,
        line_h = 0,
        word_w = {},   -- [text] = width in px
        space_w = 0,
        char_w = {},   -- [codepoint] = width, for hard-breaking long words
    }
    setmetatable(o, { __index = Render })
    return o
end

--- (Re)configures geometry. Call on open, on font-size/density change and
--- on rotation. Widths are all measured against the new geometry lazily
--- through the record cache keys.
function Render:configure(opts)
    self.width = opts.width or self.width
    self.font_size = opts.font_size or self.font_size
    self.density = opts.density or self.density

    self.face = UI.face(self.font_size)

    local probe = require("ui/widget/textwidget"):new{
        text = "Mg", face = self.face, padding = 0,
    }
    self.glyph_h = probe:getSize().h
    probe:free()

    local factor = (self.density == "compact") and 1.22 or 1.5
    self.line_h = math.ceil(self.glyph_h * factor)

    self.space_w = UI.textWidth(" ", self.face)
    self.word_w = { n = 0 }
    self.char_w = {}
    return true
end

--- Sets display style flags (timestamps, badges, name colors).
--- Bumping style_v invalidates every record cache.
function Render:setStyle(style)
    local changed = false
    for k, v in pairs(style) do
        if self.style[k] ~= v then
            self.style[k] = v
            changed = true
        end
    end
    if changed then self.style_v = self.style_v + 1 end
end

function Render:cacheKey(rec)
    return string.format("%d|%d|%s|%d|%d|%d",
        self.font_size, self.width, self.density, self.style_v,
        rec._v or 0, rec.kind == "sep" and 1 or 0)
end

----------------------------------------------------------------
-- Measurement
----------------------------------------------------------------

function Render:widthOf(text, bold)
    -- Cache key must include weight: bold glyphs are wider, and the
    -- header (name) is bold while the body is regular.
    local key = (bold and "B|" or "R|") .. text
    local w = self.word_w[key]
    if w == nil then
        w = UI.textWidth(text, self.face, bold)
        if (self.word_w.n or 0) > WORD_CACHE_MAX then
            self.word_w = { n = 0 }
        end
        self.word_w[key] = w
        self.word_w.n = (self.word_w.n or 0) + 1
    end
    return w
end

function Render:widthOfChar(ch)
    local w = self.char_w[ch]
    if w == nil then
        w = UI.textWidth(ch, self.face)
        self.char_w[ch] = w
    end
    return w
end

--- Truncates text to max_w, appending an ellipsis when it does not fit.
function Render:elide(text, max_w)
    if self:widthOf(text) <= max_w then return text end
    local ellipsis = "…"
    local acc = ""
    for ch in utf8chars(text) do
        if self:widthOf(acc .. ch .. ellipsis) > max_w then
            return acc .. ellipsis
        end
        acc = acc .. ch
    end
    return acc
end

----------------------------------------------------------------
-- Wrapping
----------------------------------------------------------------

--- Greedy word wrap. Returns visual lines; each line is a list of
--- { x, text } pieces with x measured from the body origin (the caller
--- adds the indent). `first_avail` is the room left on the header line;
--- when it is 0 or negative the whole body starts on continuation lines.
function Render:wrapBody(text, first_avail, cont_avail)
    cont_avail = math.max(cont_avail, 10)
    local lines = {}
    local cur, cur_x = {}, 0
    local avail = math.max(first_avail, 0)
    if avail <= 0 then avail = nil end -- body starts on a fresh line

    local function newline()
        -- keep an empty first line, so the next words are not placed beside the name
        if #cur > 0 or (#lines == 0 and first_avail > 0) then table.insert(lines, cur) end
        cur, cur_x = {}, 0
        avail = cont_avail
    end

    local function place(piece_text, piece_w)
        if avail == nil then newline() end
        local sp = (cur_x > 0) and self.space_w or 0
        if cur_x + sp + piece_w <= avail then
            table.insert(cur, { x = cur_x + sp, text = piece_text })
            cur_x = cur_x + sp + piece_w
            return
        end
        if piece_w <= cont_avail then
            newline()
            table.insert(cur, { x = 0, text = piece_text })
            cur_x = piece_w
            return
        end
        -- Single word longer than the line: hard-break by codepoint.
        local chunk, chunk_w = "", 0
        for ch in utf8chars(piece_text) do
            local cw = self:widthOfChar(ch)
            if chunk ~= "" and chunk_w + cw > avail then
                if cur_x > 0 then newline() end
                table.insert(cur, { x = 0, text = chunk })
                cur_x = chunk_w
                chunk, chunk_w = ch, cw
            else
                chunk = chunk .. ch
                chunk_w = chunk_w + cw
            end
        end
        if chunk ~= "" then
            if cur_x > 0 then newline() end
            table.insert(cur, { x = 0, text = chunk })
            cur_x = chunk_w
        end
    end

    if text and text ~= "" then
        for word in text:gmatch("%S+") do
            place(word, self:widthOf(word))
        end
    end
    if #cur > 0 then table.insert(lines, cur) end

    if #lines == 0 then
        lines[1] = {}
    end
    return lines
end

----------------------------------------------------------------
-- Per-record layout
----------------------------------------------------------------

--- Builds (or returns the cached) visual rows for one record.
--- A row is { rec, hl, segs = { { x, text, color, bold } } } where x is
--- absolute within the canvas text area.
function Render:layout(rec)
    local key = self:cacheKey(rec)
    if rec._rows_key == key and rec._rows then
        return rec._rows
    end

    local rows = {}
    local dim = UI.COLOR.dim
    local text = UI.COLOR.text
    local faint = UI.COLOR.faint

    if rec.kind == "sep" then
        local label = "──  " .. rec.text .. "  ──"
        local w = self:widthOf(label, false)
        local x = math.max(0, math.floor((self.width - w) / 2))
        rows[1] = {
            rec = rec, hl = false,
            segs = { { x = x, text = label, color = faint, bold = false } },
        }

    elseif rec.kind == "system" or rec.kind == "usernotice" then
        local prefix = (rec.kind == "usernotice") and (UI.GLYPH.star .. " ")
            or (UI.GLYPH.bullet .. " ")
        local body = rec.display or rec.text or ""
        local lines = self:wrapBody(prefix .. body, self.width, self.width)
        for _i, line in ipairs(lines) do
            local segs = {}
            for _j, piece in ipairs(line) do
                segs[#segs + 1] = {
                    x = piece.x, text = piece.text, color = dim, bold = false,
                }
            end
            rows[#rows + 1] = { rec = rec, hl = false, segs = segs }
        end

    else
        -- chat / own --------------------------------------------------
        local header = {}
        local hx = 0
        local function addHeader(s, color, bold)
            local w = self:widthOf(s, bold)
            header[#header + 1] = { x = hx, text = s, color = color, bold = bold }
            hx = hx + w
        end

        if self.style.show_time and rec.time and rec.time ~= "" then
            addHeader(rec.time .. "  ", dim, false)
        end
        if self.style.show_badges and rec.badges and rec.badges ~= "" then
            addHeader(rec.badges .. " ", dim, false)
        end
        if rec.first_msg then addHeader("[new] ", dim, false) end
        if rec.returning_chatter then addHeader("[back] ", dim, false) end
        if rec.bits and rec.bits > 0 then
            addHeader("[" .. rec.bits .. " bits] ", dim, false)
        end

        local name_color = text
        if self.style.use_colors then
            name_color = rec.light and UI.gray(0x88) or text
        end
        if rec.kind == "own" then
            addHeader(UI.GLYPH.arrow .. " ", name_color, true)
        end
        if rec.highlight then
            addHeader(UI.GLYPH.star .. " ", dim, false)
        end
        -- Trailing space inside the name segment keeps a visual gap
        -- between "Name:" and the message body.
        addHeader(rec.user .. ": ", name_color, true)
        header[#header].name = true

        local header_w = hx

        -- Reply quote row (dim, one line, elided).
        if rec.reply and rec.reply.user_login then
            local quote = UI.GLYPH.reply .. " @" .. rec.reply.user_login
                .. ": " .. (rec.reply.snippet or "")
            quote = self:elide(quote, self.width)
            rows[#rows + 1] = {
                rec = rec, hl = false, quote = true,
                segs = {
                    { x = 0, text = quote, color = faint, bold = false },
                },
            }
        end

        local body = rec.display or ""
        local body_color = rec.deleted and dim or text
        local room = self.width - header_w
        local inline_header = room >= self:widthOf("nnnn") -- a word fits
        local lines
        if inline_header then
            lines = self:wrapBody(body, room, self.width)
        else
            lines = self:wrapBody(body, self.width, self.width)
            -- The header occupies its own first row.
            rows[#rows + 1] = {
                rec = rec, hl = rec.highlight, segs = header,
            }
        end

        for i, line in ipairs(lines) do
            local segs = {}
            if i == 1 and inline_header then
                for _j, h in ipairs(header) do
                    segs[#segs + 1] = { x = h.x, text = h.text,
                        color = h.color, bold = h.bold, name = h.name }
                end
            end
            -- First body line sits beside the header (offset by the full
            -- header width); continuation lines use the hanging indent.
            local origin = (i == 1 and inline_header) and header_w or 0
            for _j, piece in ipairs(line) do
                segs[#segs + 1] = {
                    x = origin + piece.x, text = piece.text,
                    color = body_color, bold = false,
                }
            end
            if #segs > 0 then
                rows[#rows + 1] = { rec = rec, hl = rec.highlight, segs = segs }
            end
        end
    end

    rec._rows = rows
    rec._rows_key = key
    return rows
end

return Render
