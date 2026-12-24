-- Word completion from the FrequencyWords English list (hermitdave/FrequencyWords,
-- built from OpenSubtitles, CC BY-SA 4.0). Lines are "word count", most frequent first.
local Words = {}

local index -- [first two letters] = words in frequency order

-- The list splits contractions ("don" + "'t"), so put the whole words back.
local FRAGMENTS = {
    don = "don't", didn = "didn't", doesn = "doesn't", isn = "isn't", wasn = "wasn't",
    weren = "weren't", aren = "aren't", haven = "haven't", hasn = "hasn't", hadn = "hadn't",
    couldn = "couldn't", wouldn = "wouldn't", shouldn = "shouldn't", ain = "ain't",
}
-- added alongside "don" so that they rank as the common words they are
local COMMON = { "i'm", "it's", "that's", "can't", "won't", "you're", "what's", "i'll", "i've" }

function Words.loaded()
    return index ~= nil
end

function Words.load(path)
    local file = io.open(path, "r")
    if not file then return false end
    local built, seen, count = {}, {}, 0
    local function add(word)
        if #word < 2 or seen[word] then return end
        seen[word] = true
        count = count + 1
        local key = word:sub(1, 2)
        built[key] = built[key] or {}
        table.insert(built[key], word)
    end
    for line in file:lines() do
        local word = line:match("^(%a[%a']*)")
        if word then
            word = word:lower()
            add(FRAGMENTS[word] or word)
            if word == "don" then
                for __, common in ipairs(COMMON) do add(common) end
            end
        end
    end
    file:close()
    if count == 0 then return false end
    index = built
    return true
end

-- Most frequent words starting with `partial`, matching its capitals.
function Words.complete(partial, max)
    local out = {}
    if not index or max < 1 or not partial:match("^%a[%a']+$") then return out end
    local prefix = partial:lower()
    local shout = partial:match("^[%u']+$")
    for __, word in ipairs(index[prefix:sub(1, 2)] or {}) do
        if word ~= prefix and word:sub(1, #prefix) == prefix then
            if shout then
                word = word:upper()
            elseif partial:match("^%u") or word:match("^i'") then
                word = word:sub(1, 1):upper() .. word:sub(2)
            end
            table.insert(out, word)
            if #out >= max then break end
        end
    end
    return out
end

return Words
