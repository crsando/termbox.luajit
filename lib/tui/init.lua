local uv = require("luv")
local Canvas = require("tui.canvas")
local Color = require("tui.color")

local Runtime = {}
Runtime.__index = Runtime

local function traceback(message)
    return debug.traceback(message, 2)
end

local default_signals = { "sigterm", "sighup", "sigint" }

local function now_ms()
    return uv.hrtime() / 1e6
end

function Runtime.new(terminal, model, opts)
    opts = opts or {}
    local signals = opts.signals
    local loop = opts.loop == nil and "own" or opts.loop

    if loop ~= "own" and loop ~= "external" then
        error("loop must be own or external", 2)
    end

    local input = opts.input == nil and "auto" or opts.input

    if input ~= "auto"
        and input ~= "poll"
        and input ~= "watcher"
        and input ~= "thread"
        and input ~= "timer"
    then
        error("input must be auto, poll, watcher, thread, or timer", 2)
    end

    local max_fps = opts.max_fps == nil and 60 or opts.max_fps

    if type(max_fps) ~= "number" or max_fps < 0 or max_fps ~= max_fps then
        error("max_fps must be a non-negative number", 2)
    end

    if opts.on_exit ~= nil and type(opts.on_exit) ~= "function" then
        error("on_exit must be a function", 2)
    end

    if signals == nil then
        -- An embedded runtime leaves signals to its host.
        signals = loop == "own" and default_signals or {}
    elseif signals == false then
        signals = {}
    elseif type(signals) ~= "table" then
        error("signals must be a list of signal names or false", 2)
    end

    return setmetatable({
        terminal = terminal,
        model = model,
        signals = signals,
        loop = loop,
        frame_interval = max_fps > 0 and 1000 / max_fps or 0,
        reuse_canvas = opts.reuse_canvas ~= false,
        canvas = nil,
        on_exit = opts.on_exit,
        exit_reason = nil,
        last_render = nil,
        render_due = nil,
        input_mode = input,
        active_input = nil,
        input_handles = nil,
        render_timer = nil,
        render_callback = nil,
        draining = false,
        signal_handles = {},
        stop_signal = nil,
        dirty = true,
        running = false,
        starting = false,
        in_protected = false,
        loop_running = false,
        closed = false,
        callback_error = nil,
    }, Runtime)
end

function Runtime:dispatch_inner(msg)
    local commands = self.model:update(msg) or {}
    self.dirty = true

    for _, command in ipairs(commands) do
        command(self)
    end

    -- A dispatch from an application callback (timer, socket, service
    -- message, ...) schedules a frame; many dispatches in one loop iteration
    -- share it. Dispatches from terminal input are rendered by drain().
    if not self.draining and self.running then
        self:schedule_render(0)
    end
end

function Runtime:dispatch(msg)
    if self.loop == "external" and self.running and not self.starting and not self.in_protected then
        local ok, dispatch_error = xpcall(function()
            self:dispatch_inner(msg)
        end, traceback)

        if not ok then
            self:fail(dispatch_error)
        end

        return
    end

    self:dispatch_inner(msg)
end

-- Render after at least delay_ms, but never sooner than frame_interval after
-- the previous frame. Only the earliest pending frame is kept.
function Runtime:schedule_render(delay_ms)
    if not (self.render_timer and self.running) then
        return
    end

    local now = now_ms()
    local due = now + (delay_ms or 0)

    if self.last_render and due < self.last_render + self.frame_interval then
        due = self.last_render + self.frame_interval
    end

    if self.render_due and self.render_due <= due then
        return
    end

    self.render_due = due
    self.render_timer:stop()
    self.render_timer:start(math.max(0, math.ceil(due - now)), 0, self.render_callback)
end

-- Draw a frame after delay_ms even if the model did not change (animations).
function Runtime:request_frame(delay_ms)
    self.dirty = true
    self:schedule_render(delay_ms or 0)
end

function Runtime:create_render_timer()
    if self.render_timer then
        return
    end

    self.render_timer = assert(uv.new_timer(), "failed to create render timer")
    self.render_callback = self:protect(function()
        self.render_due = nil
        self:render()
    end)
end

-- Wrap a libuv callback: an error stops the runtime and is re-raised by run().
function Runtime:protect(callback)
    return function(...)
        local args = { ... }
        local count = select("#", ...)
        local prev_protected = self.in_protected
        self.in_protected = true
        local ok, callback_error = xpcall(function()
            if self.running then
                callback(unpack(args, 1, count))
            end
        end, traceback)
        self.in_protected = prev_protected

        if not ok then
            if self.loop == "external" then
                self:fail(callback_error)
                return
            end

            self.callback_error = callback_error
            local quit_ok, quit_error = xpcall(function()
                self:quit()
            end, traceback)

            if not quit_ok then
                self.callback_error = self.callback_error
                    .. "\nwhile stopping runtime:\n"
                    .. quit_error
                uv.stop()
            end
        end
    end
end

-- Deliver every queued terminal event, then draw one frame.
function Runtime:drain()
    self.draining = true

    while self.running do
        local event = self.terminal:poll(0)

        if not event then
            break
        end

        self:dispatch(event)
    end

    self.draining = false

    if self.active_input == "watcher" and self.running then
        assert(self.terminal:rearm_input())
    end

    if not self.running then
        return
    end

    -- Keystrokes draw at once unless a frame was drawn very recently.
    if not self.last_render
        or now_ms() - self.last_render >= self.frame_interval
        or not self.render_timer
    then
        self:render()
    else
        self:schedule_render(0)
    end
end

local function close_handle(handle)
    if not handle:is_closing() then
        handle:stop()
        handle:close()
    end
end

-- Watch the terminal's tty and resize descriptors so the process sleeps
-- until input arrives. Falls back to a 16 ms polling timer when the terminal
-- exposes no descriptors or libuv cannot watch them.
function Runtime:start_poll_input()
    if self.input_mode == "timer"
        or self.input_mode == "thread"
        or type(self.terminal.fds) ~= "function"
    then
        return false
    end

    local fds = { self.terminal:fds() }

    if #fds == 0 then
        return false
    end

    local on_readable = self:protect(function(poll_error)
        if poll_error then
            error("terminal input poll failed: " .. tostring(poll_error), 0)
        end

        self:drain()
    end)
    local handles = {}

    for _, fd in ipairs(fds) do
        local created, handle = pcall(uv.new_poll, fd)
        handle = created and handle or nil
        local started = handle ~= nil and pcall(function()
            assert(handle:start("r", on_readable))
        end)

        if not started then
            if handle then
                close_handle(handle)
            end

            for _, opened in ipairs(handles) do
                close_handle(opened)
            end

            if self.input_mode == "poll" then
                error("cannot watch terminal descriptor " .. tostring(fd), 0)
            end

            return false
        end

        handles[#handles + 1] = handle
    end

    self.input_handles = handles
    -- Input that arrived before the handles were started.
    self:initial_drain()
    return true
end

function Runtime:initial_drain()
    local timer = assert(uv.new_timer(), "failed to create input timer")
    self.initial_timer = timer
    timer:start(0, 0, self:protect(function()
        close_handle(timer)
        self.initial_timer = nil
        self:drain()
    end))
end

-- A C thread select(2)s on the tty and writes to a pipe that libuv can poll
-- everywhere (kqueue cannot watch a tty, but it can watch a pipe). No libuv
-- thread pool and no extra Lua state. See docs/embedding.md.
function Runtime:start_watcher_input()
    if self.input_mode == "timer"
        or self.input_mode == "poll"
        or self.input_mode == "thread"
        or type(self.terminal.watch_input) ~= "function"
    then
        return false
    end

    local fd, watch_error = self.terminal:watch_input()

    if not fd then
        if self.input_mode == "watcher" then
            error("cannot start input watcher: " .. tostring(watch_error), 0)
        end

        return false
    end

    self.watching = true
    local handle, poll_error = uv.new_poll(fd)

    if not handle then
        error("failed to create watcher poll: " .. tostring(poll_error), 0)
    end

    local started, start_error = handle:start("r", self:protect(function(read_error)
        if read_error then
            error("input watcher poll failed: " .. tostring(read_error), 0)
        end

        self:drain()
    end))

    if not started then
        close_handle(handle)
        error("failed to start watcher poll: " .. tostring(start_error), 0)
    end

    self.input_handles = { handle }
    self:initial_drain()
    return true
end

-- Runs in a libuv worker thread with its own Lua state: no upvalues, only
-- primitive arguments and results.
local function wait_work(cpath, module, timeout, ...)
    package.cpath = cpath
    local fds = { ... }
    return pcall(function()
        return require(module).wait_readable(timeout, unpack(fds))
    end)
end

-- macOS fallback: block in select(2) on a worker thread, drain on the main
-- thread, then wait again. A byte on the wake pipe releases the worker when
-- the runtime quits.
function Runtime:start_thread_input()
    if self.input_mode == "timer"
        or self.input_mode == "poll"
        or type(self.terminal.fds) ~= "function"
        or type(self.terminal.wait_module) ~= "function"
    then
        return false
    end

    local fds = { self.terminal:fds() }

    if #fds == 0 then
        return false
    end

    local module = self.terminal:wait_module()
    local wake = assert(uv.pipe({ nonblock = true }, { nonblock = true }))
    local wait_fds = { wake.read }

    for _, fd in ipairs(fds) do
        wait_fds[#wait_fds + 1] = fd
    end

    local work
    local on_ready = self:protect(function(ok, first, message)
        if not ok then
            error("terminal input wait failed: " .. tostring(first), 0)
        end

        if first == nil then
            error("terminal input wait failed: " .. tostring(message), 0)
        end

        if first ~= false then
            self:drain()
        end
    end)

    work = uv.new_work(wait_work, function(...)
        if self.running then
            on_ready(...)
        end

        if self.running then
            work:queue(package.cpath, module, -1, unpack(wait_fds))
        else
            uv.fs_close(wake.read)
            uv.fs_close(wake.write)
        end
    end)

    self.wake_pipe = wake
    work:queue(package.cpath, module, -1, unpack(wait_fds))
    return true
end

function Runtime:start_input()
    self:create_render_timer()

    if self:start_poll_input() then
        self.active_input = "poll"
        return
    end

    if self:start_watcher_input() then
        self.active_input = "watcher"
        return
    end

    if self:start_thread_input() then
        self.active_input = "thread"
        return
    end

    if self.input_mode == "thread" then
        error("thread input requires a terminal with fds() and wait_module()", 0)
    end

    if self.input_mode == "watcher" then
        error("watcher input requires a terminal with watch_input()", 0)
    end

    self.active_input = "timer"
    self.timer = assert(uv.new_timer(), "failed to create runtime timer")
    self.timer:start(0, 16, self:protect(function()
        self:drain()
    end))
end

function Runtime:render()
    if not self.dirty then
        return
    end

    local width, height = self.terminal:size()
    local canvas = self.canvas

    if canvas and self.reuse_canvas and canvas.width == width and canvas.height == height then
        canvas:reset()
    else
        canvas = Canvas.new(width, height)
        self.canvas = self.reuse_canvas and canvas or nil
    end

    self.model:view(canvas, {
        x = 0,
        y = 0,
        width = width,
        height = height,
    })

    self.terminal:present(canvas)
    self.dirty = false
    self.last_render = now_ms()

    -- Animations ask for their next frame instead of a periodic timer.
    if type(self.model.next_frame) == "function" then
        local delay = self.model:next_frame(self.last_render)

        if delay then
            self:request_frame(delay)
        end
    end
end

function Runtime:run()
    if self.closed then
        error("cannot run a closed runtime", 2)
    end

    if self.running then
        error("runtime is already running", 2)
    end

    if self.loop == "external" then
        error("an external-loop runtime is started with start(), not run()", 2)
    end

    local ok, run_error = xpcall(function()
        self.running = true
        self:create_render_timer()
        self:dispatch({ type = "init" })

        if not self.running then
            return
        end

        self:render()

        if not self.running then
            return
        end

        self:start_signals()
        self:start_input()

        self.loop_running = true
        local loop_ok, loop_error = pcall(uv.run)
        self.loop_running = false

        if not loop_ok then
            error(loop_error, 0)
        end

        if self.callback_error then
            error(self.callback_error, 0)
        end
    end, traceback)

    local close_ok, close_error = xpcall(function()
        self:close()
    end, traceback)

    if not ok then
        if not close_ok then
            run_error = run_error .. "\nwhile closing runtime:\n" .. close_error
        end

        error(run_error, 0)
    end

    if not close_ok then
        error(close_error, 0)
    end

    self:notify_exit(self.stop_signal and "signal" or "quit", self.stop_signal)

    -- nil after a normal quit, otherwise the name of the signal (e.g.
    -- "sigterm") so callers can exit with the conventional status.
    return self.stop_signal
end

-- Termination signals stop the runtime normally so that close() restores
-- the terminal instead of leaving it in raw mode.
function Runtime:start_signals()
    for _, name in ipairs(self.signals) do
        local handle = assert(uv.new_signal(), "failed to create signal handle")
        self.signal_handles[#self.signal_handles + 1] = handle
        handle:start(name, function()
            self.stop_signal = self.stop_signal or name
            self:quit()
        end)
    end
end

-- External loop: register handles on the host's loop and return. The host
-- keeps running its loop; dispatch() feeds application messages in.
function Runtime:start()
    if self.loop ~= "external" then
        error("start() needs loop = \"external\"; use run() otherwise", 2)
    end

    if self.closed then
        error("cannot start a closed runtime", 2)
    end

    if self.running then
        error("runtime is already running", 2)
    end

    self.starting = true
    local ok, start_error = xpcall(function()
        self.running = true
        self:create_render_timer()
        self:dispatch({ type = "init" })

        if not self.running then
            return
        end

        self:render()

        if not self.running then
            return
        end

        self:start_signals()
        self:start_input()
    end, traceback)
    self.starting = false

    if not ok then
        pcall(self.close, self)
        error(start_error, 0)
    end

    return self
end

function Runtime:notify_exit(reason, detail)
    if self.exit_reason then
        return
    end

    self.exit_reason = reason

    if self.on_exit then
        self.on_exit(reason, detail)
    end
end

-- External loop: a callback failed. Restore the terminal first, then report.
function Runtime:fail(err)
    pcall(self.close, self)

    if self.on_exit then
        self:notify_exit("error", err)
        return
    end

    self.exit_reason = "error"
    error(err, 0)
end

function Runtime:quit()
    local was_running = self.running
    self.running = false

    if self.timer then
        local timer = self.timer
        self.timer = nil
        timer:stop()
        timer:close()
    end

    for _, handle in ipairs(self.input_handles or {}) do
        close_handle(handle)
    end

    self.input_handles = nil

    if self.render_timer then
        close_handle(self.render_timer)
        self.render_timer = nil
        self.render_due = nil
    end

    if self.initial_timer then
        close_handle(self.initial_timer)
        self.initial_timer = nil
    end

    if self.watching then
        self.watching = false

        if type(self.terminal.unwatch_input) == "function" then
            self.terminal:unwatch_input()
        end
    end

    if self.wake_pipe then
        -- The worker's completion callback closes the pipe.
        uv.fs_write(self.wake_pipe.write, "x", -1)
        self.wake_pipe = nil
    end

    local handles = self.signal_handles
    self.signal_handles = {}

    for _, handle in ipairs(handles) do
        handle:stop()
        handle:close()
    end

    -- Other handles owned by the application (sockets, timers, ...) would
    -- otherwise keep uv.run() alive after the runtime has quit. Only stop the
    -- loop while run() is inside it; a stale stop flag would make the next
    -- uv.run() elsewhere return immediately.
    if self.loop_running then
        uv.stop()
    end

    -- Embedded: nothing returns from a loop to clean up, so stopping means
    -- restoring the terminal and telling the host right away.
    if self.loop == "external" and was_running and not self.closed then
        self:close()
        self:notify_exit(self.stop_signal and "signal" or "quit", self.stop_signal)
    end
end

function Runtime:close()
    if self.closed then
        return
    end

    self.closed = true
    local quit_ok, quit_error = xpcall(function()
        self:quit()
    end, traceback)
    local terminal_ok, terminal_error = xpcall(function()
        self.terminal:close()
    end, traceback)

    if not quit_ok then
        if not terminal_ok then
            quit_error = quit_error
                .. "\nwhile closing terminal:\n"
                .. terminal_error
        end

        error(quit_error, 0)
    end

    if not terminal_ok then
        error(terminal_error, 0)
    end
end

return {
    Runtime = Runtime,
    Color = Color,
    uv = uv,
}
