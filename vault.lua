-- Keeps the login token encrypted on disk.
--
-- Two modes:
--   "device"  the key is a random file next to the settings. The token cannot be
--             read by opening the settings file, but someone who copies the
--             whole device or both files can recover it.
--   "pass"    the key comes from a passphrase that is never stored. It has to be
--             typed once each time KOReader starts.
--
-- Encryption is HMAC-SHA256 in counter mode with a separate HMAC tag, using the
-- SHA-256 that ships with KOReader. Passphrases are stretched with PBKDF2.

local Vault = {}
Vault.__index = Vault

Vault.MIN_PASSPHRASE = 8
Vault.ITERATIONS = 20000 -- kept modest so unlocking is bearable on an e-reader

-- o = { settings, sha, key_file, token_file, settings_file, cache, random }
-- `cache` is a table that lives as long as KOReader runs.
function Vault.new(o)
    o.cache = o.cache or {}
    o.random = o.random or function(n)
        local f = io.open("/dev/urandom", "rb")
        if not f then return nil end
        local bytes = f:read(n)
        f:close()
        if bytes and #bytes == n then return bytes end
    end
    return setmetatable(o, Vault)
end

function Vault:mac(key, message)
    return self.sha.hex_to_bin(self.sha.hmac(self.sha.sha256, key, message))
end

-- LuaJIT has a fast xor; the loop is for plain Lua
local has_bit, bit = pcall(require, "bit")
local xorByte = has_bit and bit.bxor or function(a, b)
    local result, place = 0, 1
    while a > 0 or b > 0 do
        if a % 2 ~= b % 2 then result = result + place end
        a, b, place = math.floor(a / 2), math.floor(b / 2), place * 2
    end
    return result
end

local function xorString(a, b)
    local out = {}
    for i = 1, #a do out[i] = string.char(xorByte(a:byte(i), b:byte(i))) end
    return table.concat(out)
end

-- PBKDF2-HMAC-SHA256, one block
function Vault:derive(secret, salt, iterations)
    local u = self:mac(secret, salt .. "\0\0\0\1")
    local key = u
    for _ = 2, iterations do
        u = self:mac(secret, u)
        key = xorString(key, u)
    end
    return key
end

function Vault:crypt(key, nonce, data)
    local enc, out = self:mac(key, "encrypt"), {}
    for block = 0, math.floor((#data - 1) / 32) do
        local chunk = data:sub(block * 32 + 1, block * 32 + 32)
        out[#out + 1] = xorString(chunk, self:mac(enc, nonce .. tostring(block)))
    end
    return table.concat(out)
end

function Vault:tag(key, iterations, salt, nonce, data)
    return self.sha.bin_to_hex(self:mac(self:mac(key, "check"), iterations .. salt .. nonce .. data))
end

function Vault:seal(text, secret, iterations)
    local salt, nonce = self.random(16), self.random(16)
    if not (salt and nonce) then return nil end
    local key = self:derive(secret, salt, iterations)
    local data = self:crypt(key, nonce, text)
    local hex = self.sha.bin_to_hex
    return table.concat({ "1", iterations, hex(salt), hex(nonce), hex(data),
        self:tag(key, iterations, salt, nonce, data) }, ":")
end

-- nil if the secret is wrong or the text was altered
function Vault:unseal(sealed, secret)
    local iterations, salt, nonce, data, tag =
        tostring(sealed):match("^1:(%d+):(%x+):(%x+):(%x+):(%x+)$")
    if not iterations then return nil end
    iterations = tonumber(iterations)
    local bin = self.sha.hex_to_bin
    salt, nonce, data = bin(salt), bin(nonce), bin(data)
    local key = self:derive(secret, salt, iterations)
    if self:tag(key, iterations, salt, nonce, data) ~= tag then return nil end
    return self:crypt(key, nonce, data)
end

function Vault:deviceKey(create)
    local f = io.open(self.key_file, "rb")
    if f then
        local key = f:read("*a")
        f:close()
        if key and #key >= 32 then return key end
    end
    if not create then return nil end
    local key = self.random(32)
    f = key and io.open(self.key_file, "wb")
    if not f then return nil end
    f:write(key)
    f:close()
    return key
end

function Vault:flush()
    self.settings:flush()
    -- KOReader keeps the previous version as a backup, which may hold an old token
    if self.settings_file then os.remove(self.settings_file .. ".old") end
end

function Vault:mode()
    local saved = self.settings:readSetting("secret")
    return saved and saved.mode
end

function Vault:locked()
    return self:mode() == "pass" and not self.cache.token
end

-- Saves a token. Keeps the passphrase lock if it is already unlocked.
function Vault:store(token)
    local mode, sealed = "device", nil
    if self:mode() == "pass" and self.cache.passphrase then
        mode, sealed = "pass", self:seal(token, self.cache.passphrase, self.ITERATIONS)
    else
        local key = self:deviceKey(true)
        sealed = key and self:seal(token, key, 1)
    end
    if not sealed then return false end
    self.settings:saveSetting("secret", { mode = mode, data = sealed })
    self.settings:delSetting("token") -- plain text from older versions
    self.cache.token = token
    if mode == "device" then self.cache.passphrase = nil end
    self:flush()
    return true
end

-- The token, or nil when there is none or it is still locked.
function Vault:token()
    if self.cache.token then return self.cache.token end
    local saved = self.settings:readSetting("secret")
    if not saved or saved.mode ~= "device" then return nil end
    local key = self:deviceKey()
    self.cache.token = key and self:unseal(saved.data, key) or nil
    return self.cache.token
end

function Vault:unlock(passphrase)
    local saved = self.settings:readSetting("secret")
    local token = saved and saved.mode == "pass" and self:unseal(saved.data, passphrase)
    if not token then return false end
    self.cache.token, self.cache.passphrase = token, passphrase
    return true
end

function Vault:lock(passphrase)
    local token = self:token()
    if not token or #passphrase < self.MIN_PASSPHRASE then return false end
    local sealed = self:seal(token, passphrase, self.ITERATIONS)
    if not sealed then return false end
    self.settings:saveSetting("secret", { mode = "pass", data = sealed })
    self.cache.passphrase = passphrase
    os.remove(self.key_file)
    self:flush()
    return true
end

function Vault:removeLock()
    local token = self.cache.token
    if not token then return false end
    self.cache.passphrase = nil
    self.settings:delSetting("secret")
    return self:store(token)
end

function Vault:clear()
    self.cache.token, self.cache.passphrase = nil, nil
    self.settings:delSetting("secret")
    self.settings:delSetting("token")
    os.remove(self.key_file)
    os.remove(self.token_file)
    self:flush()
end

-- Encrypts a token left in plain text: from twitch_token.txt or an older version.
function Vault:migrate(clean)
    local f = io.open(self.token_file, "r")
    if f then
        local token = clean(f:read("*a"))
        f:close()
        if token and self:store(token) then os.remove(self.token_file) end
    end
    local plain = self.settings:readSetting("token")
    -- if it cannot be encrypted, still use it for this session
    if plain and not self:store(plain) then self.cache.token = plain end
end

return Vault
