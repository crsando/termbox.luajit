-- Table：按列定义渲染一组行，支持边框标题、表头、固定/弹性/可选列、
-- 垂直滚动和按格样式。组件本身没有时间状态：高亮、闪烁等由样式函数配合
-- Runtime 的 next_frame 完成（见 docs/embedding.md）。
--
--   local t = Table.new {
--       columns = {
--           { key = "sym", title = "合约", flex = 1, min = 6 },
--           { key = "last", title = "最新", width = 9, align = "right",
--             text = function (row) return fmt(row.last) end,
--             style = function (row) return { fg = ... } end },
--           { key = "bid", title = "买一", width = 9, align = "right", optional = true },
--       },
--       rows = list, title = " SHFE ", title_right = " 20 ",
--   }
--   t:set_rows(list); t:update(msg); t:view(canvas, rect)
local Text = require("termbox.text")

local Table = {}
Table.__index = Table

local aligns = { left = true, right = true, center = true }

local function is_non_negative_int(value)
    return type(value) == "number"
        and value >= 0
        and value ~= math.huge
        and value % 1 == 0
end

local function check_column(col, index)
    if type(col) ~= "table" then
        error("columns[" .. index .. "] must be a table", 4)
    end

    if col.width ~= nil and not is_non_negative_int(col.width) then
        error("columns[" .. index .. "].width must be a non-negative integer", 4)
    end

    if col.flex ~= nil and (type(col.flex) ~= "number" or not (col.flex > 0) or col.flex == math.huge) then
        error("columns[" .. index .. "].flex must be a positive number", 4)
    end

    if col.min ~= nil and not is_non_negative_int(col.min) then
        error("columns[" .. index .. "].min must be a non-negative integer", 4)
    end

    if col.width == nil and col.flex == nil then
        error("columns[" .. index .. "] needs width or flex", 4)
    end

    if col.width ~= nil and col.flex ~= nil then
        error("columns[" .. index .. "] cannot set both width and flex", 4)
    end

    if col.align ~= nil and not aligns[col.align] then
        error("columns[" .. index .. "].align must be left, right, or center", 4)
    end

    for _, name in ipairs({ "text", "style" }) do
        if col[name] ~= nil and type(col[name]) ~= "function" then
            error("columns[" .. index .. "]." .. name .. " must be a function", 4)
        end
    end
end

function Table.new(opts)
    opts = opts or {}

    if type(opts.columns) ~= "table" or #opts.columns == 0 then
        error("Table needs a non-empty columns list", 2)
    end

    for index, col in ipairs(opts.columns) do
        check_column(col, index)
    end

    if opts.row_style ~= nil and type(opts.row_style) ~= "function" then
        error("row_style must be a function", 2)
    end

    local padding = opts.padding == nil and 1 or opts.padding
    local gap = opts.gap == nil and 0 or opts.gap
    local wheel_step = opts.wheel_step == nil and 3 or opts.wheel_step

    if not is_non_negative_int(padding) then
        error("padding must be a non-negative integer", 2)
    end

    if not is_non_negative_int(gap) then
        error("gap must be a non-negative integer", 2)
    end

    if not is_non_negative_int(wheel_step) or wheel_step < 1 then
        error("wheel_step must be a positive integer", 2)
    end

    return setmetatable({
        columns = opts.columns,
        rows = opts.rows or {},
        title = opts.title,
        title_right = opts.title_right,
        border = opts.border == nil and "single" or opts.border,
        header = opts.header ~= false,
        padding = padding,
        gap = gap,
        style = opts.style or {},
        header_style = opts.header_style or {},
        border_style = opts.border_style or {},
        title_style = opts.title_style or {},
        row_style = opts.row_style,
        empty_text = opts.empty_text,
        empty_style = opts.empty_style,
        wheel_step = wheel_step,
        scroll = 0,
        visible_rows = nil, -- viewport height of the last view()
    }, Table)
end

function Table:set_rows(rows)
    self.rows = rows or {}
end

function Table:scroll_to(first)
    self.scroll = math.max(0, math.floor(first))
end

function Table:scroll_by(delta)
    self:scroll_to(self.scroll + delta)
end

-- Clamp after the row count or the viewport changed.
function Table:max_scroll()
    return math.max(0, #self.rows - (self.visible_rows or #self.rows))
end

-- Wheel messages, { type = "scroll", delta = n }, and pageup/pagedown keys.
function Table:update(msg)
    if msg.type == "mouse" then
        if msg.action == "wheel_up" then
            self:scroll_by(-self.wheel_step)
        elseif msg.action == "wheel_down" then
            self:scroll_by(self.wheel_step)
        end
    elseif msg.type == "scroll" then
        self:scroll_by(msg.delta or 0)
    elseif msg.type == "key" then
        if msg.code == "pageup" then
            local step = math.max(1, (self.visible_rows or 1) - 1)
            self:scroll_by(-step)
        elseif msg.code == "pagedown" then
            local step = math.max(1, (self.visible_rows or 1) - 1)
            self:scroll_by(step)
        end
    end

    self.scroll = math.min(self.scroll, self:max_scroll())
    return {}
end

-- Column widths for an inner width: fixed columns keep their width, flex
-- columns share the rest (never below min). Optional columns are dropped
-- from the right while the rest does not fit.
function Table:layout(inner_width)
    local active = {}

    for _, col in ipairs(self.columns) do
        active[#active + 1] = col
    end

    local function needed(list)
        local total = self.gap * math.max(0, #list - 1)

        for _, col in ipairs(list) do
            total = total + (col.width or col.min or 1)
        end

        return total
    end

    while needed(active) > inner_width do
        local dropped = false

        for i = #active, 1, -1 do
            if active[i].optional then
                table.remove(active, i)
                dropped = true
                break
            end
        end

        if not dropped then
            break
        end
    end

    local fixed = self.gap * math.max(0, #active - 1)
    local locked = {}
    local widths = {}

    for i, col in ipairs(active) do
        if col.width then
            widths[i] = col.width
            locked[i] = true
            fixed = fixed + col.width
        end
    end

    while true do
        local weight = 0
        local last_flex = nil

        for i, col in ipairs(active) do
            if not locked[i] then
                weight = weight + col.flex
                last_flex = i
            end
        end

        if not last_flex then
            break
        end

        local spare = math.max(0, inner_width - fixed)
        local given = 0

        for i, col in ipairs(active) do
            if not locked[i] then
                widths[i] = math.floor(spare * col.flex / weight)
                given = given + widths[i]
            end
        end

        -- rounding remainder goes to the last unlocked flex column
        widths[last_flex] = widths[last_flex] + spare - given

        local clamped = false

        for i, col in ipairs(active) do
            if not locked[i] and col.min and widths[i] < col.min then
                widths[i] = col.min
                locked[i] = true
                fixed = fixed + col.min
                clamped = true
            end
        end

        if not clamped then
            break
        end
    end

    return active, widths
end

local function fit(text, width, align)
    local shown, used = Text.take(Text.sanitize_line(text), 0, width)
    local pad = width - used

    if pad <= 0 then
        return shown
    end

    if align == "right" then
        return string.rep(" ", pad) .. shown
    elseif align == "center" then
        local left = math.floor(pad / 2)
        return string.rep(" ", left) .. shown .. string.rep(" ", pad - left)
    end

    return shown .. string.rep(" ", pad)
end

local function merge(...)
    local out = {}

    for i = 1, select("#", ...) do
        local style = select(i, ...)

        if style then
            for k, v in pairs(style) do
                out[k] = v
            end
        end
    end

    return out
end

local function cell_text(col, row, ctx)
    if col.text then
        return tostring(col.text(row, col, ctx) or "")
    end

    local value = type(row) == "table" and row[col.key] or nil
    return value == nil and "" or tostring(value)
end

function Table:view(canvas, rect, ctx)
    if rect.width <= 0 or rect.height <= 0 then
        return
    end

    local x, y, w, h = rect.x, rect.y, rect.width, rect.height
    local bordered = self.border and w >= 2 and h >= 2

    if bordered then
        canvas:box(rect, merge(self.border_style, { border = self.border }))
        x, y, w, h = x + 1, y + 1, w - 2, h - 2

        if self.title and w >= 2 then
            canvas:text(rect.x + 2, rect.y, self.title, merge(self.border_style, self.title_style), w - 2)
        end

        if self.title_right then
            local tw = Text.width(self.title_right)
            local left_used = self.title and Text.width(self.title) or 0

            if left_used + tw + 4 <= w then
                canvas:text(rect.x + rect.width - 2 - tw, rect.y, self.title_right,
                    merge(self.border_style, self.header_style), tw)
            end
        end
    end

    local pad = self.padding
    local inner = w - 2 * pad

    if inner <= 0 or h <= 0 then
        self.visible_rows = 0
        return
    end

    local cols, widths = self:layout(inner)
    local row_y = y

    if self.header then
        local cx = x + pad

        for i, col in ipairs(cols) do
            canvas:text(cx, row_y, fit(col.title or "", widths[i], col.align),
                merge(self.style, self.header_style), math.max(0, x + w - pad - cx))
            cx = cx + widths[i] + self.gap
        end

        row_y = row_y + 1
    end

    local visible = math.max(0, y + h - row_y)
    self.visible_rows = visible
    self.scroll = math.min(self.scroll, self:max_scroll())

    if #self.rows == 0 and self.empty_text and self.empty_text ~= "" and visible > 0 then
        local hint = Text.sanitize_line(self.empty_text)
        local tw = Text.width(hint)
        local cx = x + pad + math.max(0, math.floor((inner - tw) / 2))
        local cy = row_y + math.floor((visible - 1) / 2)
        canvas:text(cx, cy, hint, merge(self.style, self.empty_style), math.max(0, x + w - pad - cx))
        return
    end

    for i = 1, visible do
        local index = self.scroll + i
        local row = self.rows[index]

        if row == nil then
            break
        end

        local base = merge(self.style, self.row_style and self.row_style(row, index, ctx))
        local cx = x + pad

        for c, col in ipairs(cols) do
            local style = col.style and merge(base, col.style(row, col, ctx)) or base
            canvas:text(cx, row_y, fit(cell_text(col, row, ctx), widths[c], col.align),
                style, math.max(0, x + w - pad - cx))
            cx = cx + widths[c] + self.gap
        end

        row_y = row_y + 1
    end
end

return Table
