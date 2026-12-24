-- Non-blocking Twitch chat connection plus the per-channel message buffers.
-- Sockets, TLS and the clock are injected, so this can be tested outside KOReader.
local irc = require("kindlerino_irc")

local HOST, PORT = "irc.chat.twitch.tv", 6697
local CONNECT_TIMEOUT = 20
local PING_AFTER, DEAD_AFTER = 330, 360
local MAX_READ_PER_TICK = 256 * 1024
local MENTIONS = "@"

local Client = {}
Client.__index = Client
Client.MENTIONS = MENTIONS

function Client.new(opts)
    local self = setmetatable({
        socket = opts.socket,
        ssl = opts.ssl,
        now = opts.now or os.time,
        host = opts.host or HOST,
        port = opts.port or PORT,
        ca_file = opts.ca_file,
        login = nil, token = nil,
        allow_unverified = false,
        max_messages = 200,
        highlights = {}, ignored = {},
        channels = {}, order = {},
        opened = {}, -- channels looked at this session; only these are joined
        buffers = { [MENTIONS] = { messages = {}, unread = 0 } },
        active = nil,
        state = "off", status = "Disconnected",
        dirty = true,
        chat_count = {}, -- messages per tab, for alternating name colors
        sent_times = {},
        own = {},
        rooms = {}, -- chat rules of each channel (slow mode and so on)
        room_ids = {}, -- numeric channel IDs, used to look up channel emotes
        seen_emotes = {}, -- Twitch emote names noticed in chat, with counts
    }, Client)
    return self
end

function Client:setStatus(status)
    self.status = status
    self.dirty = true
end

function Client:anonymous()
    return not (self.token and self.login)
end

-- Buffers ---------------------------------------------------------------

function Client:addChannel(input)
    local name = irc.channelName(input)
    if not name then return nil end
    if not self.buffers[name] then
        self.buffers[name] = { messages = {}, unread = 0 }
        table.insert(self.order, name)
    end
    return name
end

function Client:removeChannel(name)
    if name == MENTIONS or not self.buffers[name] then return end
    self.buffers[name] = nil
    self.own[name] = nil
    self.opened[name] = nil
    for i, n in ipairs(self.order) do
        if n == name then table.remove(self.order, i) break end
    end
    if self.state == "ready" then self:raw("PART #" .. name) end
    if self.active == name then self:setActive(self.order[1] or MENTIONS) end
    self.dirty = true
end

function Client:setActive(name)
    if not self.buffers[name] then return end
    self.active = name
    self.buffers[name].unread = 0
    self.dirty = true
    if name ~= MENTIONS and not self.opened[name] then
        self.opened[name] = true
        if self.state == "ready" then self:raw("JOIN #" .. name) end
    end
end

-- Start a new chat session: only the channel on screen gets joined.
function Client:newSession(name)
    self.opened = {}
    for _, buf in pairs(self.buffers) do buf.unread = 0 end
    self:setActive(self.buffers[name] and name or self.order[1] or MENTIONS)
end

function Client:push(name, entry)
    local buf = self.buffers[name]
    if not buf then return end
    entry.time = entry.time or self.now()
    table.insert(buf.messages, entry)
    while #buf.messages > self.max_messages do table.remove(buf.messages, 1) end
    if name == self.active then
        self.dirty = true
    elseif entry.kind ~= "system" then
        buf.unread = buf.unread + 1
        self.dirty = true
    end
end

function Client:system(text, name)
    if name and self.buffers[name] then
        self:push(name, { kind = "system", text = text })
    else
        for _, n in ipairs(self.order) do
            if self.opened[n] then self:push(n, { kind = "system", text = text }) end
        end
    end
end

function Client:isMention(text, reply_login)
    local lower = text:lower()
    if self.login then
        local me = self.login:lower()
        if reply_login == me then return true end
        if (" " .. lower .. " "):find("[^%w_]" .. me .. "[^%w_]") then return true end
    end
    for _, phrase in ipairs(self.highlights) do
        if phrase ~= "" and lower:find(phrase:lower(), 1, true) then return true end
    end
    return false
end

-- Connection ------------------------------------------------------------

function Client:connect()
    self:close()
    self.wanted = true
    local sock, err = self.socket.tcp()
    if not sock then return self:fail(err) end
    sock:settimeout(0)
    self.sock = sock
    self.state = "connecting"
    self.started = self.now()
    self.inbuf, self.outbuf = "", ""
    self:setStatus("Connecting…")
end

function Client:close()
    if self.sock then pcall(self.sock.close, self.sock) end
    self.sock = nil
    self.state = "off"
    self.retry_at = nil
end

function Client:disconnect()
    self.wanted = false
    self:close()
    self:setStatus("Disconnected")
end

-- fatal errors (bad login, bad certificate) are not retried
function Client:fail(reason, fatal)
    self:close()
    if fatal then
        self.wanted = false
        self:setStatus(tostring(reason))
        self:system(tostring(reason))
        return
    end
    self.backoff = math.min((self.backoff or 1) * 2, 60)
    self.retry_at = self.now() + self.backoff
    self:setStatus("Reconnecting in " .. self.backoff .. "s")
    self:system("Connection lost (" .. tostring(reason) .. "). Retrying.")
end

local function hostMatches(pattern, host)
    pattern = pattern:lower()
    if pattern == host then return true end
    if pattern:sub(1, 2) == "*." then
        return host:match("^[^.]+(%..+)$") == pattern:sub(2)
    end
    return false
end
Client.hostMatches = hostMatches

function Client:certificateMatchesHost()
    local cert = self.sock:getpeercertificate()
    if not cert then return false end
    local ext = cert:extensions()
    local san = ext and ext["2.5.29.17"]
    for _, name in ipairs(san and san.dNSName or {}) do
        if hostMatches(name, self.host) then return true end
    end
    return false
end

function Client:startTLS()
    local verify = self.ca_file ~= nil
    -- Never send a password-equivalent token over an unchecked connection by default.
    if not verify and not self:anonymous() and not self.allow_unverified then
        return self:fail("No CA certificate file found, so your login was not sent. See the README.", true)
    end
    local sock, err = self.ssl.wrap(self.sock, {
        mode = "client",
        protocol = "any",
        options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1", "no_tlsv1_1" },
        verify = verify and "peer" or "none",
        cafile = self.ca_file,
    })
    if not sock then return self:fail("TLS setup: " .. tostring(err)) end
    self.sock = sock
    sock:settimeout(0)
    if sock.sni then sock:sni(self.host) end
    self.verified = verify
    self.state = "handshake"
end

function Client:onSecure()
    if self.verified and not self:certificateMatchesHost() then
        return self:fail("Server certificate does not match " .. self.host, true)
    end
    self.state = "login"
    self.last_recv = self.now()
    self.pinged = false
    self:raw("CAP REQ :twitch.tv/tags twitch.tv/commands")
    if self:anonymous() then
        self:raw("NICK justinfan" .. math.random(10000, 99999))
    else
        self:raw("PASS oauth:" .. self.token)
        self:raw("NICK " .. self.login:lower())
    end
end

function Client:raw(line)
    if not self.sock then return end
    self.outbuf = self.outbuf .. line:gsub("[\r\n%z]", " ") .. "\r\n"
end

function Client:flush()
    while self.sock and #self.outbuf > 0 do
        local sent, err, last = self.sock:send(self.outbuf)
        local upto = sent or last or 0
        if upto > 0 then self.outbuf = self.outbuf:sub(upto + 1) end
        if not sent then
            if err ~= "timeout" and err ~= "wantwrite" and err ~= "wantread" then
                self:fail(err)
            end
            return
        end
    end
end

function Client:read()
    local total = 0
    while self.sock and total < MAX_READ_PER_TICK do
        local data, err, partial = self.sock:receive(4096)
        local chunk = data or partial
        if chunk and #chunk > 0 then
            total = total + #chunk
            self.last_recv = self.now()
            self.pinged = false
            self.inbuf = self.inbuf .. chunk
            local start = 1
            while true do
                local s, e = self.inbuf:find("\r\n", start, true)
                if not s then break end
                local line = self.inbuf:sub(start, s - 1)
                start = e + 1
                self:handleLine(line)
                if not self.sock or self.state == "connecting" then return end
            end
            self.inbuf = self.inbuf:sub(start)
        end
        if not data then
            if err ~= "timeout" and err ~= "wantread" and err ~= "wantwrite" then
                self:fail(err)
            end
            return
        end
    end
end

-- Call regularly (about once a second). Never blocks, apart from the DNS lookup.
function Client:step()
    local now = self.now()
    if self.state == "off" then
        if self.wanted and self.retry_at and now >= self.retry_at then self:connect() end
        return
    end
    if (self.state == "connecting" or self.state == "handshake" or self.state == "login")
            and now - self.started > CONNECT_TIMEOUT then
        return self:fail("timed out")
    end
    if self.state == "connecting" then
        local ok, err = self.sock:connect(self.host, self.port)
        if ok or err == "already connected" then
            self:startTLS()
        elseif err ~= "timeout" and err ~= "Operation already in progress" then
            return self:fail(err)
        end
    end
    if self.state == "handshake" then
        local ok, err = self.sock:dohandshake()
        if ok then
            self:onSecure()
        elseif err ~= "wantread" and err ~= "wantwrite" and err ~= "timeout" then
            return self:fail("TLS: " .. tostring(err))
        end
    end
    if self.state == "login" or self.state == "ready" then
        self:flush()
        self:read()
        self:flush()
    end
    if self.state == "ready" then
        if now - self.last_recv > DEAD_AFTER then
            self:fail("no response")
        elseif now - self.last_recv > PING_AFTER and not self.pinged then
            self.pinged = true
            self:raw("PING :keepalive")
        end
    end
end

-- Incoming --------------------------------------------------------------

local function badges(tags)
    local b = tags.badges or ""
    local out = ""
    if b:find("broadcaster/", 1, true) then out = out .. "[B]" end
    if tags.mod == "1" then out = out .. "[M]" end
    if b:find("vip/", 1, true) then out = out .. "[V]" end
    if tags.subscriber == "1" then out = out .. "[S]" end
    return out
end

-- The tag looks like "25:0-4,6-10/1902:12-16", counted in characters.
-- Returns the set of Twitch emote names used in this message.
function Client:noteEmotes(text, tag)
    local found = {}
    if not tag or tag == "" then return found end
    local chars = {}
    for ch in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do table.insert(chars, ch) end
    local offset = text:sub(1, 8) == "\001ACTION " and 8 or 0
    for from, to in tag:gmatch("[:,](%d+)%-(%d+)") do
        local name = table.concat(chars, "", math.min(from + 1 + offset, #chars + 1), math.min(to + 1 + offset, #chars))
        if name:match("^%S+$") then
            self.seen_emotes[name] = (self.seen_emotes[name] or 0) + 1
            found[name] = true
        end
    end
    return found
end

function Client:addChat(chan, msg, text)
    local tags = msg.tags
    local login = msg.nick or ""
    if self.ignored[login] then return end
    local emotes = self:noteEmotes(text, tags.emotes)
    local action = text:match("^\001ACTION (.-)\001?$")
    if action then text = action end
    local name = irc.clean(tags["display-name"])
    if name == "" then name = login end
    if name:lower() ~= login and login ~= "" then name = name .. " (" .. login .. ")" end
    local reply_login = tags["reply-parent-user-login"]
    text = irc.clean(text)
    local entry = {
        kind = "chat", id = tags.id, login = login, name = name, text = text,
        action = action ~= nil, emotes = emotes, badges = badges(tags), channel = chan,
        reply_to = tags["reply-parent-display-name"],
        reply_body = tags["reply-parent-msg-body"] and irc.clean(tags["reply-parent-msg-body"]),
        time = tags["tmi-sent-ts"] and math.floor((tonumber(tags["tmi-sent-ts"]) or 0) / 1000) or nil,
    }
    local own = self.login and login == self.login:lower()
    entry.own = own or nil
    entry.mention = not own and self:isMention(text, reply_login)
    local function odd(tab)
        self.chat_count[tab] = (self.chat_count[tab] or 0) + 1
        return self.chat_count[tab] % 2 == 1
    end
    entry.light = not odd(chan)
    self:push(chan, entry)
    if entry.mention then
        entry.light_mention = not odd(MENTIONS)
        self:push(MENTIONS, entry)
    end
end

function Client:handleLine(line)
    local msg = irc.parse(line)
    if not msg then return end
    local cmd, p, tags = msg.command, msg.params, msg.tags
    local chan = p[1] and p[1]:match("^#(.+)$")
    if cmd == "PING" then
        self:raw("PONG :" .. (p[#p] or "tmi.twitch.tv"))
    elseif cmd == "001" then
        self.state = "ready"
        self.backoff = nil
        if not self:anonymous() and p[1] then self.login = p[1] end
        for _, name in ipairs(self.order) do
            if self.opened[name] then self:raw("JOIN #" .. name) end
        end
        self:setStatus(self:anonymous() and "Read-only" or ("Logged in as " .. self.login))
    elseif cmd == "RECONNECT" then
        self:system("Twitch asked us to reconnect.")
        self:connect()
    elseif cmd == "JOIN" and chan then
        self:system("Joined #" .. chan, chan)
    elseif cmd == "PRIVMSG" and chan and p[2] then
        self:addChat(chan, msg, p[2])
    elseif cmd == "ROOMSTATE" and chan then
        -- later updates carry only the rule that changed
        self.rooms[chan] = self.rooms[chan] or {}
        for key, value in pairs(tags) do self.rooms[chan][key] = value end
        if tags["room-id"] and tags["room-id"]:match("^%d+$") then self.room_ids[chan] = tags["room-id"] end
    elseif cmd == "USERSTATE" and chan then
        self.own[chan] = tags
    elseif cmd == "NOTICE" then
        local text = irc.clean(p[#p])
        if text:find("Login authentication failed", 1, true) or text:find("Improperly formatted auth", 1, true) then
            self:fail("Twitch rejected the login. Check your username and token.", true)
        else
            self:system(text, chan or self.active)
        end
    elseif cmd == "USERNOTICE" and chan then
        local text = irc.clean(tags["system-msg"])
        if text == "" and tags["msg-id"] == "announcement" then text = "Announcement" end
        if p[2] then
            text = text .. " — " .. irc.clean(tags["display-name"]) .. ": " .. irc.clean(p[2])
        end
        self:system(text, chan)
    elseif cmd == "CLEARCHAT" and chan then
        local target = p[2]
        if target then
            self:markDeleted(chan, function(e) return e.login == target end)
            local secs = tags["ban-duration"]
            self:system(target .. (secs and (" was timed out for " .. secs .. "s") or " was banned"), chan)
        else
            self:markDeleted(chan, function() return true end)
            self:system("Chat was cleared by a moderator", chan)
        end
    elseif cmd == "CLEARMSG" and chan then
        local id = tags["target-msg-id"]
        if id then self:markDeleted(chan, function(e) return e.id == id end) end
    end
end

function Client:markDeleted(chan, match)
    -- Mention entries are the same tables, so they are updated too.
    for _, e in ipairs(self.buffers[chan] and self.buffers[chan].messages or {}) do
        if e.kind == "chat" and match(e) then e.deleted = true end
    end
    self.dirty = true
end

-- Outgoing --------------------------------------------------------------

-- Returns true, or nil and a reason the message was not sent.
-- `reply` is the message being answered ({ id, name, login, text }).
function Client:say(chan, text, reply)
    if self:anonymous() then return nil, "Log in to send messages." end
    if self.state ~= "ready" then return nil, "Not connected yet." end
    if not self.buffers[chan] or chan == MENTIONS then return nil, "Pick a channel tab first." end
    text = irc.clean(text):gsub("^%s+", "")
    if text == "" then return nil, "Nothing to send." end
    local me = text:match("^/me%s+(.+)$")
    if not me and text:match("^[/.]%a") then
        return nil, "That command is not supported."
    end
    local now = self.now()
    while self.sent_times[1] and now - self.sent_times[1] >= 30 do table.remove(self.sent_times, 1) end
    if #self.sent_times >= 20 then return nil, "Slow down: 20 messages per 30 seconds." end
    text = irc.truncate(text, 500)
    local prefix = reply and reply.id and ("@reply-parent-msg-id=" .. reply.id:gsub("[^%w%-]", "") .. " ") or ""
    self:raw(prefix .. "PRIVMSG #" .. chan .. " :" .. text)
    self:flush()
    if not self.sock then return nil, "Connection lost." end
    table.insert(self.sent_times, now)
    -- Twitch does not echo our own messages back, so add it ourselves.
    local state = self.own[chan] or {}
    self:addChat(chan, { nick = self.login:lower(), tags = {
        ["display-name"] = state["display-name"], badges = state.badges,
        mod = state.mod, subscriber = state.subscriber,
        ["reply-parent-display-name"] = reply and reply.name,
        ["reply-parent-user-login"] = reply and reply.login,
        ["reply-parent-msg-body"] = reply and reply.text,
    } }, me and ("\001ACTION " .. me .. "\001") or text)
    return true
end

return Client
