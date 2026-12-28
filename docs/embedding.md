# 嵌入式运行：在别人的 loop、线程和进程里使用 termbox.luajit

状态：第一阶段（3.1–3.8）、第二阶段（3.9–3.12）均已实现，ctpboard 已改用新 API（2026-11-11）

## 1. 背景

termbox.luajit 目前假设整个进程都归它管：`Runtime:run()` 自己跑 `uv.run()`，
自己注册 SIGINT/SIGTERM/SIGHUP，stdout/stderr 默认就是终端。

在 [ctpboard](../../ctpboard) 里，TUI 只是 [service.lua](../../service.lua) 进程中
的一个 service（board）。同一个进程里还有行情、交易 service 和 CTP SDK 的回调线程。
loop、信号、线程池和 fd 1/2 都由别人管理。这次开发中遇到的问题，就是本文要解决的。

| # | 现象 | 原因 | 当时的绕法 |
|---|---|---|---|
| P1 | 不能用 `Runtime` | `run()` 调 `uv.run()`，`quit()` 调 `uv.stop()`；在 service 里会停掉整个 service 的 loop | 只用 `Terminal + Canvas`，自己写帧循环 |
| P2 | 外部消息多时可能每条渲染一帧 | 外部 `dispatch` 每次都调度一个 0ms 的 render timer，没有帧率上限 | 自己按 100ms 限帧 |
| P3 | 动画（高亮渐隐）没有帧时钟 | Runtime 只在有消息时渲染 | 50ms 定时器一直跑 |
| P4 | macOS 上输入只能靠轮询或线程池 | kqueue 监听不了 tty；`thread` 模式用 `uv.new_work` 常驻占一个**进程级共享**的线程池线程，还要新建一个 VM | 50ms 定时器里 `poll(0)` |
| P5 | 进程异常退出时终端停在 raw 模式 | 子 service 被强制停止时不执行 quit；没有任何兜底恢复 | root 在每条退出路径上先关 board |
| P6 | 两个 VM 可以同时操作终端 | termbox_c.so 在进程内只有一份，termbox 的全局状态被所有 VM 共享 | 靠约定 |
| P7 | 日志、SDK 输出把画面写花 | 它们直接写 fd 1/2，而 fd 2 往往就是这个 tty | 应用自己 dup2 到日志文件 |
| P8 | 256 色下暗绿变成灰色 | 量化只比距离，暗的饱和色离灰阶更近 | 挑恰好落在色立方上的 RGB |
| P9 | 每帧全量提交 | `present` 先 `clear` 再逐格 `set_cell` | 无 |
| P10 | 画面只能在伪终端里用 pyte 验证 | 没有把 Canvas 转成文本的工具 | Python 伪终端 + pyte 回放 |
| P11 | 表格要手画 | 没有 Table 组件 | 应用自己写 view |

## 2. 原则

- **默认行为不变。** 现有 `Runtime.new(t, m):run()` 和 `examples/prompt.lua` 不需要任何改动。
  新能力都通过显式参数开启。
- **嵌入时，不碰不属于自己的东西。** 不跑、不停宿主的 loop；默认不注册信号；
  不占用 libuv 线程池。
- **终端一定能恢复。** 无论正常 quit、Lua 报错、VM 被强制关闭还是 `os.exit`，
  都要把 tty 恢复原状。
- **只依赖 fd，不依赖 libuv 的 C 符号。** termbox_c.so 不链接 libuv。所有唤醒都通过
  管道完成，任何 libuv loop 都能用 `uv.new_poll` 监听管道。

## 3. 设计

### 3.1 Runtime 挂到外部 loop（P1）

```lua
local runtime = Runtime.new(terminal, model, {
    loop = "external",          -- 默认 "own"
    max_fps = 30,
    on_exit = function (reason, err) ... end,
})
runtime:start()                 -- 注册输入和渲染 handle 后立即返回
runtime:dispatch(msg)           -- 外部消息，例如 service handler 收到的 tick
runtime:quit()                  -- 关闭自己的 handle、恢复终端、调用 on_exit；不调用 uv.stop()
runtime:close()                 -- 同上，但不调用 on_exit
```

- `loop = "own"`：沿用 `run()`，行为不变。`run()` 在 external 模式下报错；
  `start()` 在 own 模式下也报错，避免混用。
- external 模式下 `signals` 默认为 `false`。信号归宿主管，需要时可以显式传入。
- `on_exit(reason, err)` 在 runtime 停止时只调用一次，在终端恢复**之后**：

  | reason | 触发 |
  |---|---|
  | `"quit"` | model 命令或外部代码调用了 `quit()` |
  | `"signal"` | 收到了显式注册的信号，`err` 是信号名 |
  | `"error"` | 回调里抛错，`err` 带 traceback |

  external 模式下回调出错时，runtime 先关闭并恢复终端，再调用 `on_exit("error", err)`。
  没有提供 `on_exit` 时，错误会从 luv 回调里重新抛出，交给宿主处理（service.lua 会记日志）。
- `quit()` 本身是幂等的。own 模式下，只在 `run()` 处于 loop 中时才调用 `uv.stop()`，与现在相同；
  own 模式的 `run()` 返回前也会调用 `on_exit`（`"quit"` 或 `"signal"`）。
- external 模式没有“loop 返回后再收尾”的时机，所以 `quit()` 直接恢复终端并通知宿主。

### 3.2 帧调度（P2、P3）

所有“需要重绘”的请求都走同一个 `schedule_render()`：

- 距离上一帧不足 `1000 / max_fps` 毫秒时，把渲染推迟到间隔满足为止；同一时间最多只有
  一个待执行的渲染。`max_fps` 默认 60，`max_fps = 0` 表示不限。
- 终端输入在帧间隔满足时立即渲染，保持按键手感；不满足时同样推迟。
- `runtime:request_frame(delay_ms)`：在 `delay_ms` 后重绘一次，即使 model 没有变化。
- `model:next_frame(now_ms)`：可选钩子。每帧渲染后调用一次，返回下一帧的延迟（毫秒），
  或者 `nil`（不需要）。高亮渐隐之类的动画只需要实现它，没有动画时进程完全空闲。

### 3.3 输入 watcher（P4）

C binding 里提供一个只等待描述符可读的线程（macOS 因 `poll(2)` 不支持 `/dev/tty` 使用无上限 `select(2)`，其他平台使用 `poll(2)`），通过管道通知宿主 loop：

```text
watcher 线程                              宿主 loop（service 线程）
select(tty, resize, ctrl) ──就绪──> write(notify) ──> uv.new_poll(notify) 触发
       ↑                                                  │
       │                                            tb_peek_event(0) 读空
       └──────────── read(ctrl) <── 'a'（重新布防）<───────┘
```

```lua
local notify_fd = native.watch_input()   -- 启动线程，返回通知管道的读端
native.input_rearm()                     -- 读空事件后调用：吞掉通知字节，让线程继续等待
native.unwatch_input()                   -- 停止并 join 线程（shutdown 时自动调用）
```

- 线程**只** `select`，从不读 tty。termbox 的读事件不是线程安全的，读事件始终在宿主线程里做。
- 一次通知后，线程等待宿主重新布防再 `select`，所以宿主处理慢时不会空转。
  在读空和重新布防之间到达的输入仍然可读，下一次 `select` 会立即返回，不会丢失唤醒。
- 线程屏蔽全部信号，SIGWINCH、SIGINT 等仍由其他线程处理。
- 不链接 libuv，不占线程池，也不需要新的 Lua VM。
- Runtime 的 `input` 增加 `"watcher"`。`auto` 的顺序为 `poll → watcher → timer`：
  Linux 继续直接 poll tty，macOS 改用 watcher；旧的 `thread` 模式已移除。
- `Terminal:watch_input()` / `Terminal:rearm_input()` 供不使用 Runtime 的应用直接调用。

### 3.4 所有权与自动恢复（P5、P6）

- 每个 VM 第一次 `require "termbox_c"` 时，创建一个 VM 级的 state userdata，
  作为所有导出函数的 upvalue。检查所有权只需要比较一次指针，`set_cell` 也能负担。
- `init()` 成功后记录 owner 为当前 VM。其他 VM 调用 `init` 会返回 `TB_ERR_INIT_ALREADY`
  （termbox 原有行为）。其他 VM 调用 `shutdown / clear / present / set_cell / poll / watch_input`
  等会直接报错：`terminal is owned by another Lua state`。
  `width`、`wcwidth`、`error_string` 等只读或无状态的函数不受限制。
- 统一的清理函数 `restore_all()` 依次执行：停止 watcher、`tb_shutdown`、还原 stdio。调用时机：
  1. `shutdown()`（`Terminal:close()`）；
  2. owner VM 的 state userdata 的 `__gc`。`lua_close` 时一定会执行，
     覆盖“service 被强制停止、没有执行 quit”的情况；
  3. `atexit`：第一次 `init` 成功时注册，覆盖 `os.exit` 和 `exit()`。
- 这三条路径用一把 mutex 串行化。`atexit` 里用 `trylock`，避免另一个线程持锁时卡住进程退出。

### 3.5 stdio 重定向（P7）

```lua
Terminal.new { redirect_stdio = "logs/app.log" }
```

- 在 `init` 之前把 fd 1、2 `dup2` 到该文件（追加写），并保存原 fd。
- `restore_all()` 时还原，所以 3.4 的三条路径都会把 stdout/stderr 还给终端，
  退出后的错误信息仍然能看到。
- termbox 写的是自己打开的 `/dev/tty`，不受影响。
- 底层 API：`native.redirect_stdio(path)`、`native.restore_stdio()`。也可以单独使用，
  例如在所有日志开始输出之前就调用。

### 3.6 256 色量化保留色相（P8）

色度（`max(r,g,b) - min(r,g,b)`）不小于 32 的颜色，不再映射到 232–255 灰阶，
只在 6×6×6 色立方里取最近的一个。接近灰色的颜色维持现有规则。
例如 RGB(14,66,30) 现在映射到 236（灰），改动后映射到 22（暗绿）。

### 3.7 增量提交（P9）

- `Terminal:present` 不再调用 `tb_clear`，改为维护一份 shadow，记录上一帧每个格子编码后的
  `ch / fg / bg / bold / italic`，只对变化的格子调用 `set_cell`。
  termbox 的 back buffer 在 `tb_present` 之后保持不变，所以没变的格子不需要重写。
- 终端尺寸变化，或者调用 `Terminal:invalidate()` 时，清空 shadow 并做一次全量提交。
- termbox 本身已经比较 back 和 front 来生成最少的输出。这一步省的是 Lua 到 C 的调用次数。

### 3.8 Canvas 文本快照（P10）

```lua
canvas:row_text(y)   -- 第 y 行的字符，跳过宽字符的 continuation 格
canvas:to_text()     -- 整个画布，行之间用 "\n" 连接
```

测试可以直接断言画面内容，不需要伪终端。

### 3.9 Table 组件（P11）

`require "termbox.table"`（也可以用 `termbox.Table`）：

```lua
local t = Table.new {
    columns = {
        { key = "sym", title = "合约", flex = 1, min = 6 },               -- 吃掉剩余宽度
        { key = "last", title = "最新", width = 9, align = "right",
          text = function (row) return fmt(row.last) end,                 -- 默认 tostring(row[key])
          style = function (row) return flashing(row) and HOT or nil end },-- 叠加在基础样式上
        { key = "bid", title = "买一", width = 9, align = "right", optional = true },
    },
    rows = list,
    title = " SHFE ", title_right = " 20 ",       -- 画在上边框上
    border = "single",  header = true,  padding = 1,  gap = 0,
    style = {}, header_style = {}, border_style = {}, title_style = {},
    row_style = function (row, index) end,
    wheel_step = 3,
}
t:set_rows(list); t:scroll_to(n); t:scroll_by(d)
t:update(msg)        -- 滚轮消息，或 { type = "scroll", delta = n }
t:view(canvas, rect)
```

- 宽度分配：固定列保持宽度；弹性列按权重分剩余空间，舍入余量给最后一个弹性列，不低于 `min`；
  放不下时从右往左去掉 `optional` 列。
- 单元格按显示宽度截断和对齐，补齐的空白也带样式，高亮能覆盖整个格子。
- 组件没有时间状态：闪烁之类由样式函数读应用自己的时间，配合 `next_frame` 出帧。

### 3.10 Headless Terminal

`require "termbox.headless"`：不需要 tty 的 Terminal。它实现了 Runtime 用到的全部接口，
包括 watcher 输入，所以 own 和 external 两种 loop 都能直接驱动：

```lua
local term = Headless.new { width = 80, height = 24, color_mode = "256", color_overrides = ... }
term:push { type = "text", text = "q" }   -- 已归一化的框架消息，会唤醒 loop
term:resize(100, 30)
term:text(); term:line(y); term:cell(x, y); term:find("文本") -- 最后一帧；find 返回显示列
term.frames
```

### 3.11 颜色按模式回退

```lua
Terminal.new { color_overrides = { [Color.rgb(14, 66, 30)] = { ["256"] = 22, normal = "green" } } }
encoder:override(color, map)
```

`"256"` 给调色板序号，`normal` 给 ANSI 颜色名（`black` … `bright_white`），`truecolor` 给另一个 RGB。
没有列出的模式仍然自动映射。

### 3.12 Canvas 复用与快速路径

- Runtime 在终端尺寸不变时复用同一个 Canvas，渲染前调用 `canvas:reset()` 原地清空；
  `reuse_canvas = false` 可以关闭。复用意味着 view 不能保留上一帧的 canvas 引用。
- `Canvas:text` 遇到纯可打印 ASCII 时走快速路径：不解码 UTF-8，原地改写 cell，
  每次调用只 normalize 一次颜色；结果与通用路径逐格一致（`tests/headless.lua` 对比验证）。
- ctpboard 一帧（162×30，6 张表约 90 行）：每帧新建 Canvas 2.56 ms → 复用 + 快速路径 0.89 ms。
  只复用 Canvas 时是 2.49 ms：主要开销在逐字符分配，而不在 Canvas 本身。

## 4. 兼容性

| 现有用法 | 影响 |
|---|---|
| `Runtime.new(t, m):run()` | 无。新增默认 `max_fps = 60` 只合并过密的帧，不推迟按键后的首帧 |
| `input = "auto"` | macOS 从 `thread` 变为 `watcher`，行为相同，不再占用线程池 |
| `native.poll / set_cell / present` | 仅 owner VM 能调用；单 VM 程序没有变化 |
| `Terminal:present` | 不再 `clear`；Canvas 每帧都会写满所有格子，结果相同 |
| 256 色输出 | 饱和的暗色从灰阶换成色立方，颜色更准确 |
| Runtime 复用 Canvas | view 若保存了 canvas 引用，下一帧会被清空；需要时传 `reuse_canvas = false` |

## 5. 实施计划

第一阶段（本轮）：3.1–3.8，加上测试；用新 API 改写 ctpboard 的 board.lua 作为验收。

第二阶段：3.9 Table 组件、3.10 headless Terminal、3.11 颜色按模式回退、3.12 Canvas 复用与快速路径；
ctpboard 的报价列改用 Table 作为验收。

## 6. 验收

- `make check` 全部通过，新增测试覆盖：external 模式的启动与退出、`on_exit` 的三种 reason、
  帧率上限、`next_frame`、watcher 的唤醒和重新布防（用管道模拟 tty）、所有权检查、
  `__gc` 自动恢复、stdio 重定向与还原、256 色量化、增量提交、`to_text`。
- `examples/prompt.lua` 在 macOS 上手工验证，行为不变。
- ctpboard 改用 `loop = "external"` 和 watcher 之后：
  - 去掉自己写的 50ms 帧循环和 stdio 重定向，空闲时不再定时唤醒；
  - q、Ctrl-C、`kill` 三种方式退出后终端都能恢复，退出码为 0；
  - 强制结束 board service（不执行 quit）后，终端仍然能恢复。

## 7. 实施记录（第一阶段）

改动：`src/termbox.c`（所有权、恢复、stdio、watcher、模块常驻）、`lib/tui/init.lua`（external、
帧调度、watcher 输入）、`lib/tui/terminal.lua`（`tty`、`redirect_stdio`、watcher、增量提交）、
`lib/tui/color_encoder.lua`、`lib/tui/canvas.lua`；新增 `tests/embedding.lua`、`tests/native.lua`。
`make check` 共 10 组测试全部通过。

实施中发现的问题：

- **luaopen 不能拿全局锁。** `tb_shutdown` 在 `tcsetattr` 里等 tty 输出被读走，期间持有 `g_lock`；
  如果另一个 VM 此时 `require "ltermbox"` 也要拿这把锁，两边会互相等待。模块常驻改用 `pthread_once`。
  测试里读 pty 的必须是另一个线程，也是这个原因。
- **模块常驻。** 在 macOS 上没有复现 `dlclose` 之后再调 atexit 导致的崩溃（dyld 似乎会处理），
  但 atexit 回调和 watcher 线程的代码都在模块里，所以仍然多保留一个永不释放的 `dlopen` 引用。
- **本机 luv 的问题（与本项目无关）。** Homebrew 的 luv.so 只要用过 `uv.new_thread()`，在
  `lua_close` 时就会在 `loop_gc` 里段错误，两行脚本即可复现。`tests/native.lua` 因此用 `os.exit(0)`
  结束（顺带走 atexit 恢复路径）。
- **增量提交会掩盖空转。** 没有变化的帧几乎不产生输出，从终端字节流上看不出程序是否在空转。
  ctpboard 就曾因为未显示字段的高亮一直没有过期，以 10 fps 空转。验证空闲时应直接统计帧数。

ctpboard 验收（`luajit entry.lua gtja-3`，盘后）：输入模式为 `watcher`；
q / Ctrl-C / SIGTERM 退出码都是 0，终端恢复；`tests/fake_check.py` 用假行情验证了高亮、
空闲 1.5 秒内 0 帧、以及 board 被强制停止（不执行 quit）后由 `__gc` 恢复终端。

## 8. 实施记录（第二阶段）

新增 `lib/tui/table.lua`、`lib/tui/headless.lua`；`color_encoder.lua` 加 overrides；
`canvas.lua` 加 `reset()` 和 ASCII 快速路径；Runtime 复用 Canvas。新增 `tests/table.lua`、
`tests/headless.lua`，`make check` 共 12 组测试全部通过。

ctpboard 的 `View.draw_column` 改为每个交易所一张 Table（列定义、样式函数复用原逻辑）。
原有 13 个离线测试（含按格子位置断言高亮底色）不改一行全部通过，说明几何布局与改造前一致；
`make e2e` 与 gtja-3 联机冒烟均通过。
