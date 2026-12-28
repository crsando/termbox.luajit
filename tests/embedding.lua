-- Runtime embedded in a host loop (loop = "external"), frame scheduling,
-- the watcher input path, Canvas text snapshots and 256-color hue keeping.
-- Uses fake terminals; the native side is covered by tests/native.lua.
package.path = "./lib/?.lua;./lib/?/init.lua;" .. package.path

local tui = require("tui")
local Runtime, uv = tui.Runtime, tui.uv
local Canvas = require("tui.canvas")
local Color = require("tui.color")
local ColorEncoder = require("tui.color_encoder")

local function fake_terminal()
    local t = { closed = 0, presented = 0, events = {} }
    function t:size() return 8, 2 end
    function t:poll() return table.remove(self.events, 1) end
    function t:present() self.presented = self.presented + 1 end
    function t:close() self.closed = self.closed + 1 end
    return t
end

local function model(extra)
    local m = { seen = {} }
    function m:update(msg)
        self.seen[#self.seen + 1] = msg.type
        if extra then
            return extra(self, msg) or {}
        end
        return {}
    end
    function m:view(canvas)
        canvas:text(0, 0, "x")
    end
    return m
end

-- Run the host loop until done() or the timeout; never via the runtime.
local function host_run(ms, done)
    local guard = uv.new_timer()
    local check = uv.new_timer()
    local timed_out = false
    guard:start(ms, 0, function()
        timed_out = true
        uv.stop()
    end)
    check:start(1, 1, function()
        if done() then uv.stop() end
    end)
    uv.run()
    guard:close()
    check:close()
    uv.run("nowait")
    return not timed_out
end

local function after(ms, fn)
    local t = uv.new_timer()
    t:start(ms, 0, function()
        t:close()
        fn()
    end)
end

-- options are validated
assert(not pcall(Runtime.new, fake_terminal(), model(), { loop = "nope" }))
assert(not pcall(Runtime.new, fake_terminal(), model(), { max_fps = -1 }))
assert(not pcall(Runtime.new, fake_terminal(), model(), { on_exit = 1 }))
assert(not pcall(Runtime.new, fake_terminal(), model(), { input = "kqueue" }))

-- start() and run() are not interchangeable
do
    local own = Runtime.new(fake_terminal(), model())
    assert(not pcall(own.start, own))
    local ext = Runtime.new(fake_terminal(), model(), { loop = "external", input = "timer" })
    assert(not pcall(ext.run, ext))
    ext:close()
end

-- start() returns at once; quit() closes the terminal, reports once and
-- leaves the host loop (and the host's other handles) running.
do
    local term = fake_terminal()
    local exits = {}
    local rt = Runtime.new(term, model(), {
        loop = "external",
        input = "timer",
        on_exit = function(reason, detail) exits[#exits + 1] = { reason, detail } end,
    })
    assert(rt:start() == rt)
    assert(rt.running and term.presented == 1 and #rt.signal_handles == 0,
        "external runtimes register no signals by default")

    local host_ticks = 0
    local host = uv.new_timer()
    host:start(0, 5, function() host_ticks = host_ticks + 1 end)
    after(20, function() rt:quit() end)
    local ticks_at_quit
    after(25, function() ticks_at_quit = host_ticks end)
    assert(host_run(1000, function() return ticks_at_quit and host_ticks > ticks_at_quit + 3 end),
        "quit() must not stop the host loop")
    host:close()
    assert(term.closed == 1)
    assert(#exits == 1 and exits[1][1] == "quit")
    rt:quit()
    rt:close()
    assert(term.closed == 1 and #exits == 1)
end

-- A quit command from the model goes the same way.
do
    local term = fake_terminal()
    local reason
    term.events = { { type = "stop" } }
    local rt = Runtime.new(term, model(function(_, msg)
        if msg.type == "stop" then
            return { function(r) r:quit() end }
        end
    end), { loop = "external", input = "timer", on_exit = function(r) reason = r end })
    rt:start()
    assert(host_run(1000, function() return reason ~= nil end))
    assert(reason == "quit" and term.closed == 1)
end

-- Many dispatches in one loop iteration share one frame; a steady stream is
-- capped at max_fps.
do
    local term = fake_terminal()
    local rt = Runtime.new(term, model(), { loop = "external", input = "timer", max_fps = 20 })
    rt:start()
    local base = term.presented
    for _ = 1, 500 do rt:dispatch({ type = "tick" }) end
    assert(host_run(1000, function() return term.presented > base end))
    assert(term.presented == base + 1, "a burst must coalesce into one frame")

    local stream = uv.new_timer()
    local start = uv.hrtime()
    local frames_before = term.presented
    stream:start(0, 1, function() rt:dispatch({ type = "tick" }) end)
    host_run(500, function() return (uv.hrtime() - start) / 1e6 >= 300 end)
    stream:close()
    local frames = term.presented - frames_before
    -- 20 fps over ~300 ms: about 6 frames; never one per message
    assert(frames >= 3 and frames <= 9, "frames at 20 fps: " .. frames)
    rt:quit()
end

-- next_frame drives animations; with nothing to animate the runtime idles.
do
    local term = fake_terminal()
    local m = model()
    local wanted = 5
    function m:next_frame()
        if wanted > 0 then
            wanted = wanted - 1
            return 10
        end
    end
    local rt = Runtime.new(term, m, { loop = "external", input = "timer" })
    rt:start()
    assert(host_run(1000, function() return wanted == 0 end))
    local settled
    after(30, function() settled = term.presented end)
    local later
    after(130, function() later = term.presented end)
    assert(host_run(1000, function() return later ~= nil end))
    assert(term.presented >= 6, "animated frames: " .. term.presented)
    assert(later == settled, "no frames once the animation ends")

    local before = term.presented
    rt:request_frame(20)
    assert(host_run(1000, function() return term.presented > before end))
    rt:quit()
end

-- A failing callback restores the terminal first, then reports "error".
do
    local term = fake_terminal()
    term.events = { { type = "boom" } }
    local reason, detail, closed_when_reported
    local rt = Runtime.new(term, model(function(_, msg)
        if msg.type == "boom" then error("model exploded") end
    end), {
        loop = "external",
        input = "timer",
        on_exit = function(r, d)
            reason, detail, closed_when_reported = r, d, term.closed
        end,
    })
    rt:start()
    assert(host_run(1000, function() return reason ~= nil end))
    assert(reason == "error" and tostring(detail):find("model exploded", 1, true))
    assert(closed_when_reported == 1, "terminal is restored before on_exit")
    assert(not rt.running)
end

-- Direct external dispatch() errors also restore the terminal and report "error".
do
    local term = fake_terminal()
    local reason, detail, closed_when_reported
    local rt = Runtime.new(term, model(function(_, msg)
        if msg.type == "external_boom" then error("dispatch exploded") end
    end), {
        loop = "external",
        input = "timer",
        on_exit = function(r, d)
            reason, detail, closed_when_reported = r, d, term.closed
        end,
    })
    rt:start()
    rt:dispatch({ type = "external_boom" })
    assert(reason == "error" and tostring(detail):find("dispatch exploded", 1, true))
    assert(closed_when_reported == 1, "terminal restored before on_exit on dispatch error")
    assert(not rt.running)
end

-- Without on_exit, an external dispatch() error still restores the terminal before re-raising.
do
    local term = fake_terminal()
    local rt = Runtime.new(term, model(function(_, msg)
        if msg.type == "external_boom" then error("unhandled dispatch") end
    end), { loop = "external", input = "timer" })
    rt:start()
    local ok, err = pcall(rt.dispatch, rt, { type = "external_boom" })
    assert(not ok and tostring(err):find("unhandled dispatch", 1, true))
    assert(term.closed == 1 and not rt.running)
end

-- Own loop: first-frame next_frame() must schedule even before start_input().
do
    local term = fake_terminal()
    local m = model()
    local steps = 0
    function m:next_frame()
        steps = steps + 1
        if steps == 1 then
            return 10
        end
    end
    local rt
    local orig_view = m.view
    function m:view(canvas)
        orig_view(self, canvas)
        if steps >= 1 then
            rt:quit()
        end
    end
    rt = Runtime.new(term, m, { signals = false, input = "timer" })
    local guard = uv.new_timer()
    local timed_out = false
    guard:start(500, 0, function() timed_out = true; rt:quit() end)
    rt:run()
    guard:close()
    assert(not timed_out, "own loop first-frame next_frame() must run")
    assert(term.presented >= 2, "rendered animation frame: " .. term.presented)
end

-- Delayed external dispatches arriving after quit()/close() are ignored.
do
    local term = fake_terminal()
    local m = model()
    local rt = Runtime.new(term, m, { loop = "external", input = "timer" })
    rt:start()
    local before_quit = #m.seen
    rt:quit()
    assert(rt.state == "closed" and not rt.running)
    rt:dispatch({ type = "late_tick" })
    rt:request_frame(0)
    assert(#m.seen == before_quit, "late dispatch must not reach model after quit")
end

-- External start() when init immediately quits closes terminal and reports once.
do
    local term = fake_terminal()
    local exits = {}
    local rt = Runtime.new(term, model(function(_, msg)
        if msg.type == "init" then
            return { function(r) r:quit() end }
        end
    end), {
        loop = "external",
        input = "timer",
        on_exit = function(r) exits[#exits + 1] = r end,
    })
    rt:start()
    assert(term.closed == 1 and term.presented == 0)
    assert(#exits == 1 and exits[1] == "quit")
    assert(rt.state == "closed" and not rt.running)
end

-- Explicit signals still work in external mode.
do
    local term = fake_terminal()
    local reason, detail
    local rt = Runtime.new(term, model(), {
        loop = "external",
        input = "timer",
        signals = { "sighup" },
        on_exit = function(r, d) reason, detail = r, d end,
    })
    rt:start()
    after(10, function() uv.kill(uv.os_getpid(), "sighup") end)
    assert(host_run(1000, function() return reason ~= nil end))
    assert(reason == "signal" and detail == "sighup" and term.closed == 1)
    assert(#rt.signal_handles == 0)
end

-- Watcher input: a readable notification pipe drives drain(), which re-arms
-- the watcher after reading every event.
local function watcher_terminal()
    local t = fake_terminal()
    local pipe = assert(uv.pipe({ nonblock = true }, { nonblock = true }))
    t.rearms, t.unwatched = 0, 0
    function t:watch_input() return pipe.read end
    function t:rearm_input()
        uv.fs_read(pipe.read, 64, -1)
        self.rearms = self.rearms + 1
        return true
    end
    function t:unwatch_input() self.unwatched = self.unwatched + 1 end
    function t:push(event)
        self.events[#self.events + 1] = event
        uv.fs_write(pipe.write, "x", -1)
    end
    function t:release()
        uv.fs_close(pipe.read)
        uv.fs_close(pipe.write)
    end
    return t
end

do
    local term = watcher_terminal()
    local m = model()
    local reason
    local rt = Runtime.new(term, m, { loop = "external", on_exit = function(r) reason = r end })
    rt:start()
    assert(rt.active_input == "watcher", "auto picks the watcher when poll is unavailable")
    after(20, function()
        term:push({ type = "text", text = "a" })
        term:push({ type = "text", text = "b" })
    end)
    assert(host_run(1000, function() return #m.seen >= 3 end))
    assert(m.seen[2] == "text" and m.seen[3] == "text")
    assert(term.rearms >= 2, "drain re-arms the watcher")
    rt:quit()
    assert(reason == "quit" and term.unwatched == 1 and term.closed == 1)
    term:release()
end

do
    local term = fake_terminal()
    local rt = Runtime.new(term, model(), { loop = "external", input = "watcher" })
    local ok, err = pcall(rt.start, rt)
    assert(not ok and tostring(err):find("watch_input", 1, true))
    assert(term.closed == 1, "a failed start restores the terminal")
end

-- Canvas text snapshots skip wide-character continuations.
do
    local c = Canvas.new(6, 2)
    c:text(0, 0, "中a")
    c:text(1, 1, "ok")
    assert(c:row_text(0) == "中a   ", "[" .. c:row_text(0) .. "]")
    assert(c:to_text() == "中a   \n ok   ")
    assert(c:row_text(5) == nil)
end

-- 256 colors keep the hue of dark saturated colors.
do
    local e = ColorEncoder.new({ mode = "256", env = {} })
    assert(e:encode(Color.rgb(14, 66, 30)) == 22, "dark green stays green")
    assert(e:encode(Color.rgb(92, 24, 24)) == 52, "dark red stays red")
    assert(e:encode(Color.rgb(30, 30, 30)) == 234, "gray stays gray")
    assert(e:encode(Color.rgb(28, 32, 44)) == 234, "near-gray uses the gray ramp")
end

uv.run()
print("embedding: ok")
