-- The C binding on a real pseudo terminal: ownership across Lua states, the
-- input watcher, stdio redirection, incremental present and the automatic
-- restore paths (__gc on lua_close, atexit). No real terminal is needed.
package.path = "./lib/?.lua;./lib/?/init.lua;" .. package.path

local ffi = require("ffi")
local bit = require("bit")
local uv = require("luv")
local native = require("ltermbox")

ffi.cdef [[
int posix_openpt(int flags);
int open(const char *path, int flags, ...);
int grantpt(int fd);
int unlockpt(int fd);
char *ptsname(int fd);
int ioctl(int fd, unsigned long request, ...);
int setenv(const char *name, const char *value, int overwrite);
int fcntl(int fd, int cmd, ...);
long read(int fd, void *buf, size_t n);
long write(int fd, const void *buf, size_t n);
struct ctp_winsize { unsigned short row, col, xpixel, ypixel; };
]]

local OSX = ffi.os == "OSX"
local O_RDWR, O_NOCTTY = 2, OSX and 0x20000 or 0x100
local F_GETFL, F_SETFL, O_NONBLOCK = 3, 4, OSX and 0x4 or 0x800
local TIOCSWINSZ = OSX and 0x80087467ULL or 0x5414ULL

ffi.C.setenv("TERM", "xterm-256color", 1)

local function open_pty(cols, rows)
    local master = ffi.C.posix_openpt(bit.bor(O_RDWR, O_NOCTTY))
    assert(master >= 0, "posix_openpt")
    assert(ffi.C.grantpt(master) == 0 and ffi.C.unlockpt(master) == 0)
    local flags = ffi.C.fcntl(master, F_GETFL)
    ffi.C.fcntl(master, F_SETFL, ffi.new("int", bit.bor(flags, O_NONBLOCK)))
    local path = ffi.string(ffi.C.ptsname(master))
    -- keep the slave open for the whole test: the window size lives on it
    -- and the pty must not hang up when termbox closes its descriptor
    local keep = ffi.C.open(path, bit.bor(O_RDWR, O_NOCTTY))
    assert(keep >= 0, "open " .. path)
    local ws = ffi.new("struct ctp_winsize", rows, cols, 0, 0)
    assert(ffi.C.ioctl(keep, TIOCSWINSZ, ws) == 0, "TIOCSWINSZ")
    return master, path, keep
end

local function resize(fd, cols, rows)
    local ws = ffi.new("struct ctp_winsize", rows, cols, 0, 0)
    assert(ffi.C.ioctl(fd, TIOCSWINSZ, ws) == 0)
end

-- Everything termbox wrote to the pty so far (keeps the pty from filling up).
local function drain(master)
    local buf = ffi.new("char[65536]")
    local out = {}
    while true do
        local n = ffi.C.read(master, buf, 65536)
        if n <= 0 then break end
        out[#out + 1] = ffi.string(buf, n)
    end
    return table.concat(out)
end

-- Run fn while another thread keeps reading the pty: tb_shutdown waits in
-- tcsetattr until the output was read, so the reader must not be fn's thread.
local function capture(master, fn)
    local out = os.tmpname()
    local stop = assert(uv.pipe())
    local reader = uv.new_thread(function(cpath, master_fd, stop_fd, path)
        package.cpath = cpath
        local ffi = require("ffi")
        local native = require("ltermbox")
        ffi.cdef("long read(int fd, void *buf, size_t n);")
        local buf = ffi.new("char[65536]")
        local f = io.open(path, "wb")
        while true do
            local ready = { native.wait_readable(20, master_fd, stop_fd) }
            local stopping = false
            for _, fd in ipairs(ready) do
                if fd == stop_fd then stopping = true end
            end
            while true do
                local n = ffi.C.read(master_fd, buf, 65536)
                if n <= 0 then break end
                f:write(ffi.string(buf, n))
            end
            if stopping then break end
        end
        f:close()
    end, package.cpath, master, stop.read, out)
    local ok, err = pcall(fn)
    uv.sleep(30)
    uv.fs_write(stop.write, "x", -1)
    reader:join()
    uv.fs_close(stop.read)
    uv.fs_close(stop.write)
    local f = io.open(out, "rb")
    local text = f:read("*a")
    f:close()
    os.remove(out)
    assert(ok, err)
    return text
end

local function type_in(master, s)
    assert(ffi.C.write(master, s, #s) == #s)
end

local master, slave, slave_fd = open_pty(40, 10)

-- module must not pollute the global namespace
assert(_G.ltermbox == nil, "require('ltermbox') must not set _G.ltermbox")

-- init on a given tty; the calling Lua state becomes the owner
assert(native.owner() == nil)
assert(native.init(slave) == 0, "init on " .. slave)
assert(native.owner() == "self")
assert(native.width() == 40 and native.height() == 10)
assert(native.init(slave) == -3, "a second init is TB_ERR_INIT_ALREADY")
drain(master)

-- Another Lua state in the same process (as a service.lua service would be)
-- sees the terminal as taken and cannot draw on it.
local function in_other_state(code)
    local result
    local thread = uv.new_thread(function(cpath, path, src)
        package.cpath, package.path = cpath, path
        return assert(loadstring(src))()
    end, package.cpath, package.path, code)
    thread:join()
    return result
end

local probe = os.tmpname()
in_other_state(string.format([[
    local native = require("ltermbox")
    local f = io.open(%q, "w")
    local ok, err = pcall(native.present)
    f:write(tostring(native.owner()), "|", tostring(ok), "|", tostring(err), "|")
    ok = pcall(native.set_cell, 0, 0, "x", 0, 0)
    f:write(tostring(ok), "|", tostring(native.init()), "|", tostring(native.width()))
    f:close()
]], probe))
local f = io.open(probe)
local got = f:read("*a")
f:close()
local owner, ok_present, err_present, ok_cell, other_init, other_width = got:match(
    "^(.-)|(.-)|(.-)|(.-)|(.-)|(.-)$")
assert(owner == "other", got)
assert(ok_present == "false" and err_present:find("owned by another Lua state", 1, true), got)
assert(ok_cell == "false", got)
assert(other_init == "-3", got)
assert(other_width == "40", "read-only calls stay available: " .. got)
assert(native.owner() == "self", "the other state's __gc must not touch our terminal")

-- Incremental present: unchanged cells are not handed to termbox again.
do
    local Terminal = require("tui.terminal")
    local Canvas = require("tui.canvas")
    local term = setmetatable({
        colors = require("tui.color_encoder").new({ mode = "256", env = {} }),
        closed = false,
    }, Terminal)
    local calls = 0
    local real = native.set_cell
    native.set_cell = function(...)
        calls = calls + 1
        return real(...)
    end
    local canvas = Canvas.new(40, 10)
    canvas:text(0, 0, "hello 中文", { fg = "white", bg = "red" })
    term:present(canvas)
    assert(calls == 400, "first frame writes every cell: " .. calls)
    calls = 0
    term:present(canvas)
    assert(calls == 0, "identical frame writes nothing: " .. calls)
    canvas:text(0, 1, "x")
    term:present(canvas)
    assert(calls == 1, "one changed cell: " .. calls)
    calls = 0
    local wide = Canvas.new(40, 10)
    wide:text(0, 0, "hello 中文", { fg = "white", bg = "red" })
    wide:text(0, 1, "x")
    wide:text(2, 2, "宽")
    term:present(wide)
    assert(calls == 2, "a wide character and its continuation: " .. calls)
    calls = 0
    term:invalidate()
    term:present(wide)
    assert(calls == 400, "invalidate forces a full frame")
    native.set_cell = real
    drain(master)
end

-- The watcher wakes the host through a pipe and waits to be re-armed.
do
    local fd = assert(native.watch_input())
    assert(native.watch_input() == fd, "watch_input is idempotent")
    assert(native.wait_readable(100, fd) == false, "idle: no notification")

    type_in(master, "a")
    assert(native.wait_readable(1000, fd) == fd, "input notifies")
    local ev = native.poll(0)
    assert(ev and ev.type == "key" and ev.ch == string.byte("a"))
    assert(native.input_rearm())
    assert(native.wait_readable(100, fd) == false, "re-armed and idle again")

    -- input that lands before re-arming is not lost
    type_in(master, "b")
    assert(native.wait_readable(1000, fd) == fd)
    assert(native.poll(0).ch == string.byte("b"))
    type_in(master, "c")
    uv.sleep(20)
    assert(native.input_rearm())
    assert(native.wait_readable(1000, fd) == fd, "pending input notifies at once")
    assert(native.poll(0).ch == string.byte("c"))
    assert(native.input_rearm())

    -- a resize notifies as well (SIGWINCH is handled by another thread)
    resize(slave_fd, 50, 12)
    uv.kill(uv.os_getpid(), "sigwinch")
    assert(native.wait_readable(1000, fd) == fd, "resize notifies")
    local seen_resize = false
    for _ = 1, 5 do
        local e = native.poll(0)
        if e and e.type == "resize" then seen_resize = true end
    end
    assert(seen_resize and native.width() == 50 and native.height() == 12)
    assert(native.input_rearm())

    assert(native.unwatch_input())
    local ok_rearm, rearm_err = native.input_rearm()
    assert(ok_rearm == nil and rearm_err:find("not running", 1, true))
end

-- shutdown restores the terminal and stops a running watcher
do
    assert(native.watch_input())
    drain(master)
    local out = capture(master, function()
        assert(native.shutdown() == 0)
    end)
    assert(native.owner() == nil)
    assert(out:find("\27[?1049l", 1, true), "leaves the alternate screen")
    assert(native.input_rearm() == nil, "watcher stopped with the terminal")
end

-- stdio redirection; shutdown gives fd 1/2 back
do
    local log = os.tmpname()
    assert(native.redirect_stdio(log))
    io.stderr:write("to the log\n")
    io.stdout:write("stdout too\n")
    assert(native.restore_stdio())
    local text = io.open(log):read("*a")
    assert(text == "to the log\nstdout too\n", text)

    assert(native.redirect_stdio(log))
    assert(native.init(slave) == 0)
    io.stderr:write("while drawing\n")

    -- Another Lua state cannot touch stdio redirection while we own the terminal.
    local stdio_probe = os.tmpname()
    in_other_state(string.format([[
        local native = require("ltermbox")
        local ok_redir = pcall(native.redirect_stdio, %q)
        local ok_restore = pcall(native.restore_stdio)
        local f = io.open(%q, "w")
        f:write(tostring(ok_redir), "|", tostring(ok_restore))
        f:close()
    ]], log, stdio_probe))
    local sp = io.open(stdio_probe)
    local sp_got = sp:read("*a")
    sp:close()
    os.remove(stdio_probe)
    assert(sp_got == "false|false", "other state must not alter stdio: " .. sp_got)

    io.stderr:write("still redirected\n")
    capture(master, function()
        assert(native.shutdown() == 0)
    end)
    io.stderr:flush()
    text = io.open(log):read("*a")
    assert(text:find("while drawing", 1, true))
    assert(text:find("still redirected", 1, true))
    assert(native.redirect_stdio("/nonexistent/dir/x.log") == nil)

    -- A state that only redirected stdio restores it in __gc when closed.
    in_other_state(string.format([[
        local native = require("ltermbox")
        assert(native.redirect_stdio(%q))
        io.stderr:write("gc stdio\n")
    ]], log))
    local ok_after_gc, created_after_gc = native.redirect_stdio(log)
    assert(ok_after_gc == true and created_after_gc == true, "stdio restored on non-owner __gc")
    assert(native.restore_stdio())
    os.remove(log)
    drain(master)
end

-- A Lua state that owns the terminal and is closed without shutdown (a
-- service stopped without running quit) restores it from __gc.
do
    local out = capture(master, function()
        in_other_state(string.format([[
            local native = require("ltermbox")
            assert(native.init(%q) == 0)
            assert(native.watch_input())
            -- no shutdown: the state is closed when the thread ends
        ]], slave))
    end)
    assert(native.owner() == nil, "__gc released the terminal")
    assert(out:find("\27[?1049l", 1, true), "__gc restored the terminal")
    capture(master, function()
        assert(native.init(slave) == 0, "and it can be taken again")
        assert(native.shutdown() == 0)
    end)
end

-- os.exit without shutdown: the atexit hook restores the terminal.
do
    local child = os.tmpname()
    local cf = io.open(child, "w")
    cf:write(string.format([[
        package.cpath = %q
        local native = require("ltermbox")
        assert(native.init(%q) == 0)
        assert(native.watch_input())
        os.exit(0)
    ]], package.cpath, slave))
    cf:close()
    drain(master)
    local rc
    local out = capture(master, function()
        rc = os.execute("TERM=xterm-256color luajit " .. child)
    end)
    os.remove(child)
    assert(rc == 0 or rc == true, "child exit status " .. tostring(rc))
    assert(out:find("\27[?1049l", 1, true), "atexit restored the terminal")
end

os.remove(probe)
print("native: ok")
io.stdout:flush()
-- Exit without lua_close: this luv build crashes in loop_gc at lua_close
-- once uv.new_thread() has been used, even in a two-line script.
os.exit(0)
