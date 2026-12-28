local Color = require("termbox.color")
local Markdown = require("termbox.markdown")
local Text = require("termbox.text")

local TextBox = {}

function TextBox.__index(self, key)
    if key == "text" then
        local chunks = rawget(self, "_text_chunks")

        if chunks then
            local joined = table.concat(chunks, "\n")
            rawset(self, "_text", joined)
            rawset(self, "_text_chunks", nil)
            return joined
        end

        return rawget(self, "_text")
    end

    return TextBox[key]
end

function TextBox.__newindex(self, key, value)
    if key == "text" then
        rawset(self, "_text", value)
        rawset(self, "_text_chunks", nil)
        rawset(self, "source_dirty", true)
        return
    end

    rawset(self, key, value)
end

local default_markdown_theme = {
    normal = {},
    emphasis = {
        fg = Color.rgb(116, 192, 252),
        italic = true,
    },
    strong = {
        fg = Color.rgb(255, 214, 102),
        bold = true,
    },
    strong_emphasis = {
        fg = Color.rgb(255, 214, 102),
        bold = true,
        italic = true,
    },
    heading = {
        [1] = { fg = Color.rgb(255, 214, 102), bold = true },
        [2] = { fg = Color.rgb(116, 192, 252), bold = true },
        [3] = { fg = Color.rgb(105, 219, 124), bold = true },
        [4] = { fg = Color.rgb(218, 119, 242), bold = true },
    },
}

local function merge_style(base, overlay)
    local result = {}

    for key, value in pairs(base or {}) do
        result[key] = value
    end

    for key, value in pairs(overlay or {}) do
        result[key] = value
    end

    return result
end

local function check_style(style, name)
    if style ~= nil and type(style) ~= "table" then
        error(name .. " must be a table", 4)
    end

    return style
end

local function markdown_theme(override)
    if override ~= nil and type(override) ~= "table" then
        error("markdown_theme must be a table", 3)
    end

    override = override or {}
    local override_heading = override.heading

    if override_heading ~= nil and type(override_heading) ~= "table" then
        error("markdown_theme.heading must be a table", 3)
    end

    local theme = {
        normal = merge_style(
            default_markdown_theme.normal,
            check_style(override.normal, "markdown_theme.normal")
        ),
        emphasis = merge_style(
            default_markdown_theme.emphasis,
            check_style(override.emphasis, "markdown_theme.emphasis")
        ),
        strong = merge_style(
            default_markdown_theme.strong,
            check_style(override.strong, "markdown_theme.strong")
        ),
        strong_emphasis = merge_style(
            default_markdown_theme.strong_emphasis,
            check_style(
                override.strong_emphasis,
                "markdown_theme.strong_emphasis"
            )
        ),
        heading = {},
    }

    for level = 1, 4 do
        theme.heading[level] = merge_style(
            default_markdown_theme.heading[level],
            check_style(
                override_heading and override_heading[level],
                "markdown_theme.heading[" .. level .. "]"
            )
        )
    end

    return theme
end

local function split_lines(value, result)
    for line in (value .. "\n"):gmatch("(.-)\n") do
        result[#result + 1] = line
    end

    return result
end

function TextBox.new(opts)
    opts = opts or {}
    local follow_tail = opts.follow_tail == true
    local format = opts.format == nil and "plain" or opts.format
    local wrap = opts.wrap == nil and "word" or opts.wrap

    if format ~= "plain" and format ~= "markdown" then
        error("TextBox format must be plain or markdown", 2)
    end

    if wrap ~= "word" and wrap ~= "char" then
        error("TextBox wrap must be word or char", 2)
    end

    return setmetatable({
        _text = opts.text or "",
        _text_chunks = nil,
        source_dirty = true,
        scroll = 0,
        scroll_step = opts.scroll_step or 3,
        max_scroll = 0,
        follow_tail = follow_tail,
        at_tail = follow_tail,
        format = format,
        wrap = wrap,
        tab_width = opts.tab_width or 4,
        markdown_theme = markdown_theme(opts.markdown_theme),
        paragraphs = nil,
        parsed_lines = nil,
        layout_width = nil,
        layout_lines = nil,
        layout_count = 0,
    }, TextBox)
end

-- Rebuild the per-paragraph caches from self.text. Also runs when an
-- application assigns self.text directly instead of sending set_text.
function TextBox:reset_source()
    local full = self.text
    self.source_dirty = false
    self.paragraphs = split_lines(Text.sanitize(full, self.tab_width), {})
    self.parsed_lines = self.format == "markdown" and {} or nil
    self.layout_width = nil
    self.layout_lines = nil
    self.layout_count = 0
end

function TextBox:sync_source()
    if self.source_dirty then
        self:reset_source()
    end
end

function TextBox:parse_markdown()
    if self.format ~= "markdown" then
        return nil
    end

    self:sync_source()

    for index, paragraph in ipairs(self.paragraphs) do
        self.parsed_lines[index] = self.parsed_lines[index]
            or Markdown.parse_line(paragraph)
    end

    return self.parsed_lines
end

-- Visual lines for the given width. Wrapped paragraphs are cached, so after
-- an append only the new paragraphs are parsed and wrapped; a width change
-- re-wraps everything but reuses the parsed Markdown.
function TextBox:layout(width)
    self:sync_source()

    if self.layout_width ~= width or not self.layout_lines then
        self.layout_width = width
        self.layout_lines = {}
        self.layout_count = 0
    end

    local lines = self.layout_lines
    local markdown = self.format == "markdown"

    for index = self.layout_count + 1, #self.paragraphs do
        local paragraph = self.paragraphs[index]
        local wrapped

        if markdown then
            local parsed = self.parsed_lines[index] or Markdown.parse_line(paragraph)
            self.parsed_lines[index] = parsed
            wrapped = Markdown.wrap_line(parsed, width, self.wrap)
        else
            wrapped = Text.wrap(paragraph, width, self.wrap)
        end

        for _, visual_line in ipairs(wrapped) do
            lines[#lines + 1] = visual_line
        end
    end

    self.layout_count = #self.paragraphs
    return lines
end

TextBox.layout_markdown = TextBox.layout

-- Append text as new line(s) after the current content without re-parsing
-- or re-wrapping what is already laid out.
function TextBox:append(value)
    if type(value) ~= "string" then
        error("TextBox append expects a string", 2)
    end

    self:sync_source()

    local chunks = rawget(self, "_text_chunks")
    local current = rawget(self, "_text")

    if not chunks and current == "" then
        rawset(self, "_text", value)
        self:reset_source()
        return
    end

    if not chunks then
        chunks = { current }
        rawset(self, "_text_chunks", chunks)
        rawset(self, "_text", nil)
    end

    chunks[#chunks + 1] = value
    split_lines(Text.sanitize(value, self.tab_width), self.paragraphs)
end

function TextBox:update(msg)
    if msg.type == "mouse" then
        if msg.action == "wheel_up" then
            return self:update({
                type = "scroll",
                delta = -self.scroll_step,
            })
        end

        if msg.action == "wheel_down" then
            return self:update({
                type = "scroll",
                delta = self.scroll_step,
            })
        end

        return false
    end

    if msg.type == "scroll" then
        local delta = msg.delta or 0
        self.scroll = math.max(0, math.min(self.max_scroll, self.scroll + delta))

        if self.follow_tail then
            self.at_tail = self.scroll >= self.max_scroll
        end

        return true
    end

    if msg.type == "set_text" then
        self.text = msg.text or ""
        self:reset_source()

        if not self.follow_tail then
            self.scroll = 0
        end

        return true
    end

    if msg.type == "append" then
        self:append(msg.text or "")
        return true
    end

    return false
end

function TextBox:view(canvas, rect)
    canvas:box(rect, { fg = Color.white })

    local content_x = rect.x + 1
    local content_y = rect.y + 1
    local content_width = math.max(0, rect.width - 2)
    local content_height = math.max(0, rect.height - 2)
    local lines = self:layout(content_width)

    self.max_scroll = math.max(0, #lines - content_height)

    if self.follow_tail and self.at_tail then
        self.scroll = self.max_scroll
    else
        self.scroll = math.max(0, math.min(self.scroll, self.max_scroll))
    end

    if self.follow_tail and self.scroll >= self.max_scroll then
        self.at_tail = true
    end

    for i = 1, content_height do
        local line = lines[self.scroll + i]

        if line then
            if self.format == "markdown" then
                local x = content_x
                local used_width = 0

                for _, segment in ipairs(line.segments) do
                    local style = self:markdown_style(line.heading, segment.role)
                    local drawn_width = canvas:text(
                        x,
                        content_y + i - 1,
                        segment.text,
                        style,
                        content_width - used_width
                    )
                    x = x + drawn_width
                    used_width = used_width + drawn_width
                end
            else
                canvas:text(content_x, content_y + i - 1, line, {}, content_width)
            end
        end
    end
end

function TextBox:markdown_style(heading, role)
    local theme = self.markdown_theme
    local style = theme.normal

    if role ~= "normal" then
        style = merge_style(style, theme[role])
    end

    if heading then
        style = merge_style(style, theme.heading[heading])
    end

    return style
end

return TextBox
