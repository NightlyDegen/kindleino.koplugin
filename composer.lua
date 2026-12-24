-- The message box: a row of suggestions above the input, updated while typing.
local InputDialog = require("ui/widget/inputdialog")
local UIManager = require("ui/uimanager")
local util = require("util")
local Suggest = require("kindlerino_suggest")
local _ = require("gettext")

local SLOTS = 3
local kept = {} -- words the user restored after a correction

local Composer = {}

-- opts: title, text, autocorrect, sources(), on_send(text), on_emotes(text), on_used(name)
function Composer.show(opts)
    local dialog, chips, undo, previous, closed = nil, {}, nil, opts.text or "", false
    local refresh, update

    local function input() return dialog._input_widget end
    local function split()
        local chars, cursor = input().charlist, input().charpos
        return table.concat(chars, "", 1, cursor - 1), table.concat(chars, "", cursor)
    end
    -- Replace the text, leaving the cursor after `before`.
    local function put(before, after)
        previous = before .. after
        input().charpos = #util.splitToChars(before) + 1
        input():setText(previous, true)
    end

    refresh = function()
        if closed then return end
        local before = split()
        local list = {}
        if undo then list[1] = { label = "↶ " .. undo.word, undo = true } end
        for __, item in ipairs(Suggest.complete(before, opts.sources(), SLOTS - #list)) do
            table.insert(list, item)
        end
        local changed = false
        for i = 1, SLOTS do
            local button = dialog.button_table:getButtonById("chip" .. i)
            local label = list[i] and list[i].label or " "
            chips[i] = list[i]
            if button and button.text ~= label then
                button:setText(label, button.width)
                button:enableDisable(list[i] ~= nil)
                changed = true
            end
        end
        if changed then
            UIManager:setDirty(dialog, function() return "ui", dialog.dialog_frame.dimen end)
        end
    end

    -- Wait for a short pause in typing so e-ink is not redrawn on every key.
    update = function()
        UIManager:unschedule(refresh)
        UIManager:scheduleIn(0.3, refresh)
    end

    local function autocorrect()
        if closed then return end
        local before, after = split()
        local fixed, word, replacement = Suggest.fixBeforeSpace(before, kept)
        if not fixed then return end
        undo = { word = word, replacement = replacement }
        put(fixed, after)
        update()
    end

    local function edited()
        if not dialog or closed then return end
        local text = input():getText()
        if text == previous then return end
        local typed_space = opts.autocorrect
            and #util.splitToChars(text) == #util.splitToChars(previous) + 1
            and input().charlist[input().charpos - 1] == " "
        previous = text
        if typed_space then
            undo = nil
            UIManager:nextTick(autocorrect)
        end
        update()
    end

    local function tap(i)
        local item = chips[i]
        if not item then return end
        local before, after = split()
        if item.undo then
            -- swap the last occurrence of the correction back
            local start
            local from = 1
            while true do
                local at = before:find(undo.replacement, from, true)
                if not at then break end
                start, from = at, at + 1
            end
            if start then
                before = before:sub(1, start - 1) .. undo.word .. before:sub(start + #undo.replacement)
                kept[undo.word] = true
                put(before, after)
            end
            undo = nil
        else
            put(before:sub(1, #before - #item.partial) .. item.insert, after)
            if item.emote then opts.on_used((item.insert:gsub(" $", ""))) end
        end
        refresh()
    end

    local chip_row = {}
    for i = 1, SLOTS do
        chip_row[i] = { id = "chip" .. i, text = " ", callback = function() tap(i) end }
    end
    local function close()
        closed = true
        UIManager:unschedule(refresh)
        UIManager:close(dialog)
    end
    dialog = InputDialog:new{
        title = opts.title,
        input = opts.text or "",
        edited_callback = edited,
        buttons = {
            chip_row,
            {
                { text = _("Cancel"), id = "close", callback = close },
                { text = _("Emotes"), callback = function()
                    local text = dialog:getInputText()
                    close()
                    opts.on_emotes(text)
                end },
                { text = _("Send"), is_enter_default = true, callback = function()
                    local text = dialog:getInputText()
                    close()
                    -- the last word has no space after it yet
                    if opts.autocorrect and not (text:match("^/") and not text:match("^/me ")) then
                        local head, token = text:match("^(.-)(%S+)%s*$")
                        local fixed = token and Suggest.fixWord(token, kept)
                        if fixed then text = head .. fixed end
                    end
                    opts.on_send(text)
                end },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
    refresh()
    return dialog
end

return Composer
