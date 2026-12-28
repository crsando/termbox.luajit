package.path = "./lib/?.lua;./lib/?/init.lua;" .. package.path

local Table = require("tui.table")
local Canvas = require("tui.canvas")
local Color = require("tui.color")

local function eq(a, b, msg)
    if a ~= b then
        error(string.format("%s: expected [%s], got [%s]", msg or "eq", tostring(b), tostring(a)), 2)
    end
end

-- validation
assert(not pcall(Table.new, {}))
assert(not pcall(Table.new, { columns = { { key = "a" } } }), "width or flex required")
assert(not pcall(Table.new, { columns = { { key = "a", width = -1 } } }))
assert(not pcall(Table.new, { columns = { { key = "a", flex = 0 } } }))
assert(not pcall(Table.new, { columns = { { key = "a", width = 3, align = "middle" } } }))
assert(not pcall(Table.new, { columns = { { key = "a", width = 3, text = "x" } } }))
assert(not pcall(Table.new, { columns = { { key = "a", width = 3 } }, row_style = 1 }))
assert(not pcall(Table.new, { columns = { { key = "a", width = 3, flex = 1 } } }))
assert(not pcall(Table.new, { columns = { { key = "a", flex = 1, min = -1 } } }))
assert(not pcall(Table.new, { columns = { { key = "a", width = 3 } }, padding = -1 }))
assert(not pcall(Table.new, { columns = { { key = "a", width = 3 } }, gap = -1 }))
assert(not pcall(Table.new, { columns = { { key = "a", width = 3 } }, wheel_step = 0 }))

local rows = {
    { sym = "rb2701", last = 3105, up = true },
    { sym = "au2612", last = 873.1 },
    { sym = "中文合约", last = 1 },
}

local function new_table(extra)
    local opts = {
        columns = {
            { key = "sym", title = "合约", flex = 1, min = 6 },
            { key = "last", title = "最新", width = 8, align = "right",
              style = function(row) return row.up and { bg = Color.red } or nil end },
            { key = "bid", title = "买一", width = 8, align = "right", optional = true,
              text = function(row) return row.last and string.format("%.1f", row.last - 1) or "" end },
        },
        rows = rows,
        title = " SHFE ",
        title_right = " 3 ",
    }
    for k, v in pairs(extra or {}) do opts[k] = v end
    return Table.new(opts)
end

-- layout: flex takes the rest, optional columns drop from the right
do
    local t = new_table()
    local cols, widths = t:layout(30)
    eq(#cols, 3)
    eq(widths[1], 14)
    cols, widths = t:layout(15)
    eq(#cols, 2, "bid dropped")
    eq(widths[1], 7)
    cols, widths = t:layout(10)
    eq(#cols, 2)
    eq(widths[1], 6, "flex never below min")

    local two = Table.new({ columns = {
        { key = "a", flex = 1 }, { key = "b", flex = 2 }, { key = "c", width = 1 },
    }, gap = 1 })
    cols, widths = two:layout(12)
    eq(widths[1] + widths[2] + widths[3] + 2, 12, "gaps and remainder")
    eq(widths[2], 6, "remainder to the last flex column")

    -- Clamping one flex column to its min takes space from other flex columns
    -- instead of overflowing inner_width.
    local min_flex = Table.new({ columns = {
        { key = "a", flex = 1, min = 10 },
        { key = "b", flex = 3 },
    } })
    cols, widths = min_flex:layout(20)
    eq(widths[1], 10)
    eq(widths[2], 10)
    eq(widths[1] + widths[2], 20, "clamped flex columns still fit inner_width")
end

-- view: border, titles, header, alignment, cell styles, wide text
do
    local t = new_table()
    local c = Canvas.new(34, 6)
    t:view(c, { x = 0, y = 0, width = 34, height = 6 })
    local top = c:row_text(0)
    assert(top:find("^┌─ SHFE ─") and top:find("─ 3 ─┐$"), top)
    eq(c:row_text(1), "│ 合约              最新    买一 │")
    eq(c:row_text(2), "│ rb2701            3105  3104.0 │")
    eq(c:row_text(4), "│ 中文合约             1     0.0 │")
    eq(c:row_text(5):sub(1, 3), "└")
    -- the style function colors the whole cell, padding included
    eq(c.cells[2][16].bg, Color.red, "styled cell start")
    eq(c.cells[2][23].bg, Color.red, "styled cell end")
    eq(c.cells[2][24].bg, Color.default, "next cell unstyled")
    eq(c.cells[3][20].bg, Color.default, "style is per row")
    eq(t.visible_rows, 3)
end

-- scrolling, wheel, clamping
do
    local many = {}
    for i = 1, 20 do many[i] = { sym = "s" .. i, last = i } end
    local t = new_table({ rows = many })
    local c = Canvas.new(34, 7)
    t:view(c, { x = 0, y = 0, width = 34, height = 7 })
    eq(t.visible_rows, 4)
    t:update({ type = "mouse", action = "wheel_down" })
    eq(t.scroll, 3)
    t:update({ type = "scroll", delta = 100 })
    eq(t.scroll, 16, "clamped to rows - visible")
    c = Canvas.new(34, 7)
    t:view(c, { x = 0, y = 0, width = 34, height = 7 })
    assert(c:row_text(5):find("s20", 1, true), c:row_text(5))
    t:update({ type = "mouse", action = "wheel_up" })
    eq(t.scroll, 13)
    t:scroll_to(-5)
    eq(t.scroll, 0)
    t:set_rows({ { sym = "x" } })
    t:update({ type = "scroll", delta = 5 })
    eq(t.scroll, 0, "short list cannot scroll")
end

-- no border / no header / gap / row_style / tiny rects
do
    local t = Table.new({
        columns = { { key = "a", width = 3 }, { key = "b", width = 3, align = "center" } },
        rows = { { a = "x", b = "y" } },
        border = false, header = false, padding = 0, gap = 1,
        row_style = function(_, index) return index == 1 and { bold = true } or nil end,
    })
    local c = Canvas.new(8, 2)
    t:view(c, { x = 0, y = 0, width = 8, height = 2 })
    eq(c:row_text(0), "x    y  ")
    eq(c.cells[0][0].bold, true)
    t:view(Canvas.new(1, 1), { x = 0, y = 0, width = 1, height = 1 })
    new_table():view(Canvas.new(3, 2), { x = 0, y = 0, width = 3, height = 2 })
    new_table():view(Canvas.new(3, 2), { x = 0, y = 0, width = 0, height = 0 })

    -- Control characters and newlines in cell text are sanitized so columns stay aligned.
    local dirty = Table.new({
        columns = { { key = "a", width = 6 }, { key = "b", width = 4, align = "right" } },
        rows = { { a = "a\nb\r", b = "12" } },
        border = false, header = false, padding = 0, gap = 1,
    })
    local dc = Canvas.new(11, 1)
    dirty:view(dc, { x = 0, y = 0, width = 11, height = 1 })
    eq(dc:row_text(0), "a b      12")
end

print("table: ok")
