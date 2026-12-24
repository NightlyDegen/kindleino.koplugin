-- Grays, glyphs and pill/chip painters, carried over from Twitch Chat Neo (neo_ui.lua).
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local TextWidget = require("ui/widget/textwidget")

local Screen = Device.screen

local UI = {}

----------------------------------------------------------------
-- Glyphs (e-ink safe: all present in NotoSansCJK)
----------------------------------------------------------------

UI.GLYPH = {
    menu = "≡",     -- U+2261 trigram for heaven (menu)
    close = "×",    -- U+00D7 multiplication sign (close)
    -- NOTE: glyphs must exist in NotoSansSC (KOReader's default cfont)
    -- and are written as literal UTF-8 bytes — escape syntax like
    -- "\u{2261}" is Lua 5.3-only and a hard syntax error on KOReader's
    -- LuaJIT, which disables the whole plugin at load time.
    reply = "↪",    -- U+21AA hooked arrow (reply quote)
    star = "★",     -- U+2605 black star (highlight / usernotice)
    down = "↓",     -- U+2193 downwards arrow (jump to live)
    up = "↑",       -- U+2191 upwards arrow
    bullet = "•",   -- U+2022 bullet (system messages)
    dot = "●",      -- U+25CF black circle (connection state)
    arrow = "»",    -- U+00BB own-message marker
}

----------------------------------------------------------------
-- Monochrome palette
----------------------------------------------------------------
-- The app is drawn in grays by design: on a black & white e-ink screen
-- every "color" ends up as a gray anyway, so per-user identity comes
-- from a small set of dark shades. Every shade stays in the legible
-- band — lighter grays wash out on Carta, near-blacks crush together —
-- and usernames are bold on top of the shade, so even two chatters on
-- the same shade remain easy to tell apart.

local gray_cache = {}

-- KOReader builds have renamed the Blitbuffer color constructors over
-- the years (ColorRGB24 → colorFrom8, ColorRGB32 → colorFrom8 …), and
-- this plugin once shipped calling one that did not exist on the
-- target build ("ColorRGB8" — a nil field, evaluated at load time,
-- which killed the whole plugin). Lesson learned: never call a
-- constructor by hard-coded name. Probe, once, for whichever of the
-- known names THIS build actually provides, validate with pcall, and
-- cache the winner. If none exists we quantize to the two constants
-- every build guarantees (COLOR_BLACK / COLOR_WHITE, plus the gray
-- constants when present). Nothing here can throw — not at load time,
-- not ever.
--
-- LUAJIT COLOR LANDMINE (the 4.0.5 crash): Blitbuffer colors are FFI
-- cdata whose metatype defines __eq. On LuaJIT — unlike standard Lua,
-- where __eq only fires between two tables or two userdata — an ==
-- or ~= comparison fires __eq whenever a cdata with that metamethod is
-- involved, EVEN AGAINST NIL. The device build's Color.__eq
-- (ffi/blitbuffer.lua:601) indexes its second operand unconditionally,
-- so the textbook nil-guard `color ~= nil` on a Color value calls
-- __eq(color, nil) and dies with
--   "attempt to index local 'color' (a nil value)".
-- That is exactly what killed 4.0.4 on device: the first chat message
-- re-using a shade already in gray_cache hit `cached ~= nil` inside
-- gray() (tail-called from authorColor — hence the traceback blaming
-- authorColor), and the same landmine sat in probeCtor's `result ~=
-- nil` and gray()'s `color == nil`.
-- RULE for this file: never write `x == nil` / `x ~= nil` where x can
-- be a Color. Use truthiness — `if x then`, `if not x then`, `x or
-- default` — cdata is always truthy in LuaJIT and truthiness never
-- consults __eq. (Color == Color is safe on device: __eq then gets
-- two real Colors. But keep even those rare and deliberate.)
local gray_ctor, gray_ctor_resolved

local function probeCtor(fn)
    -- Constructors differ in whether they take an alpha; try 3 args,
    -- then 4. A constructor that exists but rejects both is useless.
    -- Truthiness checks only (`result`, never `result ~= nil`): on
    -- success result is a Color cdata, and comparing it against nil
    -- would fire the very __eq that crashes (see the landmine note).
    local ok, result = pcall(fn, 0x80, 0x80, 0x80)
    if ok and result then
        return function(level)
            local ok_c, color = pcall(fn, level, level, level)
            if ok_c and color then return color end
        end
    end
    ok, result = pcall(fn, 0x80, 0x80, 0x80, 0xFF)
    if ok and result then
        return function(level)
            local ok_c, color = pcall(fn, level, level, level, 0xFF)
            if ok_c and color then return color end
        end
    end
    return nil
end

local function resolveGrayCtor()
    if gray_ctor_resolved then return gray_ctor end
    gray_ctor_resolved = true
    -- colorFrom8 is the modern API; ColorRGB32 is proven present on
    -- this KOReader build (Zen UI's cover generator uses it); the
    -- others kept for completeness. ColorRGB8 stays last: it is nil
    -- on at least one target build, which is how this defense began.
    for _, name in ipairs({ "colorFrom8", "ColorRGB32", "ColorRGB24", "ColorRGB8" }) do
        local fn = Blitbuffer[name]
        if type(fn) == "function" then
            gray_ctor = probeCtor(fn)
            if gray_ctor then return gray_ctor end
        end
    end
    return nil
end

--- A Blitbuffer gray (r == g == b) at `level` (0-255). Cached. Falls
--- back to the nearest guaranteed constant on builds that offer no
--- custom-gray constructor at all — degraded shading, but never broken.
function UI.gray(level)
    -- `if cached then`, deliberately NOT `cached ~= nil`: on a hit
    -- cached is a Color cdata, and cdata-vs-nil fires __eq on LuaJIT
    -- (the 4.0.5 crash). Cdata is always truthy, so truthiness is
    -- both safe and exactly equivalent here.
    local cached = gray_cache[level]
    if cached then return cached end

    local color
    local ctor = resolveGrayCtor()
    if ctor then color = ctor(level) end
    -- `if not color then`, NOT `color == nil` — same landmine: a
    -- successfully constructed Color is cdata, and comparing it to
    -- nil would fire __eq(color, nil) and crash ctor-capable builds.
    if not color then
        if level < 0x40 then
            color = Blitbuffer.COLOR_BLACK
        elseif level < 0xB0 then
            color = Blitbuffer.COLOR_DARK_GRAY
                or Blitbuffer.COLOR_GREY
                or Blitbuffer.COLOR_BLACK
        else
            color = Blitbuffer.COLOR_WHITE
        end
    end
    gray_cache[level] = color
    return color
end

-- Palette. Every entry is either a guaranteed constant or goes through
-- UI.gray() — nothing evaluated here can fail at load time.
UI.COLOR = {
    text = Blitbuffer.COLOR_BLACK,
    dim = UI.gray(0x55),       -- timestamps, badges, system text
    faint = UI.gray(0x88),     -- secondary hints, reply quotes, separators' labels
    bg = Blitbuffer.COLOR_WHITE,
    bg_alt = UI.gray(0xE4),    -- highlight row background
    rule = UI.gray(0x99),      -- separator lines
    inverse_bg = Blitbuffer.COLOR_BLACK,
    inverse_fg = Blitbuffer.COLOR_WHITE,
}

----------------------------------------------------------------
-- Measurement / painting primitives (Zen-style)
----------------------------------------------------------------

function UI.face(size)
    return Font:getFace("cfont", size)
end

--- Width of `text` at `face`, via a throwaway TextWidget measurement.
--- Never paints, so it is cheap; used by the renderer's line breaker.
function UI.textWidth(text, face, bold)
    local tw = TextWidget:new{
        text = text,
        face = face,
        bold = bold,
        padding = 0,
    }
    local w = tw:getSize().w
    tw:free()
    return w
end

--- Paints `text` (one segment) and returns the width consumed.
function UI.paintText(bb, x, y, text, face, color, bold)
    local tw = TextWidget:new{
        text = text,
        face = face,
        bold = bold,
        fgcolor = color,
        padding = 0,
    }
    local size = tw:getSize()
    tw:paintTo(bb, x, y)
    tw:free()
    return size.w, size.h
end

local function paintRoundedRect(bb, rx, ry, rw, rh, color, radius, bg_color)
    -- Fill, then carve the corners back to the background color.
    -- (Technique identical to Zen UI's zen_button.lua.)
    bb:paintRect(rx, ry, rw, rh, color)
    local r = radius
    for dy = 0, r - 1 do
        local t = r - dy
        local cut = math.ceil(r - math.sqrt(math.max(0, r * r - t * t)))
        if cut > 0 then
            bb:paintRect(rx,            ry + dy,          cut, 1, bg_color)
            bb:paintRect(rx + rw - cut, ry + dy,          cut, 1, bg_color)
            bb:paintRect(rx,            ry + rh - 1 - dy, cut, 1, bg_color)
            bb:paintRect(rx + rw - cut, ry + rh - 1 - dy, cut, 1, bg_color)
        end
    end
end

local function paintRoundedOutline(bb, rx, ry, rw, rh, color, radius, bg_color, border_w)
    local R = radius
    local bw = border_w
    local r2 = math.max(0, R - bw)
    if rw > R * 2 then
        bb:paintRect(rx + R,       ry,           rw - R * 2, bw, color)
        bb:paintRect(rx + R,       ry + rh - bw, rw - R * 2, bw, color)
    end
    if rh > R * 2 then
        bb:paintRect(rx,           ry + R,       bw, rh - R * 2, color)
        bb:paintRect(rx + rw - bw, ry + R,       bw, rh - R * 2, color)
    end
    for dy = 0, R - 1 do
        local T = R - dy
        local outer_cut = math.ceil(R - math.sqrt(math.max(0, R * R - T * T)))
        if outer_cut > 0 then
            bb:paintRect(rx,                  ry + dy,          outer_cut, 1, bg_color)
            bb:paintRect(rx + rw - outer_cut, ry + dy,          outer_cut, 1, bg_color)
            bb:paintRect(rx,                  ry + rh - 1 - dy, outer_cut, 1, bg_color)
            bb:paintRect(rx + rw - outer_cut, ry + rh - 1 - dy, outer_cut, 1, bg_color)
        end
        local inner_cut
        local dy2 = dy - bw
        if dy2 < 0 or r2 == 0 then
            inner_cut = R
        else
            local T2 = r2 - dy2
            inner_cut = bw + math.ceil(r2 - math.sqrt(math.max(0, r2 * r2 - T2 * T2)))
            inner_cut = math.min(inner_cut, R)
        end
        local bpx = inner_cut - outer_cut
        if bpx > 0 then
            bb:paintRect(rx + outer_cut,      ry + dy,          bpx, 1, color)
            bb:paintRect(rx + rw - inner_cut, ry + dy,          bpx, 1, color)
            bb:paintRect(rx + outer_cut,      ry + rh - 1 - dy, bpx, 1, color)
            bb:paintRect(rx + rw - inner_cut, ry + rh - 1 - dy, bpx, 1, color)
        end
    end
end

--- Outlined rounded pill with centered label, Zen style. Returns hit rect.
function UI.paintPill(bb, x, y, w, h, label, face, opts)
    opts = opts or {}
    local fg = opts.fg or UI.COLOR.text
    local border = opts.border or Screen:scaleBySize(2)
    paintRoundedOutline(bb, x, y, w, h, fg, opts.radius or math.floor(h / 2),
        opts.bg or UI.COLOR.bg, border)
    local tw = TextWidget:new{
        text = label,
        face = face,
        bold = opts.bold ~= false,
        fgcolor = fg,
        padding = 0,
    }
    local tsz = tw:getSize()
    tw:paintTo(bb, x + math.floor((w - tsz.w) / 2), y + math.floor((h - tsz.h) / 2))
    tw:free()
    return { x = x, y = y, w = w, h = h }
end

--- Filled rounded chip with centered label (inverse: white on black).
function UI.paintChip(bb, x, y, w, h, label, face, opts)
    opts = opts or {}
    local fg = opts.fg or UI.COLOR.inverse_fg
    local bg = opts.bg or UI.COLOR.inverse_bg
    paintRoundedRect(bb, x, y, w, h, bg, opts.radius or math.floor(h / 2),
        opts.surround or UI.COLOR.bg)
    local tw = TextWidget:new{
        text = label,
        face = face,
        bold = opts.bold ~= false,
        fgcolor = fg,
        padding = 0,
    }
    local tsz = tw:getSize()
    tw:paintTo(bb, x + math.floor((w - tsz.w) / 2), y + math.floor((h - tsz.h) / 2))
    tw:free()
    -- NOTE: `y = y`, never the Lua 5.3 shorthand `{ y }` — on LuaJIT
    -- (5.1 semantics, what KOReader runs) a bare `y` item is legal
    -- syntax but lands in the array part as [1], leaving rect.y nil.
    -- That is precisely what shipped in 4.0.3: the menu/close/jump
    -- hit-rects had no y, and the first tap inside their x-range died
    -- with "attempt to compare nil with number" (inRect).
    return { x = x, y = y, w = w, h = h }
end

--- Point-in-rect hit test. TOTAL: never throws, no matter what the
--- input pipeline hands us. On the target device (KOReader fork with
--- input patches such as responsive_keyboard) a Tap gesture once
--- arrived whose `pos` had a numeric x but NO y — the y comparison in
--- here then killed the whole framework with "attempt to compare nil
--- with number". Every field is therefore type-checked first; any
--- malformed pos or rect simply misses instead of crashing.
function UI.inRect(pos, rect)
    if type(pos) ~= "table" or type(rect) ~= "table" then return false end
    local px, py = pos.x, pos.y
    if type(px) ~= "number" or type(py) ~= "number" then return false end
    local rx, ry, rw, rh = rect.x, rect.y, rect.w, rect.h
    if type(rx) ~= "number" or type(ry) ~= "number"
        or type(rw) ~= "number" or type(rh) ~= "number" then
        return false
    end
    return px >= rx and px < rx + rw
        and py >= ry and py < ry + rh
end

return UI
