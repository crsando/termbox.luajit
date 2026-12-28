# termbox.luajit

一个基于 LuaJIT、luv 和 termbox 的小型 TUI 框架首版。

当前包含：

- `TextBox`：只读 UTF-8 文字展示，支持 Unicode 边框、按词换行（含中文避头尾）、
  增量追加、鼠标滚轮和可暂停的自动追尾；可选 Markdown 渲染支持强调、斜体、粗体和一至四级标题。
- `PromptBox`：单行 UTF-8 命令输入，支持光标移动、Home/End、Backspace/Delete、
  Ctrl-A/E/U/K/W、Enter 提交以及 Up/Down 命令历史导航。
- `Table`：按列定义渲染表格，支持边框标题、表头、固定/弹性/可选列、垂直滚动与按格样式。
- `Headless` 与嵌入式 `Runtime`：支持无 tty 测试、挂载外部 libuv 事件循环、帧率调度、
  原生输入 watcher、多 VM 所有权保护以及 stdio 重定向与自动恢复。

## 架构

```text
termbox C event -> Lua binding -> normalized message -> model:update(msg)
                                                              |
                                                       state + commands
                                                              |
                                                   model:view(canvas, rect)
                                                              |
                                                       cell buffer -> binding
```

`luv` 提供异步事件循环。`src/termbox.c` 是原生 Lua binding，直接使用 `vendor/termbox.h` 的 C API；Lua 层不使用 LuaJIT FFI。

## 依赖

- LuaJIT 2.1
- luv
- luautf8（独立 C 模块，Lua 模块名为 `lua-utf8`）
- C compiler
- LuaJIT development headers and library
- macOS/Linux terminal

## 构建和测试

```sh
cd termbox.luajit
make
make test
make check
```

`make test` 运行全部功能和回归测试。`make check` 先使用 GCC/Clang 共同支持的
`-Wall -Wextra -Wpedantic -Werror` 强制重编译 C binding，再执行同一套测试。

`make` 会编译 LuaJIT 原生模块：

```text
ltermbox.so
```

模块名为 `ltermbox`：

```lua
local termbox = require("ltermbox")
```

Makefile 默认通过 `pkg-config --cflags luajit` 查找 LuaJIT 头文件，也可以手动覆盖：

```sh
make LUAJIT_CFLAGS="-I/opt/homebrew/opt/luajit/include/luajit-2.1"
```

`ltermbox.so` 不链接 `libluajit`：macOS 使用 `-bundle -undefined dynamic_lookup`，
Linux 使用 `-shared`，Lua C API 符号由加载它的 `luajit` 进程提供。若同时链接
`libluajit`，静态链接的 `luajit`（例如 Homebrew 版本）进程内会出现两份 VM。
`-fPIC`、`-bundle`/`-shared` 等必需参数放在 `MODULE_CFLAGS`/`MODULE_LDFLAGS` 中，
环境变量里的 `CFLAGS`/`LDFLAGS` 只会追加，不会覆盖它们。

luautf8 不纳入本仓库，也不由 Makefile 编译。使用与 LuaJIT 兼容的 Lua 5.1
LuaRocks 单独编译安装：

```sh
luarocks --lua-version=5.1 install luautf8
luajit -e 'local utf8 = require("lua-utf8"); assert(utf8.len("中文") == 2)'
```

也可以安装到仓库内的本地 tree（`.luarocks/` 已被 gitignore）：

```sh
luarocks --lua-version=5.1 --tree .luarocks install luautf8
eval "$(luarocks --lua-version=5.1 --tree .luarocks path)"
make test
```

使用自定义或用户级 LuaRocks tree 时，需要确保 `luarocks path --lua-version=5.1`
给出的 `LUA_PATH` 和 `LUA_CPATH` 对运行 demo、测试的 LuaJIT 进程可见。项目代码使用
`require("lua-utf8")`，不能使用 Lua 5.3 标准库的模块名 `require("utf8")`。

## 运行 demo

```sh
make run
```

目前 demo 支持：

- UTF-8 文本和中文等双列字符
- Left / Right 按 codepoint 移动光标，Home / End（或 Ctrl-A / Ctrl-E）跳到行首行尾
- Backspace / Delete 按 codepoint 删除；Ctrl-U 删除到行首，Ctrl-K 删除到行尾，
  Ctrl-W 删除光标前一个词
- Up / Down 浏览已提交的命令历史
- Enter
- 在 TextBox 区域使用鼠标滚轮查看历史记录
- 输入 `/exit` 后按 Enter 退出
- `Ctrl-C` 退出；收到 SIGTERM/SIGHUP/SIGINT 时先恢复终端，再以 `128 + 信号值` 退出

Demo 将 PromptBox 提交视为用户与程序的对话。用户记录以 `>>> ` 开头，程序回复紧随
其后。TextBox 默认追踪最新记录；用户向上滚动后保持当前阅读位置，滚回底部后恢复
自动追尾。PromptBox 固定在 terminal 最下方，TextBox 占据上方全部空间。

## Binding API

```lua
local termbox = require("ltermbox")
termbox.init()
termbox.set_output_mode("truecolor")
termbox.output_mode()
termbox.has_truecolor()
termbox.attr_width()
termbox.wcwidth(codepoint)
termbox.error_string(error_code)
termbox.set_mouse_enabled(true)
termbox.get_fds()                 -- tty_fd, resize_fd
termbox.wait_readable(timeout_ms, fd, ...)  -- select(2)，返回就绪的 fd 或 false
termbox.width()
termbox.height()
termbox.clear()
termbox.set_cell(x, y, ch, fg_attr, bg_attr, bold, italic)
termbox.set_cursor(x, y)
termbox.hide_cursor()
termbox.poll(timeout_ms)
termbox.present()
termbox.shutdown()                -- 同时停止 watcher、还原 stdio

termbox.init("/dev/ttys003")      -- 可选：指定 tty 路径
termbox.owner()                   -- "self" | "other" | nil：哪个 Lua state 持有终端
termbox.watch_input()             -- 启动输入 watcher，返回通知管道的读端
termbox.input_rearm()             -- 读空事件后调用
termbox.unwatch_input()
termbox.redirect_stdio(path)      -- 进程级：fd 1/2 追加写入文件
termbox.restore_stdio()
```

termbox 的全局状态在进程内只有一份。只有 `init` 成功的 Lua state 可以绘制、读事件和
`shutdown`，其他 state 调用会报错；`width`、`wcwidth` 等只读函数不受限制。
持有终端的 state 被 `lua_close`（例如 service.lua 的 service 被强制停止）或进程 `exit` 时，
终端和 stdio 会自动恢复。

## 嵌入到其他事件循环

在已经有 libuv loop 的环境里（例如 service.lua 的 service），用 external 模式：

```lua
local terminal = Terminal.new({ redirect_stdio = "logs/app.log" })
local runtime = Runtime.new(terminal, model, {
    loop = "external",   -- 不调用 uv.run / uv.stop，默认不注册信号
    max_fps = 30,        -- 外部消息再多，最多 30 帧/秒（默认 60）
    on_exit = function (reason, err) end,  -- "quit" | "signal" | "error"，终端恢复后调用
})
runtime:start()
runtime:dispatch({ type = "tick", ... })   -- 同一轮 loop 内的多次 dispatch 合并成一帧
runtime:request_frame(50)                   -- 50ms 后强制重绘一次
```

model 可以实现 `next_frame(now_ms)`，返回下一帧的延迟（毫秒）或 `nil`，用于动画；
不需要动画时进程完全空闲。`Terminal:present` 只提交与上一帧不同的格子，
`canvas:to_text()` / `canvas:row_text(y)` 可以在测试里直接断言画面。
设计与取舍见 [docs/embedding.md](docs/embedding.md)。

## Table 和 Headless

```lua
local Table = require("tui.table")
local t = Table.new({
    columns = {
        { key = "sym", title = "合约", flex = 1, min = 6 },
        { key = "last", title = "最新", width = 9, align = "right", style = function(row) ... end },
        { key = "bid", title = "买一", width = 9, align = "right", optional = true },
    },
    rows = rows, title = " SHFE ", title_right = " 20 ",
})
t:view(canvas, rect)          -- 宽度不够时去掉 optional 列；t:update(wheel/scroll 消息) 滚动
```

`tui.headless` 是不需要 tty 的 Terminal，可以直接交给 Runtime 驱动，用 `push`、`resize`
注入事件，用 `text()`、`cell(x, y)`、`find()` 检查最后一帧，适合给应用写测试。

`Terminal.new({ color_overrides = { [rgb] = { ["256"] = 22, normal = "green" } } })`
可以按模式固定某个颜色的回退值。

Binding 接收的是已经按当前输出模式编码的数值颜色属性。应用和 Widget
应通过 `Canvas` 使用 RGB 颜色，由 `Terminal` 统一完成编码和降级。
状态变更和绘制函数返回 termbox 状态码；`Terminal` 会检查这些状态码并将错误码及
`termbox.error_string()` 的结果一起报告。`poll()` 仅在无事件、输入尚未完整或被
信号安全中断时返回 `nil`，其他原生错误会直接抛出。

`Canvas` cell style 支持 `bold` 和 `italic`；后者在终端能力允许时使用 termbox
的 `TB_ITALIC` 属性，同时由 Markdown 主题提供颜色回退。

TextBox 默认按纯文本渲染。显式设置 `format = "markdown"` 后启用受控 Markdown：

```lua
local box = Widgets.TextBox.new({
    format = "markdown",
    text = "# Title\n普通 *斜体* 和 **粗体**",
})
```

Markdown 采用简化的 CommonMark flanking 规则：开标记后不能紧跟空白，闭标记前不能是
空白；`_` 不能在单词内部开闭，因此 `snake_case_name`、`2 * 3 * 4` 按普通文本显示。
`\*`、`\_`、`\#`、`\\` 输出字面字符。

支持的语法只有 `*emphasis*`、`_emphasis_`、`**strong**`、`__strong__`、
`***strong emphasis***`、`___strong emphasis___` 和行首 `#` 至 `####` 标题。
未闭合或不匹配的标记按普通文本显示；代码、列表、链接、表格和图片暂不解析。

`markdown_theme` 可以局部覆盖默认主题，不需要复制完整配置。普通样式先作为基础，
再叠加 emphasis/strong/strong_emphasis 属性，标题样式最后决定标题颜色：

```lua
local box = Widgets.TextBox.new({
    format = "markdown",
    markdown_theme = {
        normal = { bg = Color.rgb(16, 16, 16) },
        heading = {
            [1] = { fg = Color.bright_cyan },
        },
    },
})
```

`format` 只接受 `plain` 和 `markdown`；非法值和非法主题结构会立即报错。

## 布局

`Layout.fixed(id, size)` 保留声明尺寸；`Layout.flex(id, weight)` 按权重分配扣除 fixed
后的剩余空间，整数舍入余量只分给最后一个 flex item。所有 item 都是 fixed 且总尺寸
不足时，尾部空间保持未分配；总尺寸超过容器时按声明顺序裁剪，任何子区域都不会越过
容器末端。未提供 id 时使用 item 的声明位置作为结果键；所有结果键必须唯一。fixed
size 必须是非负整数，flex weight 必须是有限正数。

## 颜色

框架以 RGB 作为统一颜色模型：

```lua
local Color = require("tui").Color

local style = {
    fg = Color.rgb(32, 32, 32),
    bg = Color.hex("#d3d3d3"),
}

canvas:text(1, 1, "hello", style)
```

也可以使用内置名称，现有字符串写法保持兼容：

```lua
canvas:text(1, 1, "hello", {
    fg = "black",
    bg = "light_gray",
})
```

`Color.default` 表示终端默认颜色。它与纯黑色 `Color.black` 不同。

Terminal 支持以下颜色输出模式：

- `truecolor`：RGB 原样输出。
- `256`：RGB 映射到最接近的 xterm 256 色或灰阶。
- `normal`：RGB 映射到最接近的 ANSI 16 色。
- `auto`：根据环境自动选择，默认值。

可以在创建 Terminal 时显式选择：

```lua
local terminal = Terminal.new({ color_mode = "256" })
```

也可以通过环境变量配置：

```sh
TUI_COLOR_MODE=truecolor make run
```

`auto` 模式按以下顺序判断：显式 `color_mode`、`TUI_COLOR_MODE`、
`NO_COLOR`、`COLORTERM=truecolor/24bit`、`TERM=*256color`，最后回退到
`normal`。终端能力检测并不完全可靠，需要时应显式指定模式。

`termbox.poll()` 返回原生事件表：

```lua
{ type = "key", key = ..., ch = ..., mod = ... }
{ type = "resize", width = ..., height = ... }
{ type = "mouse", key = ..., x = ..., y = ..., mod = ... }
```

`lib/tui/terminal.lua` 将其转换成框架消息：

```lua
{ type = "text", text = "中" }
{ type = "key", code = "up|down|left|right|home|end|delete|tab|escape|ctrl-u|..." }
{ type = "key", code = "alt-x", alt = true }
{ type = "mouse", action = "wheel_up|wheel_down", x = 4, y = 2 }
{ type = "resize", width = 80, height = 24 }
```

termbox 默认的 `TB_INPUT_ESC` 模式会把 Alt+x 报告为 ESC 键加普通字符。`Terminal`
在同一次读取中看到 ESC 后紧跟字符时，将二者合并为 `alt-x`；单独按下的 ESC 仍是
`escape`。框架不处理的原生事件（鼠标点击、释放等）会被跳过，不会提前结束当前
tick 的事件读取。

`Runtime.new(terminal, model, opts)` 默认监听 `sigterm`、`sighup` 和 `sigint`：收到
信号后正常退出事件循环并关闭 Terminal，`run()` 返回信号名称；正常退出返回 `nil`。
`opts.signals = false` 关闭该行为，也可以传入自定义的信号名称列表。

Runtime 默认不再用 16ms 定时器轮询输入，`opts.input` 控制读取方式：

- `auto`（默认）：依次尝试 `poll`、`watcher`、`thread`，都不可用时退回 `timer`。
- `poll`：用 `uv.new_poll` 监听 `Terminal:fds()` 返回的 tty 和 resize 描述符。
  Linux 等 epoll 平台使用此模式。
- `watcher`：C 侧线程只对 tty 和 resize 描述符做 `select(2)`，就绪后写一个管道，
  Runtime 用 `uv.new_poll` 监听这个管道；读空事件后重新布防。不占 libuv 线程池，
  也不新建 Lua VM。macOS 默认使用此模式，见 [docs/embedding.md](docs/embedding.md)。
- `thread`：旧的 macOS 方案，保留用于兼容。macOS 的 kqueue 无法监听 tty 设备，因此在 libuv 线程池中阻塞调用
  `select(2)`，描述符就绪后回到主线程读取事件，再发起下一轮等待；退出时通过唤醒
  管道释放工作线程。该模式长期占用线程池中的一个线程（默认共 4 个），应用的
  `uv.fs_*` 等线程池操作可用线程相应减少，需要时可设置 `UV_THREADPOOL_SIZE`。
- `timer`：旧行为，每 16ms 轮询一次。

空闲时进程不会被唤醒。应用在自己的 libuv 回调中调用 `runtime:dispatch()` 时，
Runtime 会自动安排一次渲染。termbox 默认的 `TB_INPUT_ESC` 模式下单独按 ESC 会立即
上报，不需要额外的超时处理。

`PromptBox.new({ history = list })` 直接使用传入的 table 保存历史，提交的新命令会
追加到该 table 中，便于应用持久化历史；不需要共享时请传入副本。

TextBox 默认 `wrap = "word"`：在空格或中文字符之间断行，断行处的空格被丢弃，段首缩进
保留，超过一行宽度的单词按字符硬断；`，。！？）」` 等不放在行首，`（「《` 等不放在
行尾。`wrap = "char"` 恢复按显示列硬断。

聊天记录类场景应使用 `{ type = "append", text = "..." }` 追加新行，而不是每次用
`set_text` 传入完整文本。TextBox 按段落缓存解析和换行结果，追加时只处理新增段落，
宽度变化时才整体重新换行。直接给 `box.text` 赋值仍然有效，会触发完整重建。

TextBox 绘制前会移除 `\r` 和其他控制字符，并按 `tab_width`（默认 4）展开 Tab。

## termbox 来源

项目内使用的 single-header 文件是：

```text
vendor/termbox.h
```

它下载自上游仓库：

<https://github.com/termbox/termbox2>

仓库 URL 中的 `termbox2` 是上游项目的真实名称；本项目内部统一使用 `termbox` 命名。

C binding 通过以下方式包含实现：

```c
#define TB_OPT_ATTR_W 32
#define TB_IMPL
#include "termbox.h"
```

`TB_OPT_ATTR_W=32` 启用 truecolor 和 32 位颜色属性；项目不需要额外安装
termbox 动态库。

## 目录

```text
vendor/termbox.h        termbox single-header
src/termbox.c           LuaJIT C binding
ltermbox.so             编译产物
lib/tui/init.lua        MUV runtime
lib/tui/canvas.lua      cell canvas
lib/tui/color.lua       RGB color model
lib/tui/color_encoder.lua terminal color quantization
lib/tui/layout.lua      fixed/flex layout
lib/tui/markdown.lua    controlled Markdown parser
lib/tui/text.lua        UTF-8 operations and terminal display width
lib/tui/widgets.lua     TextBox / PromptBox
lib/tui/terminal.lua    binding adapter
examples/prompt.lua     demo model
tests/colors.lua        color model and quantization tests
tests/dependencies.lua  dependency diagnostic tests
tests/layout.lua        layout allocation and validation tests
tests/runtime.lua       runtime lifecycle and cleanup tests
tests/embedding.lua     external loop, frame scheduling, watcher input
tests/native.lua        binding on a real pty: ownership, watcher, stdio, restore
tests/table.lua         Table layout, rendering and scrolling
tests/headless.lua      headless terminal, color overrides, canvas reuse / fast path
lib/tui/table.lua       Table widget
lib/tui/headless.lua    terminal without a tty, for tests
docs/embedding.md       embedding design (service.lua and other host loops)
tests/terminal.lua      terminal adapter error handling tests
tests/text.lua          UTF-8, event and canvas tests
tests/markdown.lua      Markdown parser and styled TextBox tests
tests/smoke.lua         widget smoke test
```

## UTF-8、历史和滚动设计

以下三项能力已经按本节设计实现。保留这些约定用于说明模块职责和后续扩展边界。

### 1. UTF-8 文本与 Unicode 边框

目标是让框架正确处理 UTF-8 文本、中文等双列字符以及 Unicode
box-drawing 字符，同时保持现有 ASCII 行为兼容。第一阶段不承诺完整支持由多个
codepoint 组成的 grapheme cluster，例如组合音标、ZWJ emoji 和部分变体选择符。

UTF-8 字符串处理采用 [starwing/luautf8](https://github.com/starwing/luautf8)。
该库作为外部运行时依赖，由用户通过 LuaRocks 单独编译安装；项目不复制其源码，
不生成第二份 `lua-utf8.so`，Makefile 在运行 demo 和测试前检查 `lua-utf8` 和 `luv`
是否能够加载。

实现时必须区分三种坐标，避免继续用 Lua 字符串字节下标表示终端位置：

- 字节位置：只用于 UTF-8 字符串的存储和编解码。
- codepoint 位置：用于 PromptBox 的左右移动和 Backspace。
- 显示列位置：由字符宽度决定，用于 Canvas 绘制、裁剪、滚动和光标定位。

实现方式如下：

- 使用 `require("lua-utf8")` 加载 luautf8，由它负责 UTF-8 校验、codepoint
  遍历、字符计数、按字符截取、字节位置转换以及 codepoint 与 UTF-8 字符串互转。
  项目不自行实现另一套 UTF-8 解码器。
- 增加轻量的文本适配层，集中封装项目需要的遍历、截取和显示宽度操作。Canvas 与
  Widget 依赖该适配层，而不在各模块中分别组合 luautf8 API；适配层只统一语义，
  不复制 luautf8 的编解码实现。
- C binding 的 `set_cell` 从读取首字节改为解码一个完整 UTF-8 codepoint；同时
  暴露基于 `tb_wcwidth()` 的字符宽度查询。非法或包含多个字符的 cell 输入应给出
  明确错误，而不是静默截断。
- luautf8 的 `width()` 不作为 Canvas 的最终显示宽度依据。文本适配层遍历
  codepoint 后调用 binding 暴露的 `tb_wcwidth()`，确保布局、裁剪、光标位置与
  termbox 实际写入终端时采用同一套列宽规则。
- `Terminal:poll()` 将 termbox 事件中的 Unicode codepoint 转换为
  `{ type = "text", text = "..." }`，ASCII 和 UTF-8 输入走同一条消息路径。
- `Canvas:text()` 按 codepoint 和显示宽度绘制。宽度为 2 的字符占用两个 cell，
  第二个 cell 使用内部 continuation 标记，提交帧时不被当作独立字符绘制；字符在
  画布右边界放不下时整体裁剪。
- PromptBox 的光标、删除、水平滚动和可见窗口统一改为按 codepoint 与显示列计算，
  不允许光标停在 UTF-8 字节序列或双列字符中间。
- `Canvas:box()` 增加可配置的边框字符集，默认采用 `┌─┐│└┘`，并保留
  `+ - |` ASCII 样式作为显式兼容选项。边框仍由 Canvas primitive 绘制，不在
  Widget 中拼接字符串，也不直接输出 ANSI 转义序列。

验收标准：ASCII 行为不回退；中文可以输入、显示、移动光标、删除和水平滚动；
Unicode 边框连续显示；宽字符在画布边缘不会产生残留 cell；非法 UTF-8 不会导致
越界访问或进程崩溃。相关行为需要覆盖文本适配层、Canvas、PromptBox 和 binding
边界测试，并在 macOS 与 Linux/WSL 终端各完成一次手工验证。测试还需要明确检查
缺少或无法加载 `lua-utf8` 时的错误信息，不能在运行中静默退回按字节处理。

### 2. TextBox 鼠标滚轮查看历史记录

termbox 提供 `TB_INPUT_MOUSE`、`TB_EVENT_MOUSE`、滚轮按键以及鼠标坐标，实现沿用
现有事件分层：

```text
termbox mouse event
    -> binding { type = "mouse", key = ..., x = ..., y = ... }
    -> Terminal { type = "mouse", action = "wheel_up|wheel_down", x, y }
    -> model gives mouse events to TextBox first
    -> TextBox updates its scroll position
```

具体设计如下：

- binding 增加输入模式配置及鼠标相关常量，并在鼠标事件中返回 `key`、`x`、`y`。
  `Terminal.new({ mouse = true })` 显式开启鼠标报告，避免不使用鼠标的应用改变终端
  输入行为；demo 已开启该选项。组合使用 TextBox 和 PromptBox 时必须开启鼠标报告，
  否则部分终端会把滚轮模拟成普通 Up/Down，应用无法将其与真实方向键区分。
- Terminal 将滚轮事件归一化为稳定的框架消息，坐标继续使用当前 Canvas 的 0-based
  坐标。组合使用 TextBox 和 PromptBox 时，应用 model 优先把所有滚轮消息交给
  TextBox 并结束该消息的分发；PromptBox 只接收 `text` 和 `key` 消息，不接收滚轮。
- TextBox 继续使用首个可见行作为滚动状态，并根据内容行数和 viewport 高度把位置
  限制在 `0..max_scroll`。每个滚轮刻度默认滚动 3 行，后续可通过构造参数调整。
- `follow_tail` 拆分为“允许自动追尾”的配置和“当前是否位于末尾”的运行状态。
  用户向上滚动后暂停追尾，新内容到达时保持阅读位置；用户滚动回最底部后自动恢复
  追尾。这样重新渲染不会立即把用户拉回最新记录。
- demo 将滚轮统一用于 TextBox 历史视图，不受鼠标当前位于 TextBox 或 PromptBox
  区域的影响。布局尺寸变化后重新计算并限制滚动位置。

验收标准：滚轮向上和向下方向正确；不能滚过开头或末尾；查看旧记录时追加内容不会
跳回末尾；滚回底部后新内容继续自动追尾；鼠标未启用时现有键盘操作不受影响。

### 3. PromptBox 上下键浏览命令历史

PromptBox 使用以下独立状态管理历史浏览：

- `history`：已提交的非空命令，保持现有提交顺序。
- `history_index`：当前浏览位置；`nil` 表示正在编辑尚未提交的输入。
- `history_draft`：第一次按 Up 前保存的当前输入，用于从最新历史继续按 Down 时恢复。

交互规则与 Bash/readline 的常用行为保持一致：

- 第一次按 Up 保存当前草稿并选择最近一条命令；继续按 Up 向更早的记录移动，到第一
  条后保持不变。
- 按 Down 向更新的记录移动；越过最新记录后退出历史浏览并恢复之前保存的草稿。
- 选中历史项后，输入内容和光标立即更新，光标位于行尾，水平滚动重新计算。
- 历史记录本身不可变。对调出的命令进行字符插入或 Backspace 时，将其复制为当前
  草稿并退出历史浏览，不会原地修改已保存记录；左右移动只改变光标，不退出浏览。
- Enter 提交当前显示内容，按现有规则加入历史，然后清空输入、浏览位置和草稿。
  空历史、单条历史以及空草稿均应安全处理。

binding 和 Terminal 提供 Up/Down 键映射，向 Widget 发送
`{ type = "key", code = "up" }` 和 `{ type = "key", code = "down" }`。

验收标准：可以从最新记录向前和向后浏览；边界按键不会越界；从历史末尾按 Down
能够恢复原草稿；编辑调出的命令不会修改历史；提交后下一次 Up 可以取到刚提交的
命令。ASCII 与 UTF-8 命令使用同一套历史状态机。

### 实施顺序

实现按 UTF-8 基础能力、PromptBox 历史导航、TextBox 鼠标滚动的顺序完成，避免后两项
继续建立在字节下标语义上。相关自动化测试统一通过 `make test` 执行。

## 编码规范

- Lua/C 项目代码统一使用 4 个空格缩进，不使用 Tab；Makefile recipe 行必须使用 Tab，
  YAML 配置遵循通用的 2 空格缩进。
- 特别简单、语义清晰的语句可以写在一行，例如简单的 `return` 或短函数。
- `if`、`function`、`for`、`while` 等结构默认展开换行，保持代码易读；只有非常简单的单分支逻辑才允许紧凑书写。
- 复杂表达式、函数参数和 table 字段按需要分行，保证每行职责清晰。
- 第三方 `vendor/termbox.h` 保持上游格式，不参与本项目格式化。

## 质量保证

- `make test` 覆盖依赖诊断、颜色、UTF-8、Markdown、Layout、Terminal、Runtime 和
  Widget 行为。
- `make check` 在测试前启用 GCC/Clang 严格警告，macOS 和 Linux 使用同一入口。
- 真实终端发布检查仍需分别在 macOS 与 Linux/WSL 验证键盘、鼠标、resize、颜色和
  终端异常后的恢复行为。

## 当前限制

- 当前没有剪贴板和复杂布局；鼠标只处理 TextBox / Table 的滚轮事件。
- PromptBox 采用单行水平滚动：保留完整输入内容，只显示光标附近的可视窗口。
- UTF-8 编辑以 codepoint 为单位，尚未支持完整 grapheme cluster；组合音标、ZWJ
  emoji 和部分变体选择符可能无法作为一个整体移动、删除或计算宽度。
- Markdown 目前只支持强调、斜体、粗体、粗斜体和一至四级标题；不支持代码、列表、链接、
  表格、图片或完整 CommonMark 语义。
