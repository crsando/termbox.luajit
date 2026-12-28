-- Headless：不需要 tty 的 Terminal，用来测试应用。实现 Runtime 用到的全部接口
-- （size / poll / present / close，以及 watcher 输入），所以 own 和 external 两种
-- loop 都能直接驱动它：
--
--   local term = Headless.new { width = 80, height = 24 }
--   local rt = Runtime.new(term, model, { loop = "external" }):start()
--   term:push { type = "text", text = "q" }      -- 已归一化的框架消息，会唤醒 loop
--   term:resize(100, 30)
--   term:text()        -- 最后一帧的文本
--   term:cell(x, y)    -- 最后一帧的格子 { ch, fg, bg, bold, italic }，颜色是 RGB
--   term.frames        -- present 的次数
local uv = require("luv")
local ColorEncoder = require("termbox.color_encoder")
local Text = require("termbox.text")

local Headless = {}
Headless.__index = Headless

function Headless.new(opts)
    opts = opts or {}
    local width, height = opts.width or 80, opts.height or 24

    if width < 0 or height < 0 or width % 1 ~= 0 or height % 1 ~= 0 then
        error("width and height must be non-negative integers", 2)
    end

    local colors = ColorEncoder.new({
        mode = opts.color_mode or "truecolor",
        env = opts.env or {},
        has_truecolor = true,
        overrides = opts.color_overrides,
    })

    return setmetatable({
        width = width,
        height = height,
        colors = colors,
        color_mode = colors.mode,
        queue = {},
        frames = 0,
        last = nil, -- { lines = {...}, cells = {...}, cursor = ... }
        closed = false,
        pipe = nil,
    }, Headless)
end

function Headless:size()
    return self.width, self.height
end

local function wake(self)
    if self.pipe then
        uv.fs_write(self.pipe.write, "x", -1)
    end
end

-- Queue a framework message (as Terminal:poll() would return it).
function Headless:push(msg)
    self.queue[#self.queue + 1] = msg
    wake(self)
end

function Headless:resize(width, height)
    self.width, self.height = width, height
    self:push({ type = "resize", width = width, height = height })
end

function Headless:poll()
    return table.remove(self.queue, 1)
end

-- Copy the frame: the Runtime may reuse its canvas for the next one.
function Headless:present(canvas)
    local lines, cells = {}, {}

    for y = 0, canvas.height - 1 do
        local row, out = canvas.cells[y], {}
        cells[y] = {}

        for x = 0, canvas.width - 1 do
            local c = row[x]
            cells[y][x] = { ch = c.ch, fg = c.fg, bg = c.bg, bold = c.bold, italic = c.italic,
                continuation = c.continuation }

            if not c.continuation then
                out[#out + 1] = c.ch
            end
        end

        lines[y + 1] = table.concat(out)
    end

    self.last = {
        lines = lines,
        cells = cells,
        cursor = canvas.cursor and { x = canvas.cursor.x, y = canvas.cursor.y } or nil,
    }
    self.frames = self.frames + 1
end

function Headless:text()
    return self.last and table.concat(self.last.lines, "\n") or nil
end

function Headless:line(y)
    return self.last and self.last.lines[y + 1] or nil
end

function Headless:cell(x, y)
    return self.last and self.last.cells[y] and self.last.cells[y][x] or nil
end

-- Find the first frame position of a string: returns x, y (0-based) or nil.
function Headless:find(needle)
    if not self.last then
        return nil
    end

    for y, line in ipairs(self.last.lines) do
        local at = line:find(needle, 1, true)

        if at then
            -- column = display width of the text before the match
            return Text.width(line:sub(1, at - 1)), y - 1
        end
    end

    return nil
end

-- Watcher input, like the native one: a pipe that is readable while
-- messages are queued.
function Headless:watch_input()
    if self.closed then
        return nil, "terminal is closed"
    end

    if not self.pipe then
        self.pipe = assert(uv.pipe({ nonblock = true }, { nonblock = true }))

        if #self.queue > 0 then
            wake(self)
        end
    end

    return self.pipe.read
end

function Headless:rearm_input()
    if self.pipe then
        while true do
            local chunk = uv.fs_read(self.pipe.read, 4096, -1)
            if not chunk or #chunk == 0 then
                break
            end
        end

        if #self.queue > 0 then
            wake(self)
        end
    end

    return true
end

function Headless:unwatch_input()
    if self.pipe then
        uv.fs_close(self.pipe.read)
        uv.fs_close(self.pipe.write)
        self.pipe = nil
    end
end

function Headless:invalidate()
end

function Headless:close()
    if self.closed then
        return
    end

    self:unwatch_input()
    self.closed = true
end

return Headless
