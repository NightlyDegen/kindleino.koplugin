-- Parsing and formatting helpers for Twitch's IRC dialect. No KOReader dependencies.
local irc = {}

local TAG_ESCAPES = { s = " ", [":"] = ";", ["\\"] = "\\", r = "\r", n = "\n" }

local function unescapeTag(v)
    return (v:gsub("\\(.?)", function(c) return TAG_ESCAPES[c] or c end))
end

-- "@k=v;k2=v2 :nick!user@host COMMAND p1 p2 :trailing"
function irc.parse(line)
    local msg = { tags = {}, params = {} }
    local pos = 1
    if line:sub(1, 1) == "@" then
        local sp = line:find(" ", 1, true)
        if not sp then return nil end
        for pair in line:sub(2, sp - 1):gmatch("[^;]+") do
            local k, v = pair:match("^([^=]+)=?(.*)$")
            if k then msg.tags[k] = unescapeTag(v) end
        end
        pos = sp + 1
    end
    if line:sub(pos, pos) == ":" then
        local sp = line:find(" ", pos, true)
        if not sp then return nil end
        msg.prefix = line:sub(pos + 1, sp - 1)
        msg.nick = msg.prefix:match("^([^!@]+)")
        pos = sp + 1
    end
    local rest = line:sub(pos)
    local trailing
    local s = rest:find(" :", 1, true)
    if s then
        trailing = rest:sub(s + 2)
        rest = rest:sub(1, s - 1)
    end
    for word in rest:gmatch("%S+") do
        if not msg.command then
            msg.command = word
        else
            table.insert(msg.params, word)
        end
    end
    if trailing then table.insert(msg.params, trailing) end
    if not msg.command then return nil end
    return msg
end

-- Strip characters that would break the display or our bold markers.
function irc.clean(text)
    text = text or ""
    text = text:gsub("\243\160\128\128", "")   -- U+E0000, used to bypass duplicate filters
    text = text:gsub("\239\191[\177-\179]", "") -- KOReader's bold/format markers
    text = text:gsub("%c", " ")
    return (text:gsub("%s+$", ""))
end

function irc.channelName(input)
    local name = tostring(input or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    name = name:gsub("^https?://", ""):gsub("^www%.", ""):gsub("^twitch%.tv/", "")
    name = name:gsub("^#", ""):gsub("[/?].*$", "")
    if #name >= 1 and #name <= 25 and name:match("^[a-z0-9_]+$") then
        return name
    end
end

-- Cut to at most `max` UTF-8 characters without splitting one.
function irc.truncate(text, max)
    local count = 0
    for i = 1, #text do
        local b = text:byte(i)
        if b < 128 or b >= 192 then
            count = count + 1
            if count > max then return text:sub(1, i - 1), true end
        end
    end
    return text, false
end

return irc
