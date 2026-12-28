/* dladdr() needs these on glibc and on macOS once _XOPEN_SOURCE is set. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#ifndef _DARWIN_UNLIMITED_SELECT
#define _DARWIN_UNLIMITED_SELECT
#endif
#define TB_OPT_ATTR_W 32
#define TB_IMPL
#include "termbox.h"
#include <lua.h>
#include <lauxlib.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#ifdef __APPLE__
#include <sys/select.h>
#else
#include <poll.h>
#endif
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/*
 * Process-wide state. termbox_c.so is loaded once per process, so termbox's
 * globals are shared by every Lua VM that requires it (e.g. several
 * service.lua services). Each VM gets its own state userdata, passed to every
 * exported function as upvalue 1; the VM whose init() succeeded owns the
 * terminal and only it may draw, poll or shut down. See docs/embedding.md.
 */
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static void *g_owner = NULL;      /* state userdata of the owning VM */
static void *g_stdio_owner = NULL;
static int g_atexit_set = 0;

static int g_saved_stdout = -1;   /* redirect_stdio backups */
static int g_saved_stderr = -1;

static pthread_t g_watch_thread;
static int g_watching = 0;
static int g_notify[2] = { -1, -1 };  /* watcher -> host: "input is ready" */
static int g_ctrl[2] = { -1, -1 };    /* host -> watcher: 'a' re-arm, 'q' quit */
static int g_watch_fds[2] = { -1, -1 };
static int g_watch_error = 0;

#define STATE(L) lua_touserdata((L), lua_upvalueindex(1))

static void *owner_get(void) {
    return __atomic_load_n(&g_owner, __ATOMIC_ACQUIRE);
}

static void owner_set(void *state) {
    __atomic_store_n(&g_owner, state, __ATOMIC_RELEASE);
}

static void check_owner(lua_State *L) {
    void *owner = owner_get();

    if (owner != NULL && owner != STATE(L)) {
        luaL_error(L, "terminal is owned by another Lua state");
    }
}

static void lock_for_owner(lua_State *L) {
    void *owner;

    pthread_mutex_lock(&g_lock);
    owner = owner_get();

    if (owner != NULL && owner != STATE(L)) {
        pthread_mutex_unlock(&g_lock);
        luaL_error(L, "terminal is owned by another Lua state");
    }
}

static void set_watch_error(int err) {
    __atomic_store_n(&g_watch_error, err, __ATOMIC_RELEASE);
}

static int get_watch_error(void) {
    return __atomic_load_n(&g_watch_error, __ATOMIC_ACQUIRE);
}

static void close_fd(int *fd) {
    if (*fd >= 0) {
        close(*fd);
        *fd = -1;
    }
}

static void set_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD);

    if (flags >= 0) {
        fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
    }
}

/* -------------------------------------------------------------- stdio -- */

static int redirect_stdio_locked(const char *path, void *state, int *created, int *err) {
    int fd;

    *created = 0;

    /* Process-wide and idempotent: if the host (e.g. root service) already
     * redirected fd 1/2 before starting the TUI service, leave it alone and
     * report created = 0 so a failed init() will not undo the host's log. */
    if (g_saved_stdout >= 0) {
        return 0;
    }

    fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);

    if (fd < 0) {
        *err = errno;
        return -1;
    }

    fflush(stdout);
    fflush(stderr);
    g_saved_stdout = dup(STDOUT_FILENO);
    g_saved_stderr = dup(STDERR_FILENO);

    if (g_saved_stdout < 0 || g_saved_stderr < 0) {
        *err = errno;
        close_fd(&g_saved_stdout);
        close_fd(&g_saved_stderr);
        close(fd);
        return -1;
    }

    set_cloexec(g_saved_stdout);
    set_cloexec(g_saved_stderr);
    dup2(fd, STDOUT_FILENO);
    dup2(fd, STDERR_FILENO);
    close(fd);
    g_stdio_owner = state;
    *created = 1;
    return 0;
}

static void restore_stdio_locked(void) {
    if (g_saved_stdout < 0) {
        g_stdio_owner = NULL;
        return;
    }

    fflush(stdout);
    fflush(stderr);
    dup2(g_saved_stdout, STDOUT_FILENO);
    dup2(g_saved_stderr, STDERR_FILENO);
    close_fd(&g_saved_stdout);
    close_fd(&g_saved_stderr);
    g_stdio_owner = NULL;
}

/* ------------------------------------------------------------ watcher -- */

/*
 * Wait until one or more fds become readable.
 *
 * Returns >0 (count ready, ready[i] = 1/0), 0 (timeout or EINTR), or -1
 * (error stored in *err_out).
 *
 * macOS poll(2) returns POLLNVAL on /dev/tty, so Darwin uses select(2) with
 * _DARWIN_UNLIMITED_SELECT and a heap fd_set when maxfd >= FD_SETSIZE.
 * Other platforms use poll(2) directly.
 */
static int wait_fds_readable(
    const int *fds,
    int count,
    int timeout_ms,
    unsigned char *ready,
    int *err_out
) {
    int i;
    int ready_count = 0;

    for (i = 0; i < count; ++i) {
        ready[i] = 0;
    }

#ifdef __APPLE__
    {
        int maxfd = -1;
        fd_set stack_set;
        fd_set *set = &stack_set;
        struct timeval tv;
        int rv;

        for (i = 0; i < count; ++i) {
            if (fds[i] > maxfd) {
                maxfd = fds[i];
            }
        }

        if (maxfd >= FD_SETSIZE) {
            size_t word_bits = 8 * sizeof(stack_set.fds_bits[0]);
            size_t bytes = ((size_t)maxfd / word_bits + 1)
                * sizeof(stack_set.fds_bits[0]);

            if (bytes < sizeof(fd_set)) {
                bytes = sizeof(fd_set);
            }

            set = (fd_set *)calloc(1, bytes);

            if (!set) {
                *err_out = ENOMEM;
                return -1;
            }
        } else {
            FD_ZERO(set);
        }

        for (i = 0; i < count; ++i) {
            if (fds[i] >= 0) {
                FD_SET(fds[i], set);
            }
        }

        if (timeout_ms >= 0) {
            tv.tv_sec = timeout_ms / 1000;
            tv.tv_usec = (timeout_ms % 1000) * 1000;
        }

        rv = select(maxfd + 1, set, NULL, NULL, timeout_ms < 0 ? NULL : &tv);

        if (rv < 0) {
            int err = errno;

            if (set != &stack_set) {
                free(set);
            }

            if (err == EINTR) {
                return 0;
            }

            *err_out = err;
            return -1;
        }

        for (i = 0; i < count; ++i) {
            if (fds[i] >= 0 && FD_ISSET(fds[i], set)) {
                ready[i] = 1;
                ++ready_count;
            }
        }

        if (set != &stack_set) {
            free(set);
        }

        return ready_count;
    }
#else
    {
        struct pollfd stack_pfds[16];
        struct pollfd *pfds = stack_pfds;
        int rv;

        if (count > 16) {
            pfds = (struct pollfd *)malloc((size_t)count * sizeof(*pfds));

            if (!pfds) {
                *err_out = ENOMEM;
                return -1;
            }
        }

        for (i = 0; i < count; ++i) {
            pfds[i].fd = fds[i];
            pfds[i].events = POLLIN;
            pfds[i].revents = 0;
        }

        rv = poll(pfds, (nfds_t)count, timeout_ms < 0 ? -1 : timeout_ms);

        if (rv < 0) {
            int err = errno;

            if (pfds != stack_pfds) {
                free(pfds);
            }

            if (err == EINTR) {
                return 0;
            }

            *err_out = err;
            return -1;
        }

        for (i = 0; i < count; ++i) {
            if (pfds[i].fd >= 0 && (pfds[i].revents & POLLNVAL)) {
                if (pfds != stack_pfds) {
                    free(pfds);
                }

                *err_out = EBADF;
                return -1;
            }
        }

        for (i = 0; i < count; ++i) {
            if (pfds[i].fd >= 0 && (pfds[i].revents & (POLLIN | POLLHUP | POLLERR))) {
                ready[i] = 1;
                ++ready_count;
            }
        }

        if (pfds != stack_pfds) {
            free(pfds);
        }

        return ready_count;
    }
#endif
}

/*
 * The watcher thread only waits for readiness on the tty and resize
 * descriptors; it never reads them (termbox is not thread safe). When one
 * becomes readable it writes a byte to g_notify and waits for the host to
 * re-arm it after draining the events, so a slow host never makes it spin.
 */
static void *watch_main(void *arg) {
    int fds[3];
    int ctrl = g_ctrl[0];
    int notify = g_notify[1];
    int armed = 1;
    char c;
    (void)arg;

    fds[0] = ctrl;
    fds[1] = g_watch_fds[0];
    fds[2] = g_watch_fds[1];

    for (;;) {
        if (!armed) {
            ssize_t n = read(ctrl, &c, 1);

            if (n < 0 && errno == EINTR) {
                continue;
            }

            if (n <= 0 || c == 'q') {
                break;
            }

            armed = 1;
            continue;
        }

        unsigned char ready[3];
        int err = 0;
        int rv = wait_fds_readable(fds, 3, -1, ready, &err);

        if (rv < 0) {
            set_watch_error(err);
            c = 'e';
            (void)write(notify, &c, 1);
            break;
        }

        if (rv == 0) {
            continue;
        }

        if (ready[0]) {
            ssize_t n = read(ctrl, &c, 1);

            if (n <= 0 || c == 'q') {
                break;
            }
            /* a stray 'a' while armed: nothing to do */
        }

        if (ready[1] || ready[2]) {
            c = 'x';
            (void)write(notify, &c, 1);
            armed = 0;
        }
    }

    return NULL;
}

static void stop_watch_locked(void) {
    char c = 'q';

    if (!g_watching) {
        return;
    }

    (void)write(g_ctrl[1], &c, 1);
    close_fd(&g_ctrl[1]);
    pthread_join(g_watch_thread, NULL);
    g_watching = 0;
    close_fd(&g_notify[0]);
    close_fd(&g_notify[1]);
    close_fd(&g_ctrl[0]);
}

static int start_watch_locked(int ttyfd, int resizefd, int *err) {
    sigset_t all;
    sigset_t old;
    int flags;
    int rv;

    if (pipe(g_notify) != 0 || pipe(g_ctrl) != 0) {
        *err = errno;
        close_fd(&g_notify[0]);
        close_fd(&g_notify[1]);
        return -1;
    }

    set_cloexec(g_notify[0]);
    set_cloexec(g_notify[1]);
    set_cloexec(g_ctrl[0]);
    set_cloexec(g_ctrl[1]);
    flags = fcntl(g_notify[0], F_GETFL);
    if (flags >= 0) {
        fcntl(g_notify[0], F_SETFL, flags | O_NONBLOCK);
    }
    flags = fcntl(g_ctrl[1], F_GETFL);
    if (flags >= 0) {
        fcntl(g_ctrl[1], F_SETFL, flags | O_NONBLOCK);
    }

    g_watch_fds[0] = ttyfd;
    g_watch_fds[1] = resizefd;
    set_watch_error(0);

    /* The thread inherits a fully blocked mask: signals go to other threads. */
    sigfillset(&all);
    pthread_sigmask(SIG_BLOCK, &all, &old);
    rv = pthread_create(&g_watch_thread, NULL, watch_main, NULL);
    pthread_sigmask(SIG_SETMASK, &old, NULL);

    if (rv != 0) {
        *err = rv;
        close_fd(&g_notify[0]);
        close_fd(&g_notify[1]);
        close_fd(&g_ctrl[0]);
        close_fd(&g_ctrl[1]);
        return -1;
    }

    g_watching = 1;
    return 0;
}

/* ------------------------------------------------- lifecycle / restore -- */

/* Stop the watcher, shut termbox down and give fd 1/2 back. Caller holds g_lock. */
static int restore_all_locked(void) {
    int rv;

    stop_watch_locked();
    rv = tb_shutdown();
    owner_set(NULL);
    restore_stdio_locked();
    return rv;
}

static void restore_at_exit(void) {
    /* Another thread may hold g_lock while the process exits (e.g. stuck in
     * shutdown): if we cannot acquire the lock, skip pthread_join to avoid
     * UB and only perform best-effort terminal + stdio restoration. */
    if (pthread_mutex_trylock(&g_lock) == 0) {
        if (owner_get() != NULL) {
            restore_all_locked();
        } else {
            restore_stdio_locked();
        }

        pthread_mutex_unlock(&g_lock);
        return;
    }

    if (owner_get() != NULL) {
        (void)tb_shutdown();
        owner_set(NULL);
    }

    restore_stdio_locked();
}

/* __gc of a VM's state: runs on lua_close, also when a service is stopped
 * without running its quit command. */
static int state_gc(lua_State *L) {
    void *state = lua_touserdata(L, 1);
    void *owner;

    pthread_mutex_lock(&g_lock);
    owner = owner_get();

    if (owner == state) {
        restore_all_locked();
    } else if (owner == NULL && g_stdio_owner == state) {
        restore_stdio_locked();
    }

    pthread_mutex_unlock(&g_lock);
    return 0;
}

/* init([tty_path]) -> status */
static int l_init(lua_State *L) {
    const char *path = luaL_optstring(L, 1, NULL);
    int rv;

    pthread_mutex_lock(&g_lock);
    rv = path ? tb_init_file(path) : tb_init();

    if (rv == TB_OK) {
        owner_set(STATE(L));

        if (!g_atexit_set) {
            g_atexit_set = 1;
            atexit(restore_at_exit);
        }
    }

    pthread_mutex_unlock(&g_lock);
    lua_pushinteger(L, rv);
    return 1;
}

static int l_shutdown(lua_State *L) {
    int rv;

    lock_for_owner(L);
    rv = restore_all_locked();
    pthread_mutex_unlock(&g_lock);
    lua_pushinteger(L, rv);
    return 1;
}

/* owner() -> "self" | "other" | nil */
static int l_owner(lua_State *L) {
    void *owner = owner_get();

    if (owner == NULL) {
        lua_pushnil(L);
    } else if (owner == STATE(L)) {
        lua_pushliteral(L, "self");
    } else {
        lua_pushliteral(L, "other");
    }

    return 1;
}

/* redirect_stdio(path) -> true, created | nil, message */
static int l_redirect_stdio(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    void *owner;
    int err = 0;
    int created = 0;
    int rv;

    pthread_mutex_lock(&g_lock);
    owner = owner_get();

    /* Already redirected: idempotent no-op even across VMs (host + TUI).
     * Not yet redirected: do not let a non-owner VM hijack stdio while
     * another VM actively owns the terminal. */
    if (g_saved_stdout < 0 && owner != NULL && owner != STATE(L)) {
        pthread_mutex_unlock(&g_lock);
        return luaL_error(L, "terminal is owned by another Lua state");
    }

    rv = redirect_stdio_locked(path, STATE(L), &created, &err);

    if (rv == 0 && !g_atexit_set) {
        g_atexit_set = 1;
        atexit(restore_at_exit);
    }

    pthread_mutex_unlock(&g_lock);

    if (rv != 0) {
        lua_pushnil(L);
        lua_pushfstring(L, "redirect stdio to %s: %s", path, strerror(err));
        return 2;
    }

    lua_pushboolean(L, 1);
    lua_pushboolean(L, created);
    return 2;
}

static int l_restore_stdio(lua_State *L) {
    pthread_mutex_lock(&g_lock);
    restore_stdio_locked();
    pthread_mutex_unlock(&g_lock);
    lua_pushboolean(L, 1);
    return 1;
}

/* watch_input() -> notify_fd | nil, message */
static int l_watch_input(lua_State *L) {
    int ttyfd = -1;
    int resizefd = -1;
    int err = 0;
    int notify_fd;
    int rv;

    lock_for_owner(L);

    if (g_watching) {
        notify_fd = g_notify[0];
        pthread_mutex_unlock(&g_lock);
        lua_pushinteger(L, notify_fd);
        return 1;
    }

    rv = tb_get_fds(&ttyfd, &resizefd);

    if (rv != TB_OK) {
        pthread_mutex_unlock(&g_lock);
        lua_pushnil(L);
        lua_pushfstring(L, "watch input: %s", tb_strerror(rv));
        return 2;
    }

    rv = start_watch_locked(ttyfd, resizefd, &err);
    notify_fd = g_notify[0];
    pthread_mutex_unlock(&g_lock);

    if (rv != 0) {
        lua_pushnil(L);
        lua_pushfstring(L, "watch input: %s", strerror(err));
        return 2;
    }

    lua_pushinteger(L, notify_fd);
    return 1;
}

/* input_rearm() -> true | nil, message: drain the notification and let the
 * watcher wait again. Call after reading every pending event. */
static int l_input_rearm(lua_State *L) {
    char buf[64];
    char c = 'a';
    int watch_err;

    lock_for_owner(L);

    if (!g_watching) {
        pthread_mutex_unlock(&g_lock);
        lua_pushnil(L);
        lua_pushliteral(L, "input watcher is not running");
        return 2;
    }

    for (;;) {
        ssize_t n = read(g_notify[0], buf, sizeof(buf));

        if (n > 0) {
            continue;
        }

        if (n < 0 && errno == EINTR) {
            continue;
        }

        break;
    }

    watch_err = get_watch_error();

    if (watch_err != 0) {
        pthread_mutex_unlock(&g_lock);
        lua_pushnil(L);
        lua_pushfstring(L, "input watcher failed: %s", strerror(watch_err));
        return 2;
    }

    (void)write(g_ctrl[1], &c, 1);
    pthread_mutex_unlock(&g_lock);
    lua_pushboolean(L, 1);
    return 1;
}

static int l_unwatch_input(lua_State *L) {
    lock_for_owner(L);
    stop_watch_locked();
    pthread_mutex_unlock(&g_lock);
    lua_pushboolean(L, 1);
    return 1;
}

static int l_width(lua_State *L) { lua_pushinteger(L, tb_width()); return 1; }
static int l_height(lua_State *L) { lua_pushinteger(L, tb_height()); return 1; }
static int l_clear(lua_State *L) { check_owner(L); lua_pushinteger(L, tb_clear()); return 1; }
static int l_present(lua_State *L) { check_owner(L); lua_pushinteger(L, tb_present()); return 1; }
static int l_set_cursor(lua_State *L) {
    check_owner(L);
    {
    int x = (int)luaL_checkinteger(L, 1);
    int y = (int)luaL_checkinteger(L, 2);

    lua_pushinteger(L, tb_set_cursor(x, y));
    return 1;
    }
}

static int l_hide_cursor(lua_State *L) {
    check_owner(L);
    lua_pushinteger(L, tb_hide_cursor());
    return 1;
}

static uintattr_t check_attr(lua_State *L, int index) {
    lua_Number value = luaL_checknumber(L, index);

    if (value != value
        || value < 0
        || value > (lua_Number)UINT32_MAX
        || value != (lua_Number)(uint32_t)value)
    {
        luaL_argerror(L, index, "attribute must be a 32-bit unsigned integer");
    }

    return (uintattr_t)value;
}

static int decode_utf8_codepoint(const char *s, size_t n, uint32_t *ch) {
    unsigned char lead;
    size_t length;
    size_t i;

    if (n == 0) {
        return 0;
    }

    lead = (unsigned char)s[0];

    if (lead < 0x80) {
        length = 1;
    } else if (lead >= 0xc2 && lead <= 0xdf) {
        length = 2;
    } else if (lead >= 0xe0 && lead <= 0xef) {
        length = 3;
    } else if (lead >= 0xf0 && lead <= 0xf4) {
        length = 4;
    } else {
        return 0;
    }

    if (n != length) {
        return 0;
    }

    for (i = 1; i < length; ++i) {
        unsigned char byte = (unsigned char)s[i];

        if ((byte & 0xc0) != 0x80) {
            return 0;
        }
    }

    if ((length == 3 && lead == 0xe0 && (unsigned char)s[1] < 0xa0)
        || (length == 3 && lead == 0xed && (unsigned char)s[1] >= 0xa0)
        || (length == 4 && lead == 0xf0 && (unsigned char)s[1] < 0x90)
        || (length == 4 && lead == 0xf4 && (unsigned char)s[1] >= 0x90))
    {
        return 0;
    }

    return tb_utf8_char_to_unicode(ch, s) == (int)length;
}

static int l_set_cell(lua_State *L) {
    check_owner(L);
    {
    int x = (int)luaL_checkinteger(L, 1), y = (int)luaL_checkinteger(L, 2);
    size_t n; const char *s = luaL_checklstring(L, 3, &n);
    uintattr_t fg = check_attr(L, 4), bg = check_attr(L, 5);
    uint32_t ch;
    uintattr_t attrs = 0;

    if (lua_toboolean(L, 6)) {
        attrs |= TB_BOLD;
    }

    if (lua_toboolean(L, 7)) {
        attrs |= TB_ITALIC;
    }

    if (!decode_utf8_codepoint(s, n, &ch)) {
        return luaL_argerror(L, 3, "cell must contain exactly one valid UTF-8 codepoint");
    }

    lua_pushinteger(L, tb_set_cell(x, y, ch, fg | attrs, bg));
    return 1;
    }
}

static int l_error_string(lua_State *L) {
    int code = (int)luaL_checkinteger(L, 1);

    lua_pushstring(L, tb_strerror(code));
    return 1;
}

static int l_wcwidth(lua_State *L) {
    lua_Number value = luaL_checknumber(L, 1);
    uint32_t ch;

    if (value != value
        || value < 0
        || value > 0x10ffff
        || value != (lua_Number)(uint32_t)value
        || (value >= 0xd800 && value <= 0xdfff))
    {
        return luaL_argerror(L, 1, "codepoint must be a valid Unicode scalar value");
    }

    ch = (uint32_t)value;
    lua_pushinteger(L, tb_wcwidth(ch));
    return 1;
}

static int l_get_fds(lua_State *L) {
    check_owner(L);
    {
    int ttyfd = -1;
    int resizefd = -1;
    int rv = tb_get_fds(&ttyfd, &resizefd);

    if (rv != TB_OK) {
        lua_pushnil(L);
        lua_pushinteger(L, rv);
        return 2;
    }

    lua_pushinteger(L, ttyfd);
    lua_pushinteger(L, resizefd);
    return 2;
    }
}

/*
 * wait_readable(timeout_ms, fd...) -> ready_fd... | false (timeout/EINTR)
 *                                  | nil, message
 *
 * Stateless descriptor readiness wait (unlimited select on macOS, poll elsewhere).
 */
static int l_wait_readable(lua_State *L) {
    int timeout = (int)luaL_checkinteger(L, 1);
    int count = lua_gettop(L) - 1;
    int stack_fds[16];
    unsigned char stack_ready[16];
    int *fds = stack_fds;
    unsigned char *ready = stack_ready;
    int err = 0;
    int i;
    int rv;
    int pushed = 0;

    for (i = 0; i < count; ++i) {
        lua_Integer fd = luaL_checkinteger(L, i + 2);

        if (fd < 0 || fd > INT_MAX) {
            return luaL_argerror(L, i + 2, "file descriptor out of range");
        }
    }

    if (count > 16) {
        fds = (int *)malloc((size_t)count * sizeof(*fds));
        ready = (unsigned char *)malloc((size_t)count * sizeof(*ready));

        if (!fds || !ready) {
            free(fds);
            free(ready);
            lua_pushnil(L);
            lua_pushstring(L, strerror(ENOMEM));
            return 2;
        }
    }

    for (i = 0; i < count; ++i) {
        fds[i] = (int)lua_tointeger(L, i + 2);
    }

    rv = wait_fds_readable(fds, count, timeout, ready, &err);

    if (rv < 0) {
        if (fds != stack_fds) {
            free(fds);
            free(ready);
        }

        lua_pushnil(L);
        lua_pushstring(L, strerror(err));
        return 2;
    }

    for (i = 0; i < count; ++i) {
        if (ready[i]) {
            lua_pushinteger(L, fds[i]);
            ++pushed;
        }
    }

    if (fds != stack_fds) {
        free(fds);
        free(ready);
    }

    if (pushed == 0) {
        lua_pushboolean(L, 0);
        return 1;
    }

    return pushed;
}

static int l_set_mouse_enabled(lua_State *L) {
    check_owner(L);
    {
    int mode = tb_set_input_mode(TB_INPUT_CURRENT);

    if (mode < 0) {
        lua_pushinteger(L, mode);
        return 1;
    }

    if (lua_toboolean(L, 1)) {
        mode |= TB_INPUT_MOUSE;
    } else {
        mode &= ~TB_INPUT_MOUSE;
    }

    lua_pushinteger(L, tb_set_input_mode(mode));
    return 1;
    }
}

static int output_mode(const char *name) {
    if (strcmp(name, "normal") == 0) return TB_OUTPUT_NORMAL;
    if (strcmp(name, "256") == 0) return TB_OUTPUT_256;
    if (strcmp(name, "truecolor") == 0) return TB_OUTPUT_TRUECOLOR;
    return -1;
}

static const char *output_mode_name(int mode) {
    if (mode == TB_OUTPUT_NORMAL) return "normal";
    if (mode == TB_OUTPUT_256) return "256";
    if (mode == TB_OUTPUT_TRUECOLOR) return "truecolor";
    return NULL;
}

static int l_set_output_mode(lua_State *L) {
    check_owner(L);
    {
    const char *name = luaL_checkstring(L, 1);
    int mode = output_mode(name);

    if (mode < 0) {
        return luaL_argerror(L, 1, "mode must be normal, 256, or truecolor");
    }

    lua_pushinteger(L, tb_set_output_mode(mode));
    return 1;
    }
}

static int l_output_mode(lua_State *L) {
    const char *name = output_mode_name(tb_set_output_mode(TB_OUTPUT_CURRENT));

    if (!name) {
        lua_pushnil(L);
    } else {
        lua_pushstring(L, name);
    }

    return 1;
}

static int l_has_truecolor(lua_State *L) {
    lua_pushboolean(L, tb_has_truecolor());
    return 1;
}

static int l_attr_width(lua_State *L) {
    lua_pushinteger(L, tb_attr_width());
    return 1;
}

static int l_poll(lua_State *L) {
    struct tb_event event;
    int rv;
    check_owner(L);
    rv = tb_peek_event(&event, (int)luaL_optinteger(L, 1, 0));

    if (rv == TB_ERR_NO_EVENT
        || rv == TB_ERR_NEED_MORE
        || (rv == TB_ERR_POLL && tb_last_errno() == EINTR))
    {
        lua_pushnil(L);
        return 1;
    }

    if (rv < 0) {
        return luaL_error(
            L,
            "termbox poll failed (%d): %s",
            rv,
            tb_strerror(rv)
        );
    }

    lua_newtable(L);
    if (event.type == TB_EVENT_RESIZE) {
        lua_pushliteral(L, "resize"); lua_setfield(L, -2, "type");
        lua_pushinteger(L, event.w); lua_setfield(L, -2, "width");
        lua_pushinteger(L, event.h); lua_setfield(L, -2, "height");
    } else if (event.type == TB_EVENT_KEY) {
        lua_pushliteral(L, "key"); lua_setfield(L, -2, "type");
        lua_pushinteger(L, event.key); lua_setfield(L, -2, "key");
        lua_pushinteger(L, event.ch); lua_setfield(L, -2, "ch");
        lua_pushinteger(L, event.mod); lua_setfield(L, -2, "mod");
    } else if (event.type == TB_EVENT_MOUSE) {
        lua_pushliteral(L, "mouse"); lua_setfield(L, -2, "type");
        lua_pushinteger(L, event.key); lua_setfield(L, -2, "key");
        lua_pushinteger(L, event.x); lua_setfield(L, -2, "x");
        lua_pushinteger(L, event.y); lua_setfield(L, -2, "y");
        lua_pushinteger(L, event.mod); lua_setfield(L, -2, "mod");
    } else {
        lua_pushliteral(L, "other"); lua_setfield(L, -2, "type");
    }
    return 1;
}

static const luaL_Reg funcs[] = {
    {"init", l_init}, {"shutdown", l_shutdown}, {"width", l_width}, {"height", l_height},
    {"clear", l_clear}, {"present", l_present}, {"set_cursor", l_set_cursor}, {"hide_cursor", l_hide_cursor},
    {"set_cell", l_set_cell}, {"set_output_mode", l_set_output_mode}, {"output_mode", l_output_mode},
    {"has_truecolor", l_has_truecolor}, {"attr_width", l_attr_width}, {"wcwidth", l_wcwidth},
    {"error_string", l_error_string},
    {"set_mouse_enabled", l_set_mouse_enabled}, {"get_fds", l_get_fds},
    {"wait_readable", l_wait_readable}, {"poll", l_poll},
    {"owner", l_owner}, {"redirect_stdio", l_redirect_stdio}, {"restore_stdio", l_restore_stdio},
    {"watch_input", l_watch_input}, {"input_rearm", l_input_rearm}, {"unwatch_input", l_unwatch_input},
    {NULL, NULL}
};

/*
 * Keep this module mapped until the process exits. lua_close() may dlclose()
 * C modules, while the atexit hook and the watcher thread code live in here.
 * macOS dyld happens to cope, but nothing guarantees it; an extra dlopen()
 * reference that is never released makes it explicit.
 */
static void pin_module(void) {
    Dl_info info;

    if (dladdr((void *)&pin_module, &info) != 0 && info.dli_fname != NULL) {
        (void)dlopen(info.dli_fname, RTLD_NOW | RTLD_LOCAL);
    }
}

/* Not under g_lock: another thread may hold it while blocked in tty I/O. */
static pthread_once_t g_pin_once = PTHREAD_ONCE_INIT;

int luaopen_termbox_c(lua_State *L) {
    const luaL_Reg *f;
    int state;

    pthread_once(&g_pin_once, pin_module);

    /* One state per VM; its __gc restores the terminal if this VM owns it. */
    lua_newuserdata(L, 1);
    state = lua_gettop(L);
    lua_newtable(L);
    lua_pushcfunction(L, state_gc);
    lua_setfield(L, -2, "__gc");
    lua_setmetatable(L, state);
    lua_pushvalue(L, state);
    lua_setfield(L, LUA_REGISTRYINDEX, "termbox.state");

    lua_newtable(L);
    for (f = funcs; f->name != NULL; ++f) {
        lua_pushvalue(L, state);
        lua_pushcclosure(L, f->func, 1);
        lua_setfield(L, -2, f->name);
    }

    lua_pushinteger(L, TB_EVENT_KEY); lua_setfield(L, -2, "EVENT_KEY");
    lua_pushinteger(L, TB_EVENT_RESIZE); lua_setfield(L, -2, "EVENT_RESIZE");
    lua_pushinteger(L, TB_EVENT_MOUSE); lua_setfield(L, -2, "EVENT_MOUSE");
    lua_pushinteger(L, TB_KEY_ARROW_UP); lua_setfield(L, -2, "KEY_ARROW_UP");
    lua_pushinteger(L, TB_KEY_ARROW_DOWN); lua_setfield(L, -2, "KEY_ARROW_DOWN");
    lua_pushinteger(L, TB_KEY_ARROW_LEFT); lua_setfield(L, -2, "KEY_ARROW_LEFT");
    lua_pushinteger(L, TB_KEY_ARROW_RIGHT); lua_setfield(L, -2, "KEY_ARROW_RIGHT");
    lua_pushinteger(L, TB_KEY_BACKSPACE); lua_setfield(L, -2, "KEY_BACKSPACE");
    lua_pushinteger(L, TB_KEY_BACKSPACE2); lua_setfield(L, -2, "KEY_BACKSPACE2");
    lua_pushinteger(L, TB_KEY_ENTER); lua_setfield(L, -2, "KEY_ENTER");
    lua_pushinteger(L, TB_KEY_MOUSE_WHEEL_UP); lua_setfield(L, -2, "KEY_MOUSE_WHEEL_UP");
    lua_pushinteger(L, TB_KEY_MOUSE_WHEEL_DOWN); lua_setfield(L, -2, "KEY_MOUSE_WHEEL_DOWN");
    lua_pushinteger(L, TB_KEY_HOME); lua_setfield(L, -2, "KEY_HOME");
    lua_pushinteger(L, TB_KEY_END); lua_setfield(L, -2, "KEY_END");
    lua_pushinteger(L, TB_KEY_INSERT); lua_setfield(L, -2, "KEY_INSERT");
    lua_pushinteger(L, TB_KEY_DELETE); lua_setfield(L, -2, "KEY_DELETE");
    lua_pushinteger(L, TB_KEY_PGUP); lua_setfield(L, -2, "KEY_PGUP");
    lua_pushinteger(L, TB_KEY_PGDN); lua_setfield(L, -2, "KEY_PGDN");
    lua_pushinteger(L, TB_KEY_TAB); lua_setfield(L, -2, "KEY_TAB");
    lua_pushinteger(L, TB_KEY_BACK_TAB); lua_setfield(L, -2, "KEY_BACK_TAB");
    lua_pushinteger(L, TB_KEY_ESC); lua_setfield(L, -2, "KEY_ESC");
    lua_pushinteger(L, TB_KEY_F1); lua_setfield(L, -2, "KEY_F1");
    lua_pushinteger(L, TB_KEY_F2); lua_setfield(L, -2, "KEY_F2");
    lua_pushinteger(L, TB_KEY_F3); lua_setfield(L, -2, "KEY_F3");
    lua_pushinteger(L, TB_KEY_F4); lua_setfield(L, -2, "KEY_F4");
    lua_pushinteger(L, TB_KEY_F5); lua_setfield(L, -2, "KEY_F5");
    lua_pushinteger(L, TB_KEY_F6); lua_setfield(L, -2, "KEY_F6");
    lua_pushinteger(L, TB_KEY_F7); lua_setfield(L, -2, "KEY_F7");
    lua_pushinteger(L, TB_KEY_F8); lua_setfield(L, -2, "KEY_F8");
    lua_pushinteger(L, TB_KEY_F9); lua_setfield(L, -2, "KEY_F9");
    lua_pushinteger(L, TB_KEY_F10); lua_setfield(L, -2, "KEY_F10");
    lua_pushinteger(L, TB_KEY_F11); lua_setfield(L, -2, "KEY_F11");
    lua_pushinteger(L, TB_KEY_F12); lua_setfield(L, -2, "KEY_F12");
    lua_pushinteger(L, TB_KEY_CTRL_A); lua_setfield(L, -2, "KEY_CTRL_A");
    lua_pushinteger(L, TB_KEY_CTRL_B); lua_setfield(L, -2, "KEY_CTRL_B");
    lua_pushinteger(L, TB_KEY_CTRL_C); lua_setfield(L, -2, "KEY_CTRL_C");
    lua_pushinteger(L, TB_KEY_CTRL_D); lua_setfield(L, -2, "KEY_CTRL_D");
    lua_pushinteger(L, TB_KEY_CTRL_E); lua_setfield(L, -2, "KEY_CTRL_E");
    lua_pushinteger(L, TB_KEY_CTRL_F); lua_setfield(L, -2, "KEY_CTRL_F");
    lua_pushinteger(L, TB_KEY_CTRL_G); lua_setfield(L, -2, "KEY_CTRL_G");
    lua_pushinteger(L, TB_KEY_CTRL_J); lua_setfield(L, -2, "KEY_CTRL_J");
    lua_pushinteger(L, TB_KEY_CTRL_K); lua_setfield(L, -2, "KEY_CTRL_K");
    lua_pushinteger(L, TB_KEY_CTRL_L); lua_setfield(L, -2, "KEY_CTRL_L");
    lua_pushinteger(L, TB_KEY_CTRL_N); lua_setfield(L, -2, "KEY_CTRL_N");
    lua_pushinteger(L, TB_KEY_CTRL_O); lua_setfield(L, -2, "KEY_CTRL_O");
    lua_pushinteger(L, TB_KEY_CTRL_P); lua_setfield(L, -2, "KEY_CTRL_P");
    lua_pushinteger(L, TB_KEY_CTRL_Q); lua_setfield(L, -2, "KEY_CTRL_Q");
    lua_pushinteger(L, TB_KEY_CTRL_R); lua_setfield(L, -2, "KEY_CTRL_R");
    lua_pushinteger(L, TB_KEY_CTRL_S); lua_setfield(L, -2, "KEY_CTRL_S");
    lua_pushinteger(L, TB_KEY_CTRL_T); lua_setfield(L, -2, "KEY_CTRL_T");
    lua_pushinteger(L, TB_KEY_CTRL_U); lua_setfield(L, -2, "KEY_CTRL_U");
    lua_pushinteger(L, TB_KEY_CTRL_V); lua_setfield(L, -2, "KEY_CTRL_V");
    lua_pushinteger(L, TB_KEY_CTRL_W); lua_setfield(L, -2, "KEY_CTRL_W");
    lua_pushinteger(L, TB_KEY_CTRL_X); lua_setfield(L, -2, "KEY_CTRL_X");
    lua_pushinteger(L, TB_KEY_CTRL_Y); lua_setfield(L, -2, "KEY_CTRL_Y");
    lua_pushinteger(L, TB_KEY_CTRL_Z); lua_setfield(L, -2, "KEY_CTRL_Z");
    lua_pushinteger(L, TB_MOD_ALT); lua_setfield(L, -2, "MOD_ALT");
    lua_pushinteger(L, TB_MOD_CTRL); lua_setfield(L, -2, "MOD_CTRL");
    lua_pushinteger(L, TB_MOD_SHIFT); lua_setfield(L, -2, "MOD_SHIFT");
    lua_pushnumber(L, (lua_Number)TB_BRIGHT); lua_setfield(L, -2, "ATTR_BRIGHT");
    lua_pushnumber(L, (lua_Number)TB_HI_BLACK); lua_setfield(L, -2, "ATTR_HI_BLACK");
    return 1;
}
