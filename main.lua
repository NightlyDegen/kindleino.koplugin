--[[--
Kindleino: Chatterino-style Twitch chat for KOReader.
@module koplugin.kindleino
--]]
local ButtonDialog = require("ui/widget/buttondialog")
local Device = require("device")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local TextViewer = require("ui/widget/textviewer")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local T = require("ffi/util").template
local _ = require("gettext")

local PLUGIN_DIR = debug.getinfo(1, "S").source:match("^@(.*)/") or "."

-- Load our own modules under unique names so they cannot clash with other plugins.
local function loadModule(name, file)
    if not package.loaded[name] then
        package.loaded[name] = dofile(PLUGIN_DIR .. "/" .. file)
    end
    return package.loaded[name]
end
local irc = loadModule("kindleino_irc", "irc.lua")
local Client = loadModule("kindleino_client", "client.lua")
loadModule("kindleino_theme", "theme.lua")
loadModule("kindleino_render", "render.lua")
local ChatView = loadModule("kindleino_view", "chatview.lua")
local Api = loadModule("kindleino_api", "api.lua")
loadModule("kindleino_suggest", "suggest.lua")
local Vault = loadModule("kindleino_vault", "vault.lua")
local Words = loadModule("kindleino_words", "words.lua")
local Composer = loadModule("kindleino_composer", "composer.lua")

-- Downloaded word list for completion.
local WORD_DIR = DataStorage:getDataDir() .. "/cache/kindleino"
local WORD_FILE = WORD_DIR .. "/words_en.txt"
local WORD_URL = "https://raw.githubusercontent.com/hermitdave/FrequencyWords/master/content/2018/en/en_50k.txt"
local TOKEN_FILE = DataStorage:getSettingsDir() .. "/twitch_token.txt"
-- Third-party site that makes a token with the permissions (scopes) you pick.
local TOKEN_SITE = "twitchtokengenerator.com"

-- Shared between the file manager and reader instances, so scrollback survives.
local shared = {}

local Kindleino = WidgetContainer:extend{
    name = "kindleino",
    is_doc_only = false,
}

function Kindleino:init()
    if not shared.settings then
        local dir = DataStorage:getSettingsDir()
        local path = dir .. "/kindleino.lua"
        -- carry settings and the login over from earlier names of the plugin
        local function adopt(old, new)
            if not lfs.attributes(new, "mode") and lfs.attributes(old, "mode") then os.rename(old, new) end
        end
        adopt(dir .. "/kindlerino.lua", path)
        adopt(dir .. "/twitchchat.lua", path)
        adopt(dir .. "/kindlerino.key", dir .. "/kindleino.key")
        shared.settings = LuaSettings:open(path)
    end
    self.settings = shared.settings
    self:importOlderSettings()
    Dispatcher:registerAction("kindleino_open",
        { category = "none", event = "OpenKindleino", title = _("Open Kindleino"), general = true })
    self.ui.menu:registerToMainMenu(self)
end

function Kindleino:save(key, value)
    self.settings:saveSetting(key, value)
    self.settings:flush()
end

local function findCAFile()
    for __, path in ipairs({
        "data/ca-bundle.crt", -- present in some KOReader installs
        PLUGIN_DIR .. "/cacert.pem",
        DataStorage:getSettingsDir() .. "/cacert.pem",
        "/etc/ssl/certs/ca-certificates.crt",
        "/etc/pki/tls/certs/ca-bundle.crt",
        "/etc/ssl/cert.pem",
    }) do
        if lfs.attributes(path, "mode") == "file" then return path end
    end
end

local function readToken(text)
    local token = (text or ""):gsub("%s", ""):gsub("^oauth:", "")
    if token:match("^%w+$") then return token end
end

-- One-time copy of login, channels and highlight words from the Neo, dev and stable builds.
function Kindleino:importOlderSettings()
    if self.settings:readSetting("imported") then return end
    local function old(key)
        for __, prefix in ipairs({ "twitchchat_neo_", "twitchchat_dev_", "twitchchat_" }) do
            local value = G_reader_settings:readSetting(prefix .. key)
            if value ~= nil then return value end
        end
    end
    local function keep(key, value)
        if value ~= nil and self.settings:readSetting(key) == nil then self.settings:saveSetting(key, value) end
    end
    keep("token", readToken(old("oauth_token")))
    keep("login", irc.channelName(old("username")))
    local channels, seen = {}, {}
    local candidates = { old("channel") }
    for __, name in ipairs(old("saved_channels") or {}) do table.insert(candidates, name) end
    for __, name in ipairs(candidates) do
        name = irc.channelName(name)
        if name and not seen[name] and #channels < 8 then
            seen[name] = true
            table.insert(channels, name)
        end
    end
    if #channels > 0 then keep("channels", channels) end
    local words = {}
    for word in tostring(old("highlight_words") or ""):gmatch("[^,]+") do
        word = word:match("^%s*(.-)%s*$")
        if word ~= "" then table.insert(words, word) end
    end
    if #words > 0 then keep("highlights", words) end
    self:save("imported", true)
end

function Kindleino:auth(client)
    return { token = client.token, ca_file = client.ca_file,
        allow_unverified = client.allow_unverified, client_id = shared.client_id }
end

-- Look up the username and client ID that belong to the token.
function Kindleino:validate(client)
    if not client.token then return end
    local info = Api.validate(self:auth(client))
    if info then
        shared.client_id = info.client_id
        shared.user_id = tostring(info.user_id or ""):match("^%d+$")
        shared.scopes = " " .. table.concat(info.scopes or {}, " ") .. " "
        client.login = info.login
        self:save("login", info.login)
    end
    return info
end

function Kindleino:streamFor(client)
    local info = shared.stream
    if info and info.channel == client.active then return info end
end

-- At most one lookup per channel every 5 minutes. Needs a login.
function Kindleino:updateStream(client)
    local channel = client.active
    if client.state ~= "ready" or not shared.client_id or client:anonymous()
            or not channel or channel == client.MENTIONS then return end
    shared.checked = shared.checked or {}
    local entry = shared.checked[channel]
    if not entry or os.time() - entry.at >= 300 then
        local info = Api.stream(channel, self:auth(client))
        entry = { at = os.time(), info = info }
        if info then info.channel = channel end
        shared.checked[channel] = entry
        client.dirty = true
    end
    if shared.stream ~= entry.info then
        shared.stream = entry.info
        client.dirty = true
    end
end

function Kindleino:vault()
    if not shared.vault then
        local dir = DataStorage:getSettingsDir()
        os.remove(dir .. "/twitchchat.lua.old")
        os.remove(dir .. "/kindlerino.lua.old")
        shared.vault = Vault.new{
            settings = self.settings, sha = require("ffi/sha2"),
            settings_file = dir .. "/kindleino.lua",
            key_file = dir .. "/kindleino.key", token_file = TOKEN_FILE,
        }
    end
    return shared.vault
end

function Kindleino:getClient()
    if not shared.client then
        local client = Client.new{ socket = require("socket"), ssl = require("ssl") }
        for __, name in ipairs(self.settings:readSetting("channels") or {}) do
            client:addChannel(name)
        end
        shared.client = client
    end
    self:applySettings(shared.client)
    return shared.client
end

function Kindleino:applySettings(client)
    client.ca_file = findCAFile()
    client.highlights = self.settings:readSetting("highlights") or {}
    client.ignored = self.settings:readSetting("ignored") or {}
    client.allow_unverified = self.settings:isTrue("allow_unverified")
    local vault = self:vault()
    vault:migrate(readToken)
    client.token = vault:token()
    client.login = self.settings:readSetting("login")
end

function Kindleino:notify(text)
    UIManager:show(InfoMessage:new{ text = text, timeout = 3 })
end

function Kindleino:open(read_only)
    if shared.view then return end
    self:getClient()
    if self:vault():locked() and not read_only then
        return self:askUnlock(function() self:open() end, function() self:open(true) end)
    end
    NetworkMgr:runWhenOnline(function()
        if shared.view then return end
        local client = self:getClient()
        self:validate(client)
        client:newSession(self.settings:readSetting("last_channel"))
        client:connect()
        shared.view = ChatView:new{ client = client, plugin = self }
        UIManager:show(shared.view)
    end)
end

function Kindleino:onOpenKindleino()
    self:open()
    return true
end

function Kindleino:onViewClosed()
    shared.view = nil
end

function Kindleino:redraw()
    if shared.view then shared.view:render(true) end
end

function Kindleino:prompt(title, initial, callback, opts)
    opts = opts or {}
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = initial or "",
        input_hint = opts.hint,
        text_type = opts.password and "password" or nil,
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = opts.ok or _("OK"), is_enter_default = true, callback = function()
                local value = dialog:getInputText()
                UIManager:close(dialog)
                callback(value)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Kindleino:saveChannels()
    self:save("channels", shared.client.order)
end

function Kindleino:join(input)
    local client = self:getClient()
    local name = client:addChannel(input)
    if not name then return self:notify(_("That is not a valid channel name.")) end
    self:saveChannels()
    if shared.view then
        shared.view:openTab(name)
    else
        client:setActive(name)
        self:save("last_channel", name)
    end
end

local function chatRules(room)
    local rules = {}
    if room["emote-only"] == "1" then table.insert(rules, _("emotes only")) end
    if room["subs-only"] == "1" then table.insert(rules, _("subscribers only")) end
    local minutes = tonumber(room["followers-only"])
    if minutes and minutes >= 0 then
        table.insert(rules, minutes == 0 and _("followers only") or T(_("followers of %1+ minutes only"), minutes))
    end
    local slow = tonumber(room.slow)
    if slow and slow > 0 then table.insert(rules, T(_("slow mode, %1 s"), slow)) end
    if room.r9k == "1" then table.insert(rules, _("unique messages only")) end
    return #rules > 0 and table.concat(rules, ", ") or _("no restrictions")
end

function Kindleino:describeChannel(channel, info, room)
    local lines = {}
    local function add(label, value)
        if value and value ~= "" then table.insert(lines, label .. ": " .. tostring(value)) end
    end
    if info then
        for __, pin in ipairs(info.pins or {}) do add(T(_("Pinned, from %1"), pin.from), pin.text) end
        if info.live ~= nil then
            table.insert(lines, info.live and _("LIVE now") or _("Offline"))
        end
        add(info.live and _("Title") or _("Last title"), info.title)
        add(_("Category"), info.game)
        if info.live then
            add(_("Viewers"), info.viewers)
            if info.uptime then
                add(_("Live for"), string.format("%d h %02d min",
                    math.floor(info.uptime / 3600), math.floor(info.uptime % 3600 / 60)))
            end
        end
        add(_("Followers"), info.followers)
        add(_("Language"), info.language)
        add(_("Tags"), table.concat(info.tags, ", "))
    end
    add(_("Chat"), room and chatRules(room))
    if info then
        add(_("About"), info.about)
        add(_("On Twitch since"), info.since)
        if info.pins and #info.pins == 0 then table.insert(lines, _("No pinned message.")) end
        if not info.pins then
            table.insert(lines, info.pins_error == "403"
                and _("Pinned messages are only shown to the streamer and moderators.")
                or _("Pinned messages need a moderator's token with moderator:read:chat_messages."))
        end
    else
        table.insert(lines, _("Log in to see the title, viewers and more."))
    end
    return table.concat(lines, "\n\n")
end

-- Opened by tapping the channel name.
function Kindleino:showChannelInfo()
    local client = self:getClient()
    local channel = client.active
    if not channel or channel == client.MENTIONS then return end
    local function show(info)
        UIManager:show(TextViewer:new{
            title = "#" .. channel,
            text = self:describeChannel(channel, info, client.rooms[channel]),
        })
    end
    if client:anonymous() or not shared.client_id then return show(nil) end
    NetworkMgr:runWhenOnline(function()
        local loading = InfoMessage:new{ text = _("Loading channel info…") }
        UIManager:show(loading)
        UIManager:forceRePaint()
        local scopes = shared.scopes or ""
        local ok, info = pcall(Api.info, channel, self:auth(client), {
            id = shared.user_id,
            can_read_pins = scopes:find(" moderator:read:chat_messages ", 1, true) ~= nil
                or scopes:find(" moderator:manage:chat_messages ", 1, true) ~= nil,
        })
        UIManager:close(loading)
        if not ok or not info then return self:notify(_("Could not load channel info.")) end
        show(info)
    end)
end

-- Used by the "+" tab and the menu.
function Kindleino:promptChannel()
    self:prompt(_("Add a channel"), "", function(v) self:join(v) end,
        { ok = _("Add"), hint = _("channel name") })
end

function Kindleino:setIgnored(login, ignore)
    login = irc.channelName(login)
    if not login then return end
    local ignored = self.settings:readSetting("ignored") or {}
    ignored[login] = ignore or nil
    self:save("ignored", ignored)
    if shared.client then shared.client.ignored = ignored end
    self:notify(T(ignore and _("Ignoring %1") or _("No longer ignoring %1"), login))
end

function Kindleino:compose(initial, reply, channel)
    local client = self:getClient()
    channel = channel or client.active
    if client:anonymous() then return self:notify(_("Reading only. To send, log in or unlock under Tools > Kindleino > Account.")) end
    if channel == client.MENTIONS then return self:notify(_("Pick a channel tab first.")) end
    local title = reply and T(_("Reply to %1"), reply.name) or T(_("Message #%1"), channel)
    local function send(text)
        local command, arg = text:match("^/(%a+)%s*(%S*)")
        if command == "join" then return self:join(arg)
        elseif command == "part" then
            client:removeChannel(channel)
            self:saveChannels()
        elseif command == "ignore" or command == "unignore" then
            self:setIgnored(arg, command == "ignore")
        elseif command == "clear" then
            client.buffers[channel].messages = {}
        else
            local ok, err = client:say(channel, text, reply)
            if not ok then
                self:notify(_(err))
                return self:compose(text, reply, channel) -- keep what was typed
            end
        end
        self:redraw()
    end

    -- chatters in this tab, most recent first, for @ completion
    local users, listed = {}, {}
    local messages = client.buffers[channel] and client.buffers[channel].messages or {}
    for i = #messages, 1, -1 do
        local login = messages[i].login
        if login and not listed[login] then
            listed[login] = true
            table.insert(users, login)
        end
    end

    Composer.show{
        title = title,
        text = initial or "",
        autocorrect = self.settings:nilOrTrue("autocorrect"),
        sources = function()
            local suggest = self.settings:nilOrTrue("suggestions")
            return {
                users = suggest and users or {},
                emotes = suggest and Api.names(channel) or {},
                seen = suggest and client.seen_emotes or {},
                recent = suggest and self.settings:readSetting("recent_emotes") or {},
                words = self.settings:nilOrTrue("word_completion") and Words.complete or nil,
            }
        end,
        on_send = send,
        on_used = function(name) self:rememberEmote(name) end,
        on_emotes = function(draft) self:pickEmote(channel, draft, reply) end,
    }
end

function Kindleino:rememberEmote(name)
    local recent = self.settings:readSetting("recent_emotes") or {}
    for i = #recent, 1, -1 do
        if recent[i] == name then table.remove(recent, i) end
    end
    table.insert(recent, 1, name)
    recent[13] = nil
    self:save("recent_emotes", recent)
end

-- Load the dictionary, downloading it the first time.
function Kindleino:prepareWords()
    if Words.loaded() or not self.settings:nilOrTrue("word_completion") then return false end
    if shared.words_failed and os.time() - shared.words_failed < 300 then return false end
    if Words.load(WORD_FILE) then return true end
    lfs.mkdir(DataStorage:getDataDir() .. "/cache")
    lfs.mkdir(WORD_DIR)
    if not (Api.download(WORD_URL, WORD_FILE) and Words.load(WORD_FILE)) then
        shared.words_failed = os.time()
    end
    return true
end

-- One emote list request per call, so opening the message box stays quick.
function Kindleino:preloadEmotes(client)
    local channel = client.active
    if client.state ~= "ready" then return end
    if not client:anonymous() and self:prepareWords() then return end -- one slow job per tick
    if not channel or channel == client.MENTIONS or not client.room_ids[channel] then return end
    if not (self.settings:nilOrTrue("suggestions") or self.settings:nilOrTrue("emote_colons")) then return end
    local before = #Api.names(channel)
    local auth = self:auth(client)
    auth.room_id = client.room_ids[channel]
    Api.step(channel, auth)
    if #Api.names(channel) ~= before then client.dirty = true end
end

function Kindleino:emoteLookup(channel)
    return Api.lookup(channel)
end

function Kindleino:emoteVersion(channel)
    return #Api.names(channel)
end

function Kindleino:copy(text)
    Device.input.setClipboardText(text)
    self:notify(_("Copied"))
end

-- Pop-up for a chatter, opened by tapping their name.
function Kindleino:showMessageActions(m)
    local dialog
    local function button(text, fn, enabled)
        return { text = text, enabled = enabled, callback = function() UIManager:close(dialog); fn() end }
    end
    local can_copy = Device:hasClipboard()
    dialog = ButtonDialog:new{
        title = m.name .. ": " .. (m.deleted and "<message deleted>" or irc.truncate(m.text, 120)),
        buttons = {
            {
                button(_("Reply"), function() self:compose("", m, m.channel) end, m.id ~= nil),
                button(_("Mention"), function() self:compose("@" .. m.login .. " ", nil, m.channel) end),
            },
            {
                button(_("Copy message"), function() self:copy(m.text) end, can_copy and not m.deleted),
                button(_("Copy name"), function() self:copy(m.login) end, can_copy),
            },
            {
                button(_("History"), function()
                    self:showMessageList(m.name, function(other) return other.login == m.login end)
                end),
                button(_("Ignore"), function() self:setIgnored(m.login, true) end),
            },
            { button(_("Cancel"), function() end) },
        },
    }
    UIManager:show(dialog)
end

function Kindleino:pickList(title, items, on_cancel)
    local menu, chosen
    for __, item in ipairs(items) do
        local run = item.callback
        item.callback = function() chosen = true; run() end
    end
    menu = Menu:new{
        close_callback = function()
            UIManager:close(menu)
            if on_cancel and not chosen then
                chosen = true
                on_cancel()
            end
        end,
        title = title,
        item_table = items,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
    }
    UIManager:show(menu)
end

-- Newest first; `match` narrows the list.
function Kindleino:showMessageList(title, match)
    local client = self:getClient()
    local items = {}
    local messages = client.buffers[client.active].messages
    for i = #messages, 1, -1 do
        local m = messages[i]
        if m.kind == "chat" and not m.deleted and (not match or match(m)) then
            table.insert(items, { text = m.name .. ": " .. m.text, callback = function()
                self:showMessageActions(m)
            end })
        end
    end
    if #items == 0 then return self:notify(_("No messages found.")) end
    self:pickList(title or _("Recent messages"), items)
end

function Kindleino:search()
    self:prompt(_("Search this tab"), "", function(query)
        query = query:lower()
        if query == "" then return end
        self:showMessageList(_("Search results"), function(m)
            return (m.name .. " " .. m.text):lower():find(query, 1, true) ~= nil
        end)
    end, { ok = _("Find") })
end

function Kindleino:pickEmote(channel, draft, reply)
    local client = self:getClient()
    NetworkMgr:runWhenOnline(function()
        local loading = InfoMessage:new{ text = _("Loading emotes…") }
        UIManager:show(loading)
        UIManager:forceRePaint()
        local auth = self:auth(client)
        auth.room_id = client.room_ids[channel]
        while not Api.step(channel, auth) do end
        local names = Api.names(channel)
        UIManager:close(loading)
        local function insert(name)
            self:rememberEmote(name)
            local space = (draft == "" or draft:match("%s$")) and "" or " "
            self:compose(draft .. space .. name .. " ", reply, channel)
        end
        local items = {}
        local function add(name)
            table.insert(items, { text = name, callback = function() insert(name) end })
        end
        for __, name in ipairs(self.settings:readSetting("recent_emotes") or {}) do add(name) end
        for __, name in ipairs(names) do add(name) end
        if #items == 0 then
            self:notify(_("Could not load emotes."))
            return self:compose(draft, reply, channel)
        end
        -- backing out returns to the message being typed
        self:pickList(_("Emotes"), items, function() self:compose(draft, reply, channel) end)
    end)
end

function Kindleino:openEmotes()
    local client = self:getClient()
    if client:anonymous() then return self:notify(_("Reading only. To send, log in or unlock under Tools > Kindleino > Account.")) end
    if not client.active or client.active == client.MENTIONS then return self:notify(_("Pick a channel tab first.")) end
    self:pickEmote(client.active, "", nil)
end

function Kindleino:showChannelMenu()
    local client = self:getClient()
    local dialog
    local function button(text, fn, enabled)
        return { text = text, enabled = enabled, callback = function() UIManager:close(dialog); fn() end }
    end
    local name = client.active ~= client.MENTIONS and client.active or nil
    dialog = ButtonDialog:new{ buttons = {
        {
            button(_("Add channel"), function() self:promptChannel() end),
            button(name and T(_("Leave #%1"), name) or _("Leave channel"), function()
                client:removeChannel(name)
                self:saveChannels()
                self:redraw()
            end, name ~= nil),
        },
        {
            button(_("Search chat"), function() self:search() end),
            button(_("Recent messages"), function() self:showMessageList() end),
        },
        { button(_("Chat settings"), function() self:showChatSettings() end) },
        {
            button(_("Close chat"), function() if shared.view then shared.view:onClose() end end),
            button(_("Cancel"), function() end),
        },
    } }
    UIManager:show(dialog)
end

function Kindleino:editHighlights()
    local words = table.concat(self.settings:readSetting("highlights") or {}, ", ")
    self:prompt(_("Highlight words, separated by commas"), words, function(v)
        local list = {}
        for w in v:gmatch("[^,]+") do
            w = w:match("^%s*(.-)%s*$")
            if w ~= "" then table.insert(list, w) end
        end
        self:save("highlights", list)
        self:getClient()
    end)
end

function Kindleino:unignore()
    local names = {}
    for n in pairs(self.settings:readSetting("ignored") or {}) do table.insert(names, n) end
    self:prompt(_("Username to unignore"), "", function(v) self:setIgnored(v, false) end,
        { hint = table.concat(names, ", ") })
end

-- Settings for how chat looks. The chat redraws behind the panel as you tap.
function Kindleino:showChatSettings()
    local dialog
    local function apply(change)
        UIManager:close(dialog)
        change()
        self.settings:flush()
        self:redraw()
        self:showChatSettings()
    end
    local function toggle(label, key)
        local on = self.settings:nilOrTrue(key)
        return { text = label .. ": " .. (on and _("on") or _("off")), callback = function()
            apply(function() self.settings:saveSetting(key, not on) end)
        end }
    end
    -- tapping steps through the choices
    local function cycle(label, key, default, choices)
        local value = self.settings:readSetting(key) or default
        local at = 1
        for i, choice in ipairs(choices) do
            if choice[1] == value then at = i end
        end
        return { text = label .. ": " .. choices[at][2], callback = function()
            apply(function() self.settings:saveSetting(key, choices[at % #choices + 1][1]) end)
        end }
    end
    local compact = self.settings:isTrue("compact")
    local function open(text, fn)
        return { text = text, callback = function() UIManager:close(dialog); fn() end }
    end
    dialog = ButtonDialog:new{
        title = _("Chat settings"),
        buttons = {
            {
                cycle(_("Text"), "font_size", 20, { { 17, _("small") }, { 20, _("medium") }, { 24, _("large") } }),
                { text = _("Spacing") .. ": " .. (compact and _("compact") or _("roomy")), callback = function()
                    apply(function() self.settings:saveSetting("compact", not compact) end)
                end },
            },
            { toggle(_("Timestamps"), "timestamps"), toggle(_("Badges"), "badges") },
            { toggle(_("Name colors"), "shaded_names"), toggle(_("Emote colons"), "emote_colons") },
            { { text = _("Clock") .. ": " .. (shared.view and shared.view:twelveHour() and _("12-hour") or _("24-hour")),
                callback = function()
                    local twelve = shared.view and shared.view:twelveHour()
                    apply(function() self.settings:saveSetting("clock12", not twelve) end)
                end } },
            {
                cycle(_("Update"), "refresh_seconds", 3, { { 1, "1 s" }, { 3, "3 s" }, { 10, "10 s" } }),
                cycle(_("Flash"), "full_refresh_pages", 5,
                    { { 0, _("never") }, { 1, _("every page") }, { 5, _("5 pages") }, { 12, _("12 pages") } }),
            },
            { open(_("Highlight words"), function() self:editHighlights() end),
              open(_("Unignore a user"), function() self:unignore() end) },
            { open(_("Done"), function() end) },
        },
    }
    UIManager:show(dialog)
end

-- A QR code, so the token site can be opened on a phone without typing it.
function Kindleino:showTokenQR()
    local QRMessage = require("ui/widget/qrmessage")
    local size = math.floor(math.min(Device.screen:getWidth(), Device.screen:getHeight()) * 0.75)
    UIManager:show(QRMessage:new{ text = "https://" .. TOKEN_SITE, width = size, height = size })
end

function Kindleino:showTokenHelp(on_done)
    local dialog
    local function button(text, fn)
        return { text = text, callback = function() UIManager:close(dialog); fn() end }
    end
    dialog = ButtonDialog:new{
        title = T(_([[
How to get a token

1. On a phone or computer, open %1
2. Pick the permissions (scopes) chat:read and chat:edit.
3. Generate the token and sign in with Twitch.
4. Copy the Access Token (not the refresh token or client ID).

Optional: add moderator:read:chat_messages to see pinned messages in channels you moderate.

BE CAREFUL: the token works like a password for your chat. Anyone who has it can write as you. Never share it or show it on stream. Kindleino stores it encrypted; for real protection, turn on the passphrase lock under Account.

%1 is a third-party site, not run by Twitch or by Kindleino. Use it at your own risk. You can cancel a token at twitch.tv/settings/connections.]]), TOKEN_SITE),
        buttons = {
            {
                button(_("Show QR code"), function() self:showTokenQR() end),
                button(_("Enter token"), function() self:editAccount(on_done) end),
            },
            { button(_("Close"), function() end) },
        },
    }
    UIManager:show(dialog)
end

function Kindleino:logIn(token, on_done)
    NetworkMgr:runWhenOnline(function()
        local client = self:getClient()
        client.token = token
        local info = self:validate(client)
        if not info then
            self:applySettings(client) -- go back to the saved login
            if not client.ca_file and not client.allow_unverified then
                return self:notify(_("No certificate file was found, so the token was not sent. See \"Certificates\" in the README."))
            end
            return self:notify(_("Could not log in. Check the token and your connection."))
        end
        os.remove(TOKEN_FILE)
        local was_locked = self:vault():mode() == "pass"
        if not self:vault():store(token) then
            return self:notify(_("Logged in, but the token could not be encrypted, so it was not saved."))
        end
        if was_locked and self:vault():mode() ~= "pass" then
            UIManager:show(InfoMessage:new{ text = _("The passphrase lock is now off. Turn it on again under Account.") })
        end
        if on_done then on_done() end
        local scopes = " " .. table.concat(info.scopes or {}, " ") .. " "
        if not scopes:find(" chat:edit ", 1, true) then
            return self:notify(T(_("Logged in as %1, but this token cannot send messages. Make a new one with chat:edit."), info.login))
        end
        self:notify(T(_("Logged in as %1"), info.login))
    end)
end

function Kindleino:editAccount(on_done)
    local dialog
    dialog = InputDialog:new{
        title = _("Log in with token"),
        description = T(_("Get a token at %1 with chat:read and chat:edit. Your username is filled in for you."), TOKEN_SITE),
        input = "",
        input_hint = _("Access token"),
        text_type = "password",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Help"), callback = function()
                UIManager:close(dialog)
                self:showTokenHelp(on_done)
            end },
            { text = _("Log in"), is_enter_default = true, callback = function()
                local token = readToken(dialog:getInputText())
                if not token then return self:notify(_("That does not look like a token.")) end
                UIManager:close(dialog)
                self:logIn(token, on_done)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Kindleino:logOut()
    self:vault():clear()
    self.settings:delSetting("login")
    self.settings:flush()
    self:getClient()
    self:notify(_("Logged out. The token still works until you cancel it on Twitch."))
end

function Kindleino:askPassphrase(title, note, ok, callback, other)
    local dialog
    local buttons = { { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end } }
    if other then
        table.insert(buttons, { text = other.text, callback = function() UIManager:close(dialog); other.run() end })
    end
    table.insert(buttons, { text = ok, is_enter_default = true, callback = function()
        local value = dialog:getInputText()
        UIManager:close(dialog)
        callback(value)
    end })
    dialog = InputDialog:new{
        title = title, description = note, input = "", text_type = "password",
        buttons = { buttons },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Kindleino:askUnlock(on_done, read_only)
    self:askPassphrase(_("Unlock your login"), _("Enter the passphrase that protects your token."), _("Unlock"),
        function(value)
            if not self:vault():unlock(value) then
                self:notify(_("Wrong passphrase."))
                return
            end
            self:getClient()
            if on_done then on_done() end
        end,
        read_only and { text = _("Read only"), run = read_only })
end

function Kindleino:setPassphrase(on_done)
    local min = self:vault().MIN_PASSPHRASE
    self:askPassphrase(_("New passphrase"),
        T(_("At least %1 characters. It is not saved anywhere. If you forget it, log out and make a new token."), min),
        _("Next"), function(first)
            if #first < min then return self:notify(T(_("Use at least %1 characters."), min)) end
            self:askPassphrase(_("Type it again"), nil, _("Lock"), function(second)
                if second ~= first then return self:notify(_("The two did not match.")) end
                if not self:vault():lock(first) then return self:notify(_("Could not lock the token.")) end
                if on_done then on_done() end
                self:notify(_("Locked. You will be asked for the passphrase once after KOReader restarts."))
            end)
        end)
end

function Kindleino:toggleLock(on_done)
    local vault = self:vault()
    if vault:mode() ~= "pass" then return self:setPassphrase(on_done) end
    local function off()
        vault:removeLock()
        if on_done then on_done() end
    end
    if vault:locked() then return self:askUnlock(off) end
    off()
end

function Kindleino:accountMenu()
    local client = self:getClient()
    local function loggedIn() self:getClient(); return self:vault():mode() ~= nil end
    local function refresh(menu)
        return function() if menu then menu:updateItems() end end
    end
    local items = {
        { text_func = function()
              local c = self:getClient()
              if self:vault():locked() then return _("Login is locked") end
              if c.token and c.login then return T(_("Logged in as %1"), c.login) end
              if c.token then return _("Token found, checked when chat opens") end
              return _("Not logged in (reading only)")
          end,
          enabled_func = function() return false end, separator = true },
        { text_func = function() return loggedIn() and _("Replace token") or _("Log in with token") end,
          keep_menu_open = true,
          callback = function(menu) self:editAccount(refresh(menu)) end },
        { text = _("How to get a token"), keep_menu_open = true,
          callback = function(menu) self:showTokenHelp(refresh(menu)) end },
        { text = _("Lock token with a passphrase"), keep_menu_open = true, enabled_func = loggedIn,
          checked_func = function() return self:vault():mode() == "pass" end,
          callback = function(menu) self:toggleLock(refresh(menu)) end },
        { text = _("Unlock now"), keep_menu_open = true,
          enabled_func = function() return self:vault():locked() end,
          callback = function(menu) self:askUnlock(refresh(menu)) end },
        { text = _("Log out"), keep_menu_open = true, enabled_func = loggedIn,
          callback = function(menu) self:logOut(); refresh(menu)() end },
    }
    -- only worth showing on devices without a certificate file
    if not client.ca_file or client.allow_unverified then
        table.insert(items, { text = _("Allow login without certificate check (unsafe)"),
            checked_func = function() return self.settings:isTrue("allow_unverified") end,
            callback = function() self.settings:toggle("allow_unverified"); self.settings:flush() end })
    end
    return items
end

function Kindleino:addToMainMenu(menu_items)
    local function toggle(label, key)
        return { text = label,
            checked_func = function() return self.settings:nilOrTrue(key) end,
            callback = function() self.settings:flipNilOrTrue(key); self.settings:flush() end }
    end
    -- Settings for how chat looks live in the chat window, under the menu button.
    menu_items.kindleino = {
        text = _("Kindleino"),
        sorting_hint = "tools", -- in the Tools tab itself, after "More tools"
        sub_item_table = {
            { text = _("Open chat"), callback = function() self:open() end, separator = true },
            { text = _("Account"), sub_item_table_func = function() return self:accountMenu() end },
            { text = _("Typing"), sub_item_table = {
                toggle(_("Autocorrect common typos"), "autocorrect"),
                toggle(_("Word completion"), "word_completion"),
                toggle(_("Emote and name suggestions"), "suggestions"),
            } },
        },
    }
end

return Kindleino
