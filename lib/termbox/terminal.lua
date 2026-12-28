local bit = require("bit")
local native = require("termbox_c")
local ColorEncoder = require("termbox.color_encoder")
local Text = require("termbox.text")
local Terminal = {}
Terminal.__index = Terminal

local function native_error(operation, result)
    return string.format(
        "termbox %s failed (%d): %s",
        operation,
        result,
        native.error_string(result)
    )
end

local function check_result(operation, result, level)
    if result ~= 0 then
        error(native_error(operation, result), level or 3)
    end

    return result
end

local keys = {}

local function register_keys(pairs_list)
    for _, pair in ipairs(pairs_list) do
        local key = native[pair[1]]

        if key ~= nil then
            keys[key] = pair[2]
        end
    end
end

register_keys({
    { "KEY_ARROW_UP", "up" },
    { "KEY_ARROW_DOWN", "down" },
    { "KEY_ARROW_LEFT", "left" },
    { "KEY_ARROW_RIGHT", "right" },
    { "KEY_BACKSPACE", "backspace" },
    { "KEY_BACKSPACE2", "backspace" },
    { "KEY_ENTER", "enter" },
    { "KEY_HOME", "home" },
    { "KEY_END", "end" },
    { "KEY_INSERT", "insert" },
    { "KEY_DELETE", "delete" },
    { "KEY_PGUP", "pageup" },
    { "KEY_PGDN", "pagedown" },
    { "KEY_TAB", "tab" },
    { "KEY_BACK_TAB", "backtab" },
    { "KEY_ESC", "escape" },
    { "KEY_F1", "f1" },
    { "KEY_F2", "f2" },
    { "KEY_F3", "f3" },
    { "KEY_F4", "f4" },
    { "KEY_F5", "f5" },
    { "KEY_F6", "f6" },
    { "KEY_F7", "f7" },
    { "KEY_F8", "f8" },
    { "KEY_F9", "f9" },
    { "KEY_F10", "f10" },
    { "KEY_F11", "f11" },
    { "KEY_F12", "f12" },
    { "KEY_CTRL_A", "ctrl-a" },
    { "KEY_CTRL_B", "ctrl-b" },
    { "KEY_CTRL_C", "ctrl-c" },
    { "KEY_CTRL_D", "ctrl-d" },
    { "KEY_CTRL_E", "ctrl-e" },
    { "KEY_CTRL_F", "ctrl-f" },
    { "KEY_CTRL_G", "ctrl-g" },
    { "KEY_CTRL_J", "ctrl-j" },
    { "KEY_CTRL_K", "ctrl-k" },
    { "KEY_CTRL_L", "ctrl-l" },
    { "KEY_CTRL_N", "ctrl-n" },
    { "KEY_CTRL_O", "ctrl-o" },
    { "KEY_CTRL_P", "ctrl-p" },
    { "KEY_CTRL_Q", "ctrl-q" },
    { "KEY_CTRL_R", "ctrl-r" },
    { "KEY_CTRL_S", "ctrl-s" },
    { "KEY_CTRL_T", "ctrl-t" },
    { "KEY_CTRL_U", "ctrl-u" },
    { "KEY_CTRL_V", "ctrl-v" },
    { "KEY_CTRL_W", "ctrl-w" },
    { "KEY_CTRL_X", "ctrl-x" },
    { "KEY_CTRL_Y", "ctrl-y" },
    { "KEY_CTRL_Z", "ctrl-z" },
})

local function has_alt(event)
    return bit.band(event.mod or 0, native.MOD_ALT) ~= 0
end

function Terminal.new(opts)
    opts = opts or {}
    local colors = ColorEncoder.new({
        mode = opts.color_mode or "auto",
        env = opts.env,
        has_truecolor = native.has_truecolor(),
        bright_attribute = native.ATTR_BRIGHT,
        black_attribute = native.ATTR_HI_BLACK,
        overrides = opts.color_overrides,
    })

    -- Redirect before init: whatever the host logs from now on goes to the
    -- file, not over the screen. Undone by shutdown (also on __gc / exit).
    local created_redirect = false

    if opts.redirect_stdio then
        local redirected, detail = native.redirect_stdio(opts.redirect_stdio)

        if not redirected then
            error(detail, 2)
        end

        created_redirect = detail ~= false
    end

    local init_result = native.init(opts.tty)

    if init_result ~= 0 then
        if created_redirect then
            native.restore_stdio()
        end

        error(native_error("init", init_result), 2)
    end

    local mode_result = native.set_output_mode(colors.mode)

    if mode_result ~= 0 then
        local message = native_error("set output mode " .. colors.mode, mode_result)
        local shutdown_result = native.shutdown()

        if shutdown_result ~= 0 then
            message = message
                .. "; "
                .. native_error("shutdown", shutdown_result)
        end

        error(message, 2)
    end

    local mouse_enabled = opts.mouse == true
    local mouse_result = native.set_mouse_enabled(mouse_enabled)

    if mouse_result ~= 0 then
        local message = native_error("set mouse mode", mouse_result)
        local shutdown_result = native.shutdown()

        if shutdown_result ~= 0 then
            message = message
                .. "; "
                .. native_error("shutdown", shutdown_result)
        end

        error(message, 2)
    end

    return setmetatable({
        colors = colors,
        color_mode = colors.mode,
        mouse_enabled = mouse_enabled,
        closed = false,
        shadow = nil,
    }, Terminal)
end

function Terminal:size()
    return native.width(), native.height()
end

function Terminal.normalize_event(event)
    if not event then
        return nil
    end

    if event.type == "resize" then
        return event
    end

    local mouse_action

    if event.key == native.KEY_MOUSE_WHEEL_UP then
        mouse_action = "wheel_up"
    elseif event.key == native.KEY_MOUSE_WHEEL_DOWN then
        mouse_action = "wheel_down"
    end

    if mouse_action then
        return {
            type = "mouse",
            action = mouse_action,
            x = event.x,
            y = event.y,
            raw = event.key,
        }
    end

    if event.type == "mouse" then
        return nil
    end

    if event.type == "key" then
        local ch = event.ch or 0
        local code = keys[event.key]

        if code then
            local alt = has_alt(event)

            return {
                type = "key",
                code = alt and "alt-" .. code or code,
                alt = alt or nil,
                raw = event.key,
            }
        end

        if ch == 3 or event.key == 3 then
            return {
                type = "key",
                code = "ctrl-c",
                raw = event.key ~= 0 and event.key or ch,
            }
        end

        if ch ~= 0 and native.wcwidth(ch) > 0 then
            if has_alt(event) then
                return {
                    type = "key",
                    code = "alt-" .. Text.char(ch),
                    alt = true,
                    raw = ch,
                }
            end

            return {
                type = "text",
                text = Text.char(ch),
            }
        end

        return {
            type = "key",
            code = "unknown",
            raw = event.key,
        }
    end

    return nil
end

local function read_raw(self, timeout)
    local pending = self.pending

    if pending then
        self.pending = nil
        return pending
    end

    return native.poll(timeout)
end

-- In termbox's default TB_INPUT_ESC mode Alt+x arrives as an ESC key event
-- immediately followed by "x" from the same read. Fold the pair into one
-- alt-modified event; a lone ESC (nothing queued behind it) stays "escape".
local function fold_alt(self, event)
    if not (event.type == "key" and event.key == native.KEY_ESC) then
        return event
    end

    local following = native.poll(0)

    if following
        and following.type == "key"
        and (following.mod or 0) == 0
        and (following.ch or 0) ~= 0
    then
        following.mod = native.MOD_ALT
        return following
    end

    self.pending = following
    return event
end

-- Returns the next framework message, or nil once the native queue is empty.
-- Events the framework ignores (mouse clicks, releases, ...) are skipped
-- instead of being reported as "no event", so queued input behind them is
-- still delivered in the same tick.
function Terminal:poll(timeout)
    local event = read_raw(self, timeout or 0)

    while event do
        local message = Terminal.normalize_event(fold_alt(self, event))

        if message and message.type == "resize" then
            -- termbox reallocated and cleared its buffers
            self.shadow = nil
        end

        if message then
            return message
        end

        event = read_raw(self, 0)
    end

    return nil
end

-- File descriptors that become readable when input or a resize is pending.
-- Runtime watches them with libuv instead of polling on a timer.
function Terminal:fds()
    if self.closed or not native.get_fds then
        return
    end

    local ttyfd, resizefd = native.get_fds()

    if not ttyfd then
        error(native_error("get fds", resizefd), 2)
    end

    return ttyfd, resizefd
end

-- Start the native input watcher (see docs/embedding.md). Returns a pipe
-- descriptor that becomes readable when input or a resize is pending; after
-- reading every event call rearm_input().
function Terminal:watch_input()
    if self.closed or not native.watch_input then
        return nil, "terminal is closed"
    end

    return native.watch_input()
end

function Terminal:rearm_input()
    return native.input_rearm()
end

function Terminal:unwatch_input()
    if not self.closed then
        native.unwatch_input()
    end
end

-- Forget what was presented, so the next present() rewrites every cell.
function Terminal:invalidate()
    self.shadow = nil
end

local function new_shadow(width, height)
    return { width = width, height = height, ch = {}, fg = {}, bg = {}, attr = {} }
end

-- Only cells that differ from the previous frame are handed to termbox: its
-- back buffer keeps the rest unchanged between tb_present() calls.
function Terminal:present(canvas)
    local width, height = canvas.width, canvas.height
    local shadow = self.shadow

    if not shadow or shadow.width ~= width or shadow.height ~= height then
        check_result("clear", native.clear(), 2)
        shadow = new_shadow(width, height)
        self.shadow = shadow
    end

    local colors = self.colors
    local s_ch, s_fg, s_bg, s_attr = shadow.ch, shadow.fg, shadow.bg, shadow.attr
    local set_cell = native.set_cell

    for y = 0, height - 1 do
        local row = canvas.cells[y]
        local base = y * width

        for x = 0, width - 1 do
            local cell = row[x]
            local i = base + x
            local fg = colors:encode(cell.fg)
            local bg = colors:encode(cell.bg)
            local ch = cell.continuation and "" or cell.ch
            local attr = (cell.bold and 1 or 0) + (cell.italic and 2 or 0)

            if s_ch[i] ~= ch or s_fg[i] ~= fg or s_bg[i] ~= bg or s_attr[i] ~= attr then
                s_ch[i], s_fg[i], s_bg[i], s_attr[i] = ch, fg, bg, attr
                -- continuation cells are blanked like tb_clear() used to do;
                -- termbox skips them when drawing the wide character before
                local result = set_cell(x, y, ch == "" and " " or ch, fg, bg,
                    cell.bold, cell.italic)

                if result ~= 0 then
                    self.shadow = nil
                    check_result("set cell", result, 2)
                end
            end
        end
    end

    local cursor_result

    if canvas.cursor then
        cursor_result = native.set_cursor(canvas.cursor.x, canvas.cursor.y)
        if cursor_result ~= 0 then
            self.shadow = nil
            check_result("set cursor", cursor_result, 2)
        end
    else
        cursor_result = native.hide_cursor()
        if cursor_result ~= 0 then
            self.shadow = nil
            check_result("hide cursor", cursor_result, 2)
        end
    end

    local present_result = native.present()
    if present_result ~= 0 then
        self.shadow = nil
        check_result("present", present_result, 2)
    end
end

function Terminal:close()
    if self.closed then
        return
    end

    self.closed = true
    check_result("shutdown", native.shutdown(), 2)
end

return Terminal
