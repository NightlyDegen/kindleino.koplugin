-- Typo correction and completion matching. No KOReader dependencies.
local Suggest = {}

local MAP = {}
for wrong, right in ([[teh=the hte=the adn=and wiht=with wihtout=without jsut=just juts=just
coudl=could woudl=would shoudl=should shoud=should wnat=want recieve=receive recieving=receiving
becuase=because becasue=because beacuse=because becuse=because definately=definitely
seperate=separate thier=their wierd=weird beleive=believe freind=friend happend=happened
probaly=probably probally=probably probablly=probably thsi=this thn=then haev=have knwo=know
alwasy=always alwyas=always baiscally=basically basicaly=basically diffrent=different
enviroment=environment occured=occurred tommorow=tomorrow tomorow=tomorrow goverment=government
neccessary=necessary necesary=necessary immediatly=immediately unfortunatly=unfortunately
reccomend=recommend remeber=remember suprise=surprise
dont=don't cant=can't didnt=didn't doesnt=doesn't isnt=isn't wasnt=wasn't arent=aren't
havent=haven't hasnt=hasn't couldnt=couldn't wouldnt=wouldn't shouldnt=shouldn't
youre=you're theyre=they're thats=that's whats=what's im=I'm ive=I've i=I]]):gmatch("(%a+)=([%a']+)") do
    MAP[wrong] = right
end

-- "Teh," -> "The,". Returns nil if there is nothing to fix. `skip` holds words to leave alone.
function Suggest.fixWord(token, skip)
    local word, tail = token:match("^(%a+)([%.,!%?]*)$")
    if not word or (skip and skip[word]) then return nil end
    local fixed = MAP[word:lower()]
    if not fixed then return nil end
    if #word > 1 and word:match("^%u+$") then
        fixed = fixed:upper()
    elseif word:match("^%u") then
        fixed = fixed:sub(1, 1):upper() .. fixed:sub(2)
    end
    if fixed == word then return nil end
    return fixed .. tail, word
end

-- Fix the word just finished by typing a space. `before` is the text up to the cursor.
-- Returns the new text, the original word and its replacement.
function Suggest.fixBeforeSpace(before, skip)
    local head, token = before:match("^(.-)(%S+) $")
    if not token or (head:match("^/") and not head:match("^/me ")) then return nil end
    local fixed, word = Suggest.fixWord(token, skip)
    if not fixed then return nil end
    return head .. fixed .. " ", word, (fixed:gsub("[%.,!%?]+$", ""))
end

-- Lower score sorts first: recently used, then often seen in chat, then shorter names.
local function rank(name, sources)
    for i, recent in ipairs(sources.recent or {}) do
        if recent == name then return i end
    end
    local seen = sources.seen and sources.seen[name]
    if seen then return 1000 - math.min(seen, 500) end
    return 2000 + #name
end

local function best(names, sources, query, anywhere, max)
    local found, used = {}, {}
    for __, name in ipairs(names) do
        local at = not used[name] and name:lower():find(query, 1, true)
        if at and (at == 1 or anywhere) then
            used[name] = true
            -- prefix matches always beat matches in the middle of a name
            table.insert(found, { name = name, score = rank(name, sources) + (at == 1 and 0 or 10000) })
        end
    end
    table.sort(found, function(a, b)
        if a.score ~= b.score then return a.score < b.score end
        return a.name < b.name
    end)
    local out = {}
    for i = 1, math.min(max, #found) do out[i] = found[i].name end
    return out
end

-- sources = { emotes = {names}, seen = {name=count}, recent = {names}, users = {names},
--             words = function(partial, max) }
-- Returns a list of { label, insert, partial }: replace `partial` at the end of `before` with `insert`.
function Suggest.complete(before, sources, max)
    local partial = before:match("(%S*)$")
    local out = {}
    local mention = partial:match("^@([%w_]*)$")
    if mention then
        for __, name in ipairs(best(sources.users or {}, {}, mention:lower(), false, max)) do
            table.insert(out, { label = "@" .. name, insert = "@" .. name .. " ", partial = partial })
        end
        return out
    end
    local names = {}
    for __, list in ipairs({ sources.recent or {}, sources.emotes or {} }) do
        for __, name in ipairs(list) do table.insert(names, name) end
    end
    for name in pairs(sources.seen or {}) do table.insert(names, name) end

    local matches
    if partial == "" then
        matches = {}
        for i = 1, math.min(max, #(sources.recent or {})) do matches[i] = sources.recent[i] end
    elseif partial:match("^:.") then -- ":kek" searches anywhere in the name
        matches = best(names, sources, partial:sub(2):lower(), true, max)
    elseif #partial >= 2 then -- without a colon, only the start of a name matches; case is ignored
        matches = best(names, sources, partial:lower(), false, max)
    else
        matches = {}
    end
    -- Emotes get at most all places but one, which is kept for spelling suggestions.
    local words = sources.words and sources.words(partial, max) or {}
    local emotes = math.min(#matches, max - 1) -- the last place is always for a word
    local taken = {}
    for i = 1, emotes do
        local name = matches[i]
        taken[name:lower()] = true
        -- the colon only marks it as an emote; the plain name is what gets typed
        table.insert(out, { label = ":" .. name, insert = name .. " ", partial = partial, emote = true })
    end
    for __, word in ipairs(words) do
        if #out >= max then break end
        if not taken[word:lower()] then
            table.insert(out, { label = word, insert = word .. " ", partial = partial })
        end
    end
    return out
end

return Suggest
