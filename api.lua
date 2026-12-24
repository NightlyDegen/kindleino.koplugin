-- HTTPS calls: token check, stream status and emote name lists.
-- The request approach follows neo_net.lua / neo_emotes.lua from Twitch Chat Neo.
local http = require("socket.http")
local ltn12 = require("ltn12")
local socket = require("socket")
local socketutil = require("socketutil")
local ssl = require("ssl")
local json = require("rapidjson")

local Api = {}
local emote_cache = {} -- [channel] = { names, seen, jobs, next, done }

local function hostMatches(pattern, host)
    pattern = pattern:lower()
    return pattern == host or (pattern:sub(1, 2) == "*." and host:match("^[^.]+(%..+)$") == pattern:sub(2))
end

-- A LuaSocket "create" function whose connection checks the chain and host name.
local function verified(ca_file)
    return function()
        local conn = { sock = socket.tcp() }
        function conn:settimeout(...) return self.sock:settimeout(...) end
        function conn:connect(host, port)
            local ok, err = self.sock:connect(host, port)
            if not ok then return nil, err end
            local tls, werr = ssl.wrap(self.sock, { mode = "client", protocol = "any",
                options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" }, verify = "peer", cafile = ca_file })
            if not tls then return nil, werr end
            self.sock = tls
            tls:settimeout(8)
            tls:sni(host)
            local hok, herr = tls:dohandshake()
            if not hok then return nil, herr end
            local cert = tls:getpeercertificate()
            local ext = cert and cert:extensions()
            local san = ext and ext["2.5.29.17"]
            for _, name in ipairs(san and san.dNSName or {}) do
                if hostMatches(name, host) then return 1 end
            end
            return nil, "certificate does not match " .. host
        end
        function conn:send(...) return self.sock:send(...) end
        function conn:receive(...) return self.sock:receive(...) end
        function conn:close() return self.sock:close() end
        return conn
    end
end

local function getJSON(url, headers, ca_file)
    local sink = {}
    local request = { url = url, headers = headers, sink = ltn12.sink.table(sink), redirect = false }
    if ca_file then request.create = verified(ca_file) end
    socketutil:set_timeout(4, 8)
    local ok, code = pcall(function() return socket.skip(1, http.request(request)) end)
    socketutil:reset_timeout()
    if not ok or code ~= 200 then return nil, tostring(code) end
    local decoded, data = pcall(json.decode, table.concat(sink))
    if decoded and type(data) == "table" then return data end
    return nil, "bad response"
end

-- auth = { token, ca_file, allow_unverified, client_id }
local function authed(url, auth, scheme)
    if not auth.ca_file and not auth.allow_unverified then return nil, "no certificate file" end
    return getJSON(url, {
        ["Authorization"] = scheme .. " " .. auth.token,
        ["Client-Id"] = auth.client_id,
    }, auth.ca_file)
end

function Api.validate(auth)
    local data, err = authed("https://id.twitch.tv/oauth2/validate", auth, "OAuth")
    if data and type(data.login) == "string" then return data end
    return nil, err
end

-- Returns { live = bool, viewers = n, title = s } or nil.
function Api.stream(channel, auth)
    local data = authed("https://api.twitch.tv/helix/streams?user_login=" .. channel, auth, "Bearer")
    if not data or type(data.data) ~= "table" then return nil end
    local s = data.data[1]
    if type(s) ~= "table" then return { live = false } end
    return { live = true, viewers = tonumber(s.viewer_count) or 0, title = tostring(s.title or "") }
end

local function utcSeconds(stamp)
    local y, mo, d, h, mi, s = tostring(stamp):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
    if not y then return nil end
    local now = os.time()
    local offset = os.difftime(os.time(os.date("*t", now)), os.time(os.date("!*t", now)))
    return os.time{ year = y, month = mo, day = d, hour = h, min = mi, sec = s, isdst = false } + offset
end

local function text(value)
    return type(value) == "string" and value or ""
end

-- Everything a viewer may see about a channel. Returns nil if Twitch could not be reached.
-- me = { id, can_read_pins }; pins need the streamer or a moderator.
function Api.info(channel, auth, me)
    local function first(path)
        local data, err = authed("https://api.twitch.tv/helix/" .. path, auth, "Bearer")
        if not data then return nil, err end
        return type(data.data) == "table" and data.data[1] or nil, nil, data
    end
    local user = first("users?login=" .. channel)
    if type(user) ~= "table" or not tostring(user.id):match("^%d+$") then return nil end
    local info = { name = text(user.display_name), about = text(user.description),
        since = text(user.created_at):sub(1, 10), tags = {} }

    local stream, stream_err = first("streams?user_login=" .. channel)
    local set = first("channels?broadcaster_id=" .. user.id) or {}
    if type(stream) == "table" then
        info.live = true
        info.viewers = tonumber(stream.viewer_count)
        local started = utcSeconds(stream.started_at)
        info.uptime = started and math.max(0, os.time() - started)
    elseif not stream_err then
        info.live = false
    end
    info.title = text(set.title)
    info.game = text(set.game_name)
    info.language = text(set.broadcaster_language)
    for __, tag in ipairs(type(set.tags) == "table" and set.tags or {}) do
        if type(tag) == "string" then table.insert(info.tags, tag) end
    end
    local __, __, followers = first("channels/followers?first=1&broadcaster_id=" .. user.id)
    info.followers = followers and tonumber(followers.total)

    if me.id and me.can_read_pins then
        local __, err, pins = first("chat/pins?broadcaster_id=" .. user.id .. "&moderator_id=" .. me.id)
        if pins and type(pins.data) == "table" then
            info.pins = {}
            for __, pin in ipairs(pins.data) do
                local body = type(pin.message) == "table" and text(pin.message.text) or ""
                if body ~= "" then table.insert(info.pins, { from = text(pin.sender_user_name), text = body }) end
            end
        else
            info.pins_error = err
        end
    end
    return info
end

local function collect(out, seen, list, field)
    if type(list) ~= "table" then return end
    for _, e in ipairs(list) do
        local name = type(e) == "table" and e[field]
        if type(name) == "string" and name:match("^%S+$") and not seen[name] then
            seen[name] = true
            table.insert(out, name)
        end
    end
end

-- 7TV, BetterTTV and FrankerFaceZ names, channel emotes first. Cached per channel.
-- These are public lists, so no login is sent with them.
local function emoteJobs(channel, auth, out, seen)
    local id = auth.room_id -- Twitch sends this on joining, so no login is needed
    local function get(url) return getJSON(url) or {} end
    local function ffz(url)
        local sets = get(url).sets
        if type(sets) ~= "table" then return end
        for _, set in pairs(sets) do collect(out, seen, set.emoticons, "name") end
    end
    return {
        function()
            if id or not auth.token then return end
            local users = authed("https://api.twitch.tv/helix/users?login=" .. channel, auth, "Bearer")
            id = users and type(users.data) == "table" and users.data[1] and users.data[1].id
        end,
        function()
            if not id then return end
            local set = get("https://7tv.io/v3/users/twitch/" .. id).emote_set
            if type(set) == "table" then collect(out, seen, set.emotes, "name") end
        end,
        function()
            if not id then return end
            local bttv = get("https://api.betterttv.net/3/cached/users/twitch/" .. id)
            collect(out, seen, bttv.channelEmotes, "code")
            collect(out, seen, bttv.sharedEmotes, "code")
        end,
        function() ffz("https://api.frankerfacez.com/v1/room/" .. channel) end,
        function() collect(out, seen, get("https://7tv.io/v3/emote-sets/global").emotes, "name") end,
        function() collect(out, seen, get("https://api.betterttv.net/3/cached/emotes/global"), "code") end,
        function() ffz("https://api.frankerfacez.com/v1/set/global") end,
    }
end

-- Runs at most one request. Returns true once the channel's lists are complete.
function Api.step(channel, auth)
    local c = emote_cache[channel]
    -- try again after 5 minutes if nothing could be loaded
    if c and c.done and #c.names == 0 and os.time() - c.done >= 300 then c = nil end
    if not c then
        c = { names = {}, next = 1 }
        c.seen = {}
        c.jobs = emoteJobs(channel, auth, c.names, c.seen)
        emote_cache[channel] = c
    end
    if c.done then return true end
    local job = c.jobs[c.next]
    c.next = c.next + 1
    pcall(job)
    if c.next > #c.jobs then c.done = os.time() end
    return c.done ~= nil
end

-- The same names as a lookup table.
function Api.lookup(channel)
    return emote_cache[channel] and emote_cache[channel].seen or {}
end

function Api.names(channel)
    return emote_cache[channel] and emote_cache[channel].names or {}
end

-- Fetch a public file to `path`, replacing it only once the download is complete.
function Api.download(url, path)
    local file = io.open(path .. ".part", "wb")
    if not file then return false end
    socketutil:set_timeout(5, 20)
    local ok, code = pcall(function()
        return socket.skip(1, http.request{ url = url, sink = ltn12.sink.file(file) })
    end)
    socketutil:reset_timeout()
    pcall(file.close, file) -- the sink has usually closed it already
    if ok and code == 200 and os.rename(path .. ".part", path) then return true end
    os.remove(path .. ".part")
    return false
end

return Api
