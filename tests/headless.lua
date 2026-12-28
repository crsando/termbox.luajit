-- Headless terminal driving a Runtime, color overrides, canvas reuse and the
-- ASCII fast path of Canvas:text.
package.path = "./lib/?.lua;./lib/?/init.lua;" .. package.path

local tui = require("tui")
local Runtime, uv = tui.Runtime, tui.uv
local Headless = require("tui.headless")
local Canvas = require("tui.canvas")
local Color = require("tui.color")
local ColorEncoder = require("tui.color_encoder")

local function eq(a, b, msg)
    if a ~= b then
        error(string.format("%s: expected [%s], got [%s]", msg or "eq", tostring(b), tostring(a)), 2)
    end
end

local function host_run(ms, done)
    local guard, check = uv.new_timer(), uv.new_timer()
    local ok = true
    guard:start(ms, 0, function() ok = false; uv.stop() end)
    check:start(1, 1, function() if done() then uv.stop() end end)
    uv.run()
    guard:close()
    check:close()
    uv.run("nowait")
    return ok
end

-- A counter app: text input and app messages, external loop, watcher input.
do
    local term = Headless.new({ width = 20, height = 3 })
    local app = { n = 0, keys = "" }
    function app:update(msg)
        if msg.type == "text" then
            self.keys = self.keys .. msg.text
            if msg.text == "q" then return { function(r) r:quit() end } end
        elseif msg.type == "bump" then
            self.n = self.n + 1
        end
    end
    function app:view(canvas)
        canvas:text(0, 0, "n=" .. self.n, { fg = Color.bright_green })
        canvas:text(0, 1, "keys:" .. self.keys)
        canvas:text(0, 2, string.format("%dx%d", canvas.width, canvas.height))
    end

    local reason
    local rt = Runtime.new(term, app, { loop = "external", on_exit = function(r) reason = r end })
    rt:start()
    eq(rt.active_input, "watcher")
    eq(term:line(0), "n=0                 ")

    for _ = 1, 50 do rt:dispatch({ type = "bump" }) end
    assert(host_run(1000, function() return term:line(0):find("n=50", 1, true) end), term:text())
    eq(term:cell(0, 0).fg, Color.bright_green)
    local x, y = term:find("n=50")
    eq(x, 0) eq(y, 0)

    term:push({ type = "text", text = "a" })
    term:push({ type = "text", text = "中" })
    assert(host_run(1000, function() return term:line(1):find("keys:a中", 1, true) end), term:text())
    eq(select(1, term:find("中")), 6, "find reports display columns")

    term:resize(24, 4)
    assert(host_run(1000, function() return term:line(2) and term:line(2):find("24x4", 1, true) end), term:text())

    local frames = term.frames
    term:push({ type = "text", text = "q" })
    assert(host_run(1000, function() return reason ~= nil end))
    eq(reason, "quit")
    assert(term.closed and term.pipe == nil)
    assert(term.frames >= frames)
end

-- The runtime reuses its canvas while the size stays the same.
do
    local term = Headless.new({ width = 5, height = 1 })
    local seen = {}
    local app = { update = function() end }
    function app:view(canvas)
        seen[#seen + 1] = canvas
        assert(canvas:row_text(0) == string.rep(" ", canvas.width), "reused canvas starts blank")
        canvas:text(0, 0, "abc")
    end
    local rt = Runtime.new(term, app, { loop = "external" })
    rt:start()
    rt:request_frame(0)
    assert(host_run(1000, function() return #seen >= 2 end))
    assert(seen[1] == seen[2], "same canvas object")
    term:resize(6, 1)
    assert(host_run(1000, function() return #seen >= 3 end))
    assert(seen[3] ~= seen[2] and seen[3].width == 6, "new canvas after a resize")
    rt:quit()

    local fresh = Runtime.new(Headless.new({ width = 5, height = 1 }), app, { loop = "external", reuse_canvas = false })
    seen = {}
    fresh:start()
    fresh:request_frame(0)
    assert(host_run(1000, function() return #seen >= 2 end))
    assert(seen[1] ~= seen[2], "reuse_canvas = false")
    fresh:quit()
end

-- Own loop works too.
do
    local term = Headless.new({ width = 4, height = 1 })
    term:push({ type = "text", text = "q" })
    local app = { update = function(_, msg)
        if msg.type == "text" then return { function(r) r:quit() end } end
    end, view = function() end }
    Runtime.new(term, app, { signals = false }):run()
    assert(term.closed)
end

-- Color overrides per mode; other modes keep the automatic mapping.
do
    local dim = Color.rgb(40, 40, 60)
    local overrides = { [dim] = { ["256"] = 17, normal = "blue" } }
    local e256 = ColorEncoder.new({ mode = "256", env = {}, overrides = overrides })
    local enormal = ColorEncoder.new({ mode = "normal", env = {}, overrides = overrides, bright_attribute = 0x40000000 })
    local etrue = ColorEncoder.new({ mode = "truecolor", env = {}, overrides = overrides })
    eq(e256:encode(dim), 17)
    eq(enormal:encode(dim), 5, "ANSI blue")
    eq(etrue:encode(dim), dim, "truecolor untouched")
    eq(e256:encode(Color.rgb(14, 66, 30)), 22, "others unchanged")
    e256:override("#283c3c", { truecolor = 0x123456, ["256"] = 30 })
    eq(e256:encode("#283c3c"), 30)
    enormal:override(dim, { normal = "bright_red" })
    eq(enormal:encode(dim), 2 + 0x40000000, "override replaces the cache")
    assert(not pcall(e256.override, e256, dim, { ["256"] = 300 }))
    assert(not pcall(e256.override, e256, dim, { normal = "orange" }))
    assert(not pcall(e256.override, e256, dim, { normal = "light_gray" }), "only ANSI names")
    assert(not pcall(e256.override, e256, dim, { sixteen = 1 }))
    assert(not pcall(e256.override, e256, Color.default, { ["256"] = 1 }))
    assert(not pcall(ColorEncoder.new, { overrides = 1 }))
    local h = Headless.new({ color_mode = "256", color_overrides = overrides })
    eq(h.colors:encode(dim), 17)
end

-- Canvas:text's ASCII fast path matches the general path cell by cell.
do
    local function cells(c)
        local out = {}
        for y = 0, c.height - 1 do
            for x = 0, c.width - 1 do
                local k = c.cells[y][x]
                out[#out + 1] = table.concat({ k.ch, tostring(k.fg), tostring(k.bg), tostring(k.bold),
                    tostring(k.italic), tostring(k.continuation), tostring(k.owner_x) }, ",")
            end
        end
        return table.concat(out, "|")
    end

    local function draw(c, ascii_fn)
        c:text(0, 0, "中文宽字", { fg = "red" })
        ascii_fn(c, 1, 0, "ab", { bg = "blue", bold = true })  -- lands on a continuation
        ascii_fn(c, 6, 0, "xyz", nil, 1)                          -- max_width
        ascii_fn(c, -2, 1, "hello", { fg = "#102030" })           -- starts left of the canvas
        ascii_fn(c, 7, 1, "toolong")                              -- right edge
        ascii_fn(c, 0, 5, "off")                                  -- below the canvas
        return c
    end

    local function general(c, x, y, s, style, mw)
        -- the general path, one codepoint at a time like before
        local col, drawn = x, 0
        for i = 1, #s do
            if (mw and drawn + 1 > mw) or col + 1 > c.width then break end
            if col >= 0 then c:set(col, y, s:sub(i, i), style) end
            col, drawn = col + 1, drawn + 1
        end
        return drawn
    end

    local fast = draw(Canvas.new(9, 2), function(c, ...) return c:text(...) end)
    local slow = draw(Canvas.new(9, 2), general)
    eq(cells(fast), cells(slow), "fast path == general path")
    eq(fast:row_text(0), " ab 宽x  ")
    eq(Canvas.new(9, 2):text(-2, 1, "hello"), 5, "returned width")
    eq(Canvas.new(9, 2):text(7, 1, "toolong"), 2)
    eq(Canvas.new(9, 2):text(0, 5, "off"), 3)
    eq(Canvas.new(9, 2):text(0, 0, "abc", nil, -1), 0, "negative max_width returns 0")

    local c = draw(Canvas.new(9, 2), function(cv, ...) return cv:text(...) end)
    c:cursor_at(1, 1)
    local cell00 = c.cells[0][0]
    c:reset()
    eq(c:to_text(), "         \n         ")
    eq(c.cursor, nil)
    eq(cells(c), cells(Canvas.new(9, 2)), "reset == new canvas")
    assert(c.cells[0][0] == cell00, "reset mutates cells in place")

    -- set(), clear_span(), and fill() also mutate cells in place and clear wide spans cleanly.
    c:text(0, 0, "中文abc", { fg = "red" })
    assert(c.cells[0][0] == cell00, "set mutates cells in place")
    c:fill({ x = 1, y = 0, width = 2, height = 1 }, { bg = "blue" })
    assert(c.cells[0][0] == cell00, "clear_span and fill mutate cells in place")
    eq(c:row_text(0), "    abc  ", "fill clears overlapped wide chars cleanly")
    eq(c.cells[0][0].bg, Color.default)
    eq(c.cells[0][1].bg, Color.blue)
    eq(c.cells[0][2].bg, Color.blue)
    eq(c.cells[0][3].bg, Color.default)
end

uv.run()
print("headless: ok")
