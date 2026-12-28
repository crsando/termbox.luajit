-- The C binding on a real pseudo terminal: ownership across Lua states, the
-- input watcher, stdio redirection, incremental present and the automatic
-- restore paths (__gc on lua_close, atexit). No real terminal is needed.
package.path = "./lib/?.lua;./lib/?/init.lua;" .. package.path

local ffi = require("ffi")
local bit = require("bit")
local uv = require("luv")
local native = require("termbox_c")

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
int close(int fd);
int dup2(int oldfd, int newfd);
int fork(void);
int setsid(void);
int waitpid(int pid, int *status, int options);
void _exit(int status);
struct rlimit { uint64_t rlim_cur; uint64_t rlim_max; };
int getrlimit(int resource, struct rlimit *rlp);
int setrlimit(int resource, const struct rlimit *rlp);
struct ctp_winsize { unsigned short row, col, xpixel, ypixel; };
]]

local OSX = ffi.os == "OSX"
local O_RDWR, O_NOCTTY = 2, OSX and 0x20000 or 0x100
local F_GETFL, F_SETFL, O_NONBLOCK = 3, 4, OSX and 0x4 or 0x800
local TIOCSWINSZ = OSX and 0x80087467ULL or 0x5414ULL
local TIOCSCTTY = OSX and 0x20007461ULL or 0x540EULL
local RLIMIT_NOFILE = OSX and 8 or 7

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
        local native = require("termbox_c")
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

-- module must not pollute the global namespace
assert(_G.termbox_c == nil, "require('termbox_c') must not set _G.termbox_c")

-- High fd (>= FD_SETSIZE = 1024): verifies unlimited select on macOS and poll on Linux.
do
    local rl = ffi.new("struct rlimit")
    if ffi.C.getrlimit(RLIMIT_NOFILE, rl) == 0 then
        local target = 1100
        if tonumber(rl.rlim_cur) <= target and tonumber(rl.rlim_max) > target then
            rl.rlim_cur = target + 16
            ffi.C.setrlimit(RLIMIT_NOFILE, rl)
        end
        if ffi.C.getrlimit(RLIMIT_NOFILE, rl) == 0 and tonumber(rl.rlim_cur) > target then
            local p = assert(uv.pipe({ nonblock = true }, { nonblock = true }))
            local high_fd = ffi.C.dup2(p.read, target)
            assert(high_fd == target, "dup2 to high fd")
            assert(native.wait_readable(0, high_fd) == false)
            uv.fs_write(p.write, "x", -1)
            assert(native.wait_readable(100, high_fd) == high_fd, "high fd readable")
            ffi.C.close(high_fd)
            uv.fs_close(p.read)
            uv.fs_close(p.write)
        end
    end
end

-- Run before spawning any threads: fork a child with a real controlling
-- /dev/tty so native.init() (no path) + watch_input() is verified against
-- /dev/tty itself (macOS poll(2) returns POLLNVAL on /dev/tty).
do
    local m, s, keep = open_pty(40, 10)
    local pid = ffi.C.fork()
    assert(pid >= 0, "fork")
    if pid == 0 then
        ffi.C.close(m)
        ffi.C.close(keep)
        assert(ffi.C.setsid() >= 0)
        local ctty = ffi.C.open(s, O_RDWR)
        assert(ctty >= 0)
        ffi.C.ioctl(ctty, TIOCSCTTY, ffi.cast("void*", 0))
        assert(native.init() == 0)
        local wfd = assert(native.watch_input())
        -- Wait for a keystroke via /dev/tty watcher; fail immediately if watcher errored.
        assert(native.wait_readable(2000, wfd) == wfd)
        local ev = native.poll(0)
        assert(ev and ev.type == "key" and ev.ch == string.byte("z"))
        assert(native.input_rearm())
        assert(native.shutdown() == 0)
        ffi.C.close(ctty)
        ffi.C._exit(0)
    end
    -- Drain init sequence, send 'z', keep draining until child exits cleanly.
    uv.sleep(50)
    drain(m)
    type_in(m, "z")
    local status = ffi.new("int[1]")
    local deadline = uv.hrtime() + 3e9
    local waited = 0
    while uv.hrtime() < deadline do
        drain(m)
        waited = ffi.C.waitpid(pid, status, 1) -- WNOHANG
        if waited ~= 0 then break end
        uv.sleep(10)
    end
    assert(waited == pid, "child /dev/tty watcher timed out")
    assert(status[0] == 0, "child /dev/tty watcher failed with status " .. tostring(status[0]))
    ffi.C.close(keep)
    ffi.C.close(m)
end

local master, slave, slave_fd = open_pty(40, 10)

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
    local native = require("termbox_c")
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
    local Terminal = require("termbox.terminal")
    local Canvas = require("termbox.canvas")
    local term = setmetatable({
        colors = require("termbox.color_encoder").new({ mode = "256", env = {} }),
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

    -- Host VM redirects stdio before TUI VM initializes (ctpboard entry.lua + board.lua pattern).
    local ok_host, created_host = native.redirect_stdio(log)
    assert(ok_host == true and created_host == true)
    io.stderr:write("from host before init\n")

    local handoff_probe = os.tmpname()
    capture(master, function()
        in_other_state(string.format([[
            local native = require("termbox_c")
            local ok_r, created = native.redirect_stdio(%q)
            local rv = native.init(%q)
            io.stderr:write("from tui vm\n")
            local shut = native.shutdown()
            local f = io.open(%q, "w")
            f:write(tostring(ok_r), "|", tostring(created), "|", tostring(rv), "|", tostring(shut))
            f:close()
        ]], log, slave, handoff_probe))
    end)
    local hp = io.open(handoff_probe)
    local hp_got = hp:read("*a")
    hp:close()
    os.remove(handoff_probe)
    assert(hp_got == "true|false|0|0", "host+tui stdio handoff: " .. hp_got)

    -- After TUI shutdown, stdio is restored so a new redirect creates fresh backups.
    local ok_again, created_again = native.redirect_stdio(log)
    assert(ok_again == true and created_again == true)
    assert(native.restore_stdio())

    text = io.open(log):read("*a")
    assert(text:find("from host before init", 1, true))
    assert(text:find("from tui vm", 1, true))
    assert(native.redirect_stdio("/nonexistent/dir/x.log") == nil)

    -- If owner did NOT redirect stdio, another VM cannot hijack stdio while owner holds terminal.
    assert(native.init(slave) == 0)
    local hijack_probe = os.tmpname()
    in_other_state(string.format([[
        local native = require("termbox_c")
        local ok_redir = pcall(native.redirect_stdio, %q)
        local f = io.open(%q, "w")
        f:write(tostring(ok_redir))
        f:close()
    ]], log, hijack_probe))
    local hj = io.open(hijack_probe)
    local hj_got = hj:read("*a")
    hj:close()
    os.remove(hijack_probe)
    assert(hj_got == "false", "non-owner must not hijack unredirected stdio: " .. hj_got)
    capture(master, function()
        assert(native.shutdown() == 0)
    end)

    -- A state that only redirected stdio restores it in __gc when no VM owns the terminal.
    in_other_state(string.format([[
        local native = require("termbox_c")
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
            local native = require("termbox_c")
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
        local native = require("termbox_c")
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
