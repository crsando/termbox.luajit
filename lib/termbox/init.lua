-- Top-level facade for termbox.luajit (`require("termbox")`).
-- Submodules are loaded lazily on first field access so pure-Lua callers
-- (e.g. Color / Table / Layout in offline tests) do not pull in luv or
-- termbox_c.so until needed.
local modules = {
    Runtime = "termbox.runtime",
    Terminal = "termbox.terminal",
    Headless = "termbox.headless",
    Canvas = "termbox.canvas",
    Color = "termbox.color",
    ColorEncoder = "termbox.color_encoder",
    Layout = "termbox.layout",
    Text = "termbox.text",
    Markdown = "termbox.markdown",
    Table = "termbox.table",
    TextBox = "termbox.textbox",
    PromptBox = "termbox.promptbox",
    Widgets = "termbox.widgets",
    core = "termbox_c",
    uv = "luv",
}

local termbox = {}

function termbox.redirect_stdio(...)
    return require("termbox_c").redirect_stdio(...)
end

function termbox.restore_stdio(...)
    return require("termbox_c").restore_stdio(...)
end

return setmetatable(termbox, {
    __index = function(self, key)
        local name = modules[key]
        if not name then
            return nil
        end
        local value = require(name)
        rawset(self, key, value)
        return value
    end,
})
