local Color = require("tui.color")
local Text = require("tui.text")

local PromptBox = {}
PromptBox.__index = PromptBox

local function is_prompt_space(character)
    return character.text == "\227\128\128" or character.text:match("^%s$") ~= nil
end

function PromptBox.new(opts)
    opts = opts or {}

    return setmetatable({
        prompt = opts.prompt or "> ",
        value = "",
        cursor = 0,
        scroll = 0,
        history = opts.history or {},
        history_index = nil,
        history_draft = nil,
        submitted = nil,
        last_input_width = nil,
    }, PromptBox)
end

function PromptBox:leave_history()
    self.history_index = nil
    self.history_draft = nil
end

function PromptBox:show_history(index)
    self.history_index = index
    self.value = self.history[index]
    self.cursor = Text.length(self.value)
    self.scroll = 0
end

function PromptBox:history_up()
    if #self.history == 0 then
        return
    end

    if not self.history_index then
        self.history_draft = self.value
        self:show_history(#self.history)
    elseif self.history_index > 1 then
        self:show_history(self.history_index - 1)
    end
end

function PromptBox:history_down()
    if not self.history_index then
        return
    end

    if self.history_index < #self.history then
        self:show_history(self.history_index + 1)
        return
    end

    self.value = self.history_draft or ""
    self.cursor = Text.length(self.value)
    self.scroll = 0
    self:leave_history()
end

-- Delete codepoints in [first, last) (0-based cursor positions) and leave
-- history browsing, so a recalled entry is copied rather than modified.
function PromptBox:delete_range(first, last)
    local length = Text.length(self.value)
    first = math.max(0, first)
    last = math.min(length, last)

    if first >= last then
        return
    end

    self:leave_history()
    self.value = Text.prefix(self.value, first) .. Text.suffix(self.value, last + 1)
    self.cursor = first
end

-- readline unix-word-rubout: skip whitespace left of the cursor, then the
-- run of non-whitespace before it.
function PromptBox:previous_word_start()
    local characters = Text.characters(self.value)
    local index = self.cursor

    while index > 0 and is_prompt_space(characters[index]) do
        index = index - 1
    end

    while index > 0 and not is_prompt_space(characters[index]) do
        index = index - 1
    end

    return index
end

function PromptBox:update(msg)
    if msg.type == "text" then
        self:leave_history()
        local text = Text.sanitize_line(msg.text)
        local inserted_length = Text.length(text)
        self.value = Text.prefix(self.value, self.cursor)
            .. text
            .. Text.suffix(self.value, self.cursor + 1)
        self.cursor = self.cursor + inserted_length
        return true
    end

    if msg.type ~= "key" then
        return false
    end

    if msg.code == "left" then
        self.cursor = math.max(0, self.cursor - 1)
    elseif msg.code == "right" then
        self.cursor = math.min(Text.length(self.value), self.cursor + 1)
    elseif msg.code == "up" then
        self:history_up()
    elseif msg.code == "down" then
        self:history_down()
    elseif msg.code == "ctrl-a" or msg.code == "home" then
        self.cursor = 0
    elseif msg.code == "ctrl-e" or msg.code == "end" then
        self.cursor = Text.length(self.value)
    elseif msg.code == "backspace" then
        self:delete_range(self.cursor - 1, self.cursor)
    elseif msg.code == "delete" then
        self:delete_range(self.cursor, self.cursor + 1)
    elseif msg.code == "ctrl-u" then
        self:delete_range(0, self.cursor)
    elseif msg.code == "ctrl-k" then
        self:delete_range(self.cursor, Text.length(self.value))
    elseif msg.code == "ctrl-w" then
        self:delete_range(self:previous_word_start(), self.cursor)
    elseif msg.code == "enter" then
        self.submitted = self.value

        if self.value ~= "" then
            table.insert(self.history, self.value)
        end

        local submitted = self.value
        self.value = ""
        self.cursor = 0
        self.scroll = 0
        self:leave_history()
        return submitted
    else
        return false
    end

    return true
end

function PromptBox:ensure_cursor_visible(input_width)
    local previous_input_width = self.last_input_width
    self.last_input_width = input_width

    if input_width <= 0 then
        self.scroll = self.cursor
        return 0
    end

    if self.cursor < self.scroll then
        self.scroll = self.cursor
    end

    local characters = Text.characters(self.value)
    local cursor_width = 0

    for index = self.scroll + 1, self.cursor do
        cursor_width = cursor_width + characters[index].width
    end

    while self.scroll < self.cursor and cursor_width >= input_width do
        self.scroll = self.scroll + 1
        cursor_width = cursor_width - characters[self.scroll].width
    end

    if previous_input_width and input_width > previous_input_width then
        while self.scroll > 0 do
            local previous_width = characters[self.scroll].width

            if cursor_width + previous_width >= input_width then
                break
            end

            self.scroll = self.scroll - 1
            cursor_width = cursor_width + previous_width
        end
    end

    -- When the value shrinks (Backspace) or the cursor jumps left, do not
    -- leave blank columns on the right while text is hidden on the left:
    -- scroll back until the tail of the value, plus the end-of-line cursor
    -- cell (always reserved), fills the input area.
    local tail_width = 0

    for index = self.scroll + 1, #characters do
        tail_width = tail_width + characters[index].width
    end

    local end_cell = 1

    while self.scroll > 0 do
        local previous_width = characters[self.scroll].width

        if tail_width + previous_width + end_cell > input_width then
            break
        end

        self.scroll = self.scroll - 1
        tail_width = tail_width + previous_width
        cursor_width = cursor_width + previous_width
    end

    self.scroll = math.max(0, math.min(self.scroll, Text.length(self.value)))
    return cursor_width
end

function PromptBox:view(canvas, rect)
    local style = {
        fg = Color.rgb(168, 170, 166),
        bg = Color.rgb(30, 30, 30),
    }
    canvas:fill(rect, style)

    local content_x = rect.x + 1
    local content_y = rect.y + 1
    local content_width = math.max(0, rect.width - 2)
    local content_height = math.max(0, rect.height - 2)
    local visible_prompt, prompt_width = Text.take(self.prompt, 0, content_width)
    local input_width = math.max(0, content_width - prompt_width)

    local cursor_width = self:ensure_cursor_visible(input_width)

    if content_height > 0 and prompt_width > 0 then
        canvas:text(content_x, content_y, visible_prompt, style)
    end

    if content_height > 0 and input_width > 0 then
        local visible_value = Text.take(self.value, self.scroll, input_width)
        canvas:text(content_x + prompt_width, content_y, visible_value, style)
    end

    if content_width > 0 and content_height > 0 then
        canvas:cursor_at(
            math.min(
                content_x + prompt_width + cursor_width,
                content_x + content_width - 1
            ),
            content_y
        )
    end
end

return PromptBox
