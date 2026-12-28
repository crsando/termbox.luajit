local Color = require("termbox.color")
local Text = require("termbox.text")
local Canvas = {}
Canvas.__index = Canvas

local borders = {
    ascii = {
        top_left = "+",
        top_right = "+",
        bottom_left = "+",
        bottom_right = "+",
        horizontal = "-",
        vertical = "|",
    },
    single = {
        top_left = "┌",
        top_right = "┐",
        bottom_left = "└",
        bottom_right = "┘",
        horizontal = "─",
        vertical = "│",
    },
    rounded = {
        top_left = "╭",
        top_right = "╮",
        bottom_left = "╰",
        bottom_right = "╯",
        horizontal = "─",
        vertical = "│",
    },
    double = {
        top_left = "╔",
        top_right = "╗",
        bottom_left = "╚",
        bottom_right = "╝",
        horizontal = "═",
        vertical = "║",
    },
}

local function clear_cell(cell)
    cell.ch = " "
    cell.fg = Color.default
    cell.bg = Color.default
    cell.bold = nil
    cell.italic = nil
    cell.width = nil
    cell.continuation = nil
    cell.owner_x = nil
end

local function write_cell(cell, ch, fg, bg, bold, italic, width, continuation, owner_x)
    cell.ch = ch
    cell.fg = fg
    cell.bg = bg
    cell.bold = bold
    cell.italic = italic
    cell.width = width
    cell.continuation = continuation
    cell.owner_x = owner_x
end

local function new_blank_cell()
    return {
        ch = " ",
        fg = Color.default,
        bg = Color.default,
    }
end

function Canvas.new(width, height)
    local cells = {}

    for y = 0, height - 1 do
        cells[y] = {}

        for x = 0, width - 1 do
            cells[y][x] = new_blank_cell()
        end
    end

    return setmetatable({
        width = width,
        height = height,
        cells = cells,
        cursor = nil,
    }, Canvas)
end

-- Blank every cell in place so the canvas can be drawn again without
-- allocating a new one (Runtime reuses its canvas while the size is unchanged).
function Canvas:reset()
    for y = 0, self.height - 1 do
        local row = self.cells[y]

        for x = 0, self.width - 1 do
            clear_cell(row[x])
        end
    end

    self.cursor = nil
    return self
end

function Canvas:clear_span(x, y)
    local row = self.cells[y]
    local cell = row[x]
    local start_x = cell.owner_x or x
    local width = row[start_x].width or 1

    for cell_x = start_x, math.min(self.width - 1, start_x + width - 1) do
        clear_cell(row[cell_x])
    end
end

function Canvas:set(x, y, ch, style)
    if x < 0 or y < 0 or x >= self.width or y >= self.height then
        return false
    end

    if ch == "" then
        ch = " "
    end

    local characters = Text.characters(ch)

    if #characters ~= 1 then
        error("Canvas:set expects exactly one UTF-8 codepoint", 2)
    end

    local width = characters[1].width

    if x + width > self.width then
        self:clear_span(x, y)
        return false
    end

    self:clear_span(x, y)

    for offset = 1, width - 1 do
        self:clear_span(x + offset, y)
    end

    style = style or {}
    local fg, bg = Color.normalize(style.fg), Color.normalize(style.bg)
    local bold, italic = style.bold, style.italic
    local row = self.cells[y]

    write_cell(row[x], ch, fg, bg, bold, italic, width, nil, nil)

    for offset = 1, width - 1 do
        write_cell(row[x + offset], " ", fg, bg, bold, italic, nil, true, x)
    end

    return true
end

-- Printable ASCII only: one byte = one column, no UTF-8 decoding needed.
local function plain_ascii(text)
    return type(text) == "string" and not text:find("[^\32-\126]")
end

-- Fast path of Canvas:text for plain ASCII: same result, but the cells are
-- written in place and the style is normalized once per call.
function Canvas:ascii_text(x, y, text, style, max_width)
    local limit = #text

    if max_width and max_width < limit then
        limit = math.max(0, max_width)
    end

    if self.width - x < limit then
        limit = math.max(0, self.width - x)
    end

    if y < 0 or y >= self.height then
        return limit
    end

    style = style or {}
    local fg, bg = Color.normalize(style.fg), Color.normalize(style.bg)
    local bold, italic = style.bold, style.italic
    local row = self.cells[y]

    for i = 1, limit do
        local column = x + i - 1

        if column >= 0 then
            local cell = row[column]

            if cell.continuation or (cell.width and cell.width > 1) then
                self:clear_span(column, y)
            end

            write_cell(cell, text:sub(i, i), fg, bg, bold, italic, 1, nil, nil)
        end
    end

    return limit
end

function Canvas:text(x, y, text, style, max_width)
    if plain_ascii(text) then
        return self:ascii_text(x, y, text, style, max_width)
    end

    local column = x
    local drawn_width = 0

    for _, character in ipairs(Text.characters(text)) do
        if Text.is_control(character.codepoint) or character.codepoint == 0x0a then
            goto continue
        end

        if (max_width and drawn_width + character.width > max_width)
            or column + character.width > self.width
        then
            break
        end

        if column >= 0 then
            self:set(column, y, character.text, style)
        end

        column = column + character.width
        drawn_width = drawn_width + character.width
        ::continue::
    end

    return drawn_width
end

function Canvas:fill(rect, style)
    local x0 = math.max(0, rect.x)
    local y0 = math.max(0, rect.y)
    local x1 = math.min(self.width - 1, rect.x + rect.width - 1)
    local y1 = math.min(self.height - 1, rect.y + rect.height - 1)

    if x0 > x1 or y0 > y1 then
        return
    end

    style = style or {}
    local fg, bg = Color.normalize(style.fg), Color.normalize(style.bg)
    local bold, italic = style.bold, style.italic

    for y = y0, y1 do
        local row = self.cells[y]

        for x = x0, x1 do
            local cell = row[x]

            if cell.continuation or (cell.width and cell.width > 1) then
                self:clear_span(x, y)
            end

            write_cell(cell, " ", fg, bg, bold, italic, 1, nil, nil)
        end
    end
end

function Canvas:box(rect, style)
    if rect.width < 2 or rect.height < 2 then
        return
    end

    style = style or {}
    local border = style.border or "single"

    if type(border) == "string" then
        border = borders[border]
    end

    if not border then
        error("unknown border style", 2)
    end

    self:set(rect.x, rect.y, border.top_left, style)
    self:set(rect.x + rect.width - 1, rect.y, border.top_right, style)
    self:set(rect.x, rect.y + rect.height - 1, border.bottom_left, style)
    self:set(
        rect.x + rect.width - 1,
        rect.y + rect.height - 1,
        border.bottom_right,
        style
    )

    for x = rect.x + 1, rect.x + rect.width - 2 do
        self:set(x, rect.y, border.horizontal, style)
        self:set(x, rect.y + rect.height - 1, border.horizontal, style)
    end

    for y = rect.y + 1, rect.y + rect.height - 2 do
        self:set(rect.x, y, border.vertical, style)
        self:set(rect.x + rect.width - 1, y, border.vertical, style)
    end
end

-- Text of row y; the continuation cells of wide characters are skipped, so
-- the result reads like the terminal shows it. Handy for tests.
function Canvas:row_text(y)
    local row = self.cells[y]
    local out = {}

    if not row then
        return nil
    end

    for x = 0, self.width - 1 do
        local cell = row[x]

        if not cell.continuation then
            out[#out + 1] = cell.ch
        end
    end

    return table.concat(out)
end

function Canvas:to_text()
    local lines = {}

    for y = 0, self.height - 1 do
        lines[#lines + 1] = self:row_text(y)
    end

    return table.concat(lines, "\n")
end

function Canvas:cursor_at(x, y)
    self.cursor = { x = x, y = y }
end

return Canvas
