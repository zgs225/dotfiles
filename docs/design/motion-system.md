# 动效系统 · Motion System

> 本文件是桌面**动效强度、统一减少动态效果开关、picom 窗口动画与 EWW 微交互边界**的唯一权威依据。
> 视觉规范见 `song-modern.md`；交互反馈纪律见 `eww-interaction.md`。旧的"不做窗口动画 / 禁止
> scale、translate / reduced-motion 无需特判"等表述以本文件为准。

适用环境：Arch Linux + X11 + i3wm + picom（官方 13 动画）+ eww 0.5

---

## 1. 设计目标

1. **统一开关**：用一个状态文件 + 一个命令控制全桌面的动效强度，picom 窗口动画与 EWW
   组件微交互共用同一状态，不再各处特判。
2. **克制、快、可打断**：动效只做"状态变化的解释"，不做装饰；不阻塞点击反馈，不引入
   弹簧 / 弹跳 / 过冲 / 逐字动画。
3. **系统联动**：切换时同步 GNOME `enable-animations`，尊重系统级"减少动画"偏好。
4. **可关闭、可回滚**：关闭后窗口动画与 EWW 控件过渡立即停用，仅保留 `urgent-pulse`
   必要状态反馈；状态缺失或配置缺失都有安全默认值。
5. **单源实现**：窗口级动画由 picom 统一提供；EWW 只做控件级微交互，不重复实现窗口动画。

---

## 2. 标准强度 Token

所有动效时长与曲线从下表取值，不新增散值：

| Token | 时长 | 用途 |
|---|---|---|
| `motion-fast` | **120ms** | hover / focus / 颜色、透明度、边框等微交互；小控件状态切换 |
| `motion-standard` | **160–180ms** | 普通窗口 open/close、EWW 弹层 open、Rofi/Dunst open/close、控件状态过渡（EWW 标准取 160ms；picom 各规则 0.10–0.18s） |
| `motion-slow` | **240ms** | 大范围过渡上限（预留 token，当前未用于具体组件） |

**曲线**：
- 进入 / 常规：`cubic-bezier(0.2, 0, 0, 1)`（快出慢停，接近 ease-out）。
- 离开：`cubic-bezier(0.4, 0, 1, 1)`（ease-in，干脆收起）。
- 禁止 spring、bounce、overshoot、elastic 等回弹曲线。

**硬约束**：
- **除 `urgent-pulse` 与「进行中状态反馈」例外（见下）外，禁止任何无限循环动画**：唯一允许的 `infinite` 循环是
  bar 当前 workspace urgent 状态的 `urgent-pulse`（`1s ease infinite alternate`，仅透明度
  脉冲），以及 OCR 扫描进行中的扫描线/角标动画（登记见本节末）；其余动画不得无限循环。
- **进行中状态反馈例外（已登记）**：OCR 识别进行时，选区内允许一条扫描线
  在选区高度内竖向扫过、并与弧角标（见 `song-modern.md` §5A.3）入场/旋转同步，
  作为「处理中」唯一持续反馈。约束：仅 OCR 识别期间存在，识别完成/取消即停并清除；
  扫描线与角标旋转不得用 bounce/overshoot，匀速或 `motion-standard` 曲线扫过即可；
  `off`（减少动态效果）时降级为静态框 + 角标，不扫动（与 `urgent-pulse` 同为
  off 时保留的必要反馈类别，但以静止形式呈现）。此例外不扩展到其他任意持续动画。
- 静态元素不做持续动画；除 `urgent-pulse` 外的动画只由状态变化 / 窗口事件触发。
- 关闭动效（`off`）时，窗口动画与控件过渡变为即时切换，仅保留 `urgent-pulse`
  必要状态反馈（OCR 进行中反馈按上一条例外降级为静止呈现）；点击反馈仍须 ≤100ms。
- 每次交互只动必要属性（透明度 / 颜色 / 边框 / 克制的位移与缩放），不同时堆叠多种特效。

---

## 3. 架构

```
i3 autostart
  └─ exec --no-startup-id ~/.local/bin/picom-run
       ├─ 读状态文件 ${XDG_STATE_HOME:-$HOME/.local/state}/desktop-motion/mode
       ├─ 读 gsettings org.gnome.desktop.interface enable-animations
       └─ state=on 且 gsettings != false
            ├─ 是 → picom --config ~/.config/picom/picom.conf      (动画 ON)
            └─ 否 → picom --config ~/.config/picom/picom-off.conf (动画 OFF，缺失回退 picom.conf)

~/.local/bin/motion-mode on|off|toggle
  ├─ flock 串行化 + 原子写状态文件
  ├─ 同步 gsettings set org.gnome.desktop.interface enable-animations true|false
  ├─ 尽量通知 EWW: timeout 2 eww update motion_mode=<on|off> --no-daemonize（失败忽略）
  └─ 优雅重启 picom（TERM 等待退出 → 超时 KILL → i3-msg exec ~/.local/bin/picom-run；
      i3-msg 不可用回退 setsid nohup ~/.local/bin/picom-run）

EWW
  ├─ deflisten motion_mode 通过 motion-watch.sh 监听状态文件并更新变量（on|off）
  └─ 仅做控件级微交互（hover/focus/active、开关/滑块/进度/指示器），使用 §2 token；
     motion_mode=off 时取消除 urgent-pulse 外的 transition/animation

切换入口（CLI）: ~/.local/bin/motion-mode on|off|toggle
```

- **picom**：使用官方 13 动画能力（`.chezmoitemplates/picom-anim-rules`），实际范围为：
  普通窗口 open/close/show/hide、EWW 弹层 open、Rofi open/close、Dunst open/close。
  EWW 弹层 **close 不设动画**：`open-popup.sh` 的 `prehide()` 在销毁前把窗口不透明度置 0
  以防闪屏，close 动画不可见，默认即时关闭；EWW bar / popup-scrim / rec-frame 不参与动画。
  配置由 picom owner 维护为两份：`~/.config/picom/picom.conf`（动画 ON）与
  `~/.config/picom/picom-off.conf`（动画 OFF）。两份配置均保持既有 shadows / blur /
  rounded corners / opacity-rule / exclude 不变量，仅动画相关项不同。
- **EWW**：仅做控件级微交互（hover/focus/active、开关/滑块/进度/指示器）的颜色 / 透明度 /
  边框 / 盒阴影等过渡，时长取 §2 token（fast 120ms / standard 160ms）；不承担窗口级动画
  （弹层 open 由 picom 提供）。禁用状态下取消除 `urgent-pulse` 外的所有 transition /
  animation。当前 EWW 不含动效开关 UI，开关通过 CLI `~/.local/bin/motion-mode`。
- **i3**：`dot_config/i3/config.tmpl` 的 picom autostart 行调用
  `~/.local/bin/picom-run`（`useI3` 即启用，不再排除 VM）。无 3D 加速的 VM
  （如 virtio-gpu 未开 virgl，`picom --diagnostics` 报 `Accelerated: 0`）
  由 `picom-run` 自动回退 `--backend xrender --blur-method none`：glx 后端
  在 llvmpipe 上不重绘窗口内容（yshui/picom#1030），xrender 可正常重绘、
  仅失去 GL 专属的 dual_kawase blur。硬件加速（真机 / PVE `virtio-gl`）
  时保持配置的 glx 后端。

---

## 4. 状态文件与命令

### 4.1 状态文件

- 路径：`${XDG_STATE_HOME:-$HOME/.local/state}/desktop-motion/mode`
- 内容：`on` 或 `off`（单行）；**文件缺失 / 读取失败 / 内容非法均默认 `on`**。
- 写入：`motion-mode` 用同目录临时文件 + `mv` 原子替换，并使用
  `${XDG_STATE_HOME:-$HOME/.local/state}/desktop-motion/mode.lock` 上的 `flock` 串行化。
- 锁 fd 不传给长生命周期子进程（`9>&-`），避免 picom / EWW 调用继承锁导致死锁。

### 4.2 `motion-mode` 用法

```bash
~/.local/bin/motion-mode            # 等价 status，输出 on|off
~/.local/bin/motion-mode status     # 只读，输出 on|off
~/.local/bin/motion-mode on         # 开启动画（gsettings=true，picom 动画配置）
~/.local/bin/motion-mode off        # 减少动态效果（gsettings=false，picom 无动画配置）
~/.local/bin/motion-mode toggle     # 在 on/off 间切换
~/.local/bin/motion-mode --help
```

行为要点：
- `status` 不写状态、不重启任何进程；stdout 仅为 `on` 或 `off`，便于脚本消费。
- `on` / `off` / `toggle`：
  1. 加锁并重新读取当前模式；
  2. 原子写状态文件；
  3. 同步 `gsettings set org.gnome.desktop.interface enable-animations true|false`
     （命令缺失或失败忽略）；
  4. 模式实际变化（或 gsettings 偏好漂移需纠正）时：通知 EWW，并优雅终止当前用户的
     `picom`（TERM，最多等 3s，仍存活则 KILL），再启动 `~/.local/bin/picom-run`；
     启动优先 `i3-msg exec --no-startup-id ~/.local/bin/picom-run`，i3-msg 不可用或失败时
     回退 `setsid nohup ~/.local/bin/picom-run`；
  5. 同模式重复调用幂等：不重复重启 picom，仅确保状态文件与 gsettings 同步。
- 输出当前生效模式到 stdout。

### 4.3 `picom-run` 配置选择

`~/.local/bin/picom-run [picom 参数...]` 最终执行 `exec picom --config "$cfg" "$@"`：

| 状态文件 | gsettings `enable-animations` | 配置 |
|---|---|---|
| `on`（或缺失/非法） | `true` / 读取失败 / 非 `false` | `~/.config/picom/picom.conf` |
| `on`（或缺失/非法） | `false` | `~/.config/picom/picom-off.conf` |
| `off` | 任意 | `~/.config/picom/picom-off.conf` |

- 仅当 `gsettings get ...` 输出为 `false` 才视为禁用；gsettings 不可用或报错时按未禁用处理。
- 选中的 `picom-off.conf` 不存在时回退到 `picom.conf`，保证配置缺失不会让合成器起不来。
- 传入参数原样追加在 `--config "$cfg"` 之后。
- 软件渲染回退：`picom --diagnostics` 报 `Accelerated: 0` 且调用方未显式指定
  `--backend` 时，追加 `--backend xrender --blur-method none`（stderr 一行提示）；
  诊断本身失败则保持配置后端，不因探测失败而起不来合成器。

---

## 5. EWW `motion_mode` 契约

- 全局变量名：`motion_mode`，取值 `on` | `off`；初始值与默认值均为 `on`。
- 数据源：与 `motion-mode` 相同的状态文件
  `${XDG_STATE_HOME:-$HOME/.local/state}/desktop-motion/mode`；实现为
  `(deflisten motion_mode :initial "on" "~/.config/eww/scripts/motion-watch.sh")`，
  `motion-watch.sh` 只读状态文件（inotifywait 监听目录），不回调 eww，遵守
  `eww-interaction.md` §6.2。
- 主动通知：`motion-mode` 状态变更后尝试
  `timeout 2 eww update motion_mode=<on|off> --no-daemonize`，失败静默忽略；
  `deflisten` 监听状态文件是最终一致性的安全网。`eww update motion_mode=<on|off>
  --no-daemonize` 只即时改变量、不写状态文件；持久切换必须走 `motion-mode`。
- 组件行为：`motion_mode=off` 时 `.motion-off` 取消除 `urgent-pulse` 外的 transition /
  animation，仅保留 `urgent-pulse` 必要状态反馈；`on` 时只使用 §2 token，除 `urgent-pulse`
  外禁止任何无限循环动画。
- 切换入口：CLI `~/.local/bin/motion-mode on|off|toggle`。EWW 组件仅通过 `motion_mode`
  读取状态并应用 `.motion-on` / `.motion-off`，不直接写状态文件、不直接杀/启 picom。

---

## 6. 验证要点

> 真机切换会重启 picom（短暂闪烁），由 lead/verifier 在桌面会话中执行；开发阶段只做
> 语法与静态检查，不运行 `on/off/toggle` 重启当前桌面 picom。

```bash
# 1) 语法
bash -n ~/.local/share/chezmoi/dot_local/bin/executable_picom-run
bash -n ~/.local/share/chezmoi/dot_local/bin/executable_motion-mode

# 2) 状态读取与模板
chezmoi apply ~/.local/bin/picom-run ~/.local/bin/motion-mode ~/.config/i3/config
~/.local/bin/motion-mode status            # 应输出 on 或 off（缺失默认 on）
grep -n 'picom-run' ~/.config/i3/config    # i3 不再直接起 picom --config ...

# 3) 切换闭环（真机）
~/.local/bin/motion-mode off
~/.local/bin/motion-mode status            # off
gsettings get org.gnome.desktop.interface enable-animations   # false
pgrep -af picom                            # 仅一个进程，命令行含 picom-off.conf
# motion-mode 已尽力执行 timeout 2 eww update motion_mode=off --no-daemonize；
# 即使通知失败，motion-watch.sh 的 deflisten 也会读状态文件更新变量
sleep 0.2
eww get motion_mode                        # off
# 手动仅改变量（不写状态文件）的语法：
eww update motion_mode=on --no-daemonize   # 只影响当前变量，下一次 mode 变更仍以状态文件为准
~/.local/bin/motion-mode on                # 反向验证，含 dup 检查
pgrep -c -x picom                          # 应为 1
~/.local/bin/motion-mode on                # 幂等，不重复重启
eww get motion_mode                        # on
~/.local/bin/motion-mode toggle            # 再切一次并核对

# 4) 配置缺失回退（可临时改名 picom-off.conf 后直接跑 picom-run --dry-run 类检查，
#    或静态核对脚本逻辑；不要在桌面会话中留下半启动的 picom）
```

判据：
- `status` stdout 严格为 `on`/`off`；状态文件原子更新、无残留临时文件。
- `off` 时无窗口动画（fade/scale/translate）且控件过渡即时；`on` 时仅有 §2 允许的短过渡；
  两种模式下唯一保留的无限循环是 `urgent-pulse` 必要状态反馈。
- 任意时刻当前用户仅有一个 picom 进程，且配置与状态 + gsettings 一致。
- EWW `motion_mode` 与状态文件一致（`deflisten` watcher 与 CLI 通知最终收敛），eww daemon 正常。
- OCR 进行中：`on` 时扫描线扫过选区且弧角标入场/旋转同步，识别结束即停；
  `off` 时同位置静态呈现（不扫动）；取消/失败均清除扫描线，不得残留循环。
- 锁 fd 不泄漏到 picom / eww 子进程。

---

## 7. 回滚要点

- **快速回滚（仅绕过包装）**：`motion-mode on`（或手动确保状态文件为 `on`）后，i3 用
  `picom --config ~/.config/picom/picom.conf` 启动即可；`picom-run` 在缺失
  `picom-off.conf` 时本身也会回退到 `picom.conf`。
- **完整回滚涉及文件**（tracked 修改 + untracked 新增）：
  - picom：`dot_config/picom/picom.conf.tmpl`（tracked）；新增
    `dot_config/picom/picom-off.conf.tmpl`、`.chezmoitemplates/picom-base`、
    `.chezmoitemplates/picom-anim-rules`（untracked）。
  - EWW：`dot_config/eww/styles/**`、`dot_config/eww/components/**`、
    `dot_config/eww/eww.scss.tmpl`（tracked）；新增
    `dot_config/eww/scripts/executable_motion-watch.sh`（untracked）。
  - i3/脚本：`dot_config/i3/config.tmpl`（tracked）；新增
    `dot_local/bin/executable_motion-mode`、`dot_local/bin/executable_picom-run`（untracked）。
  - 文档：`docs/design/motion-system.md`（新增 untracked）；
    `docs/design/song-modern.md`、`docs/design/eww-interaction.md`、
    `docs/design/picom-rules-migration.md`（tracked 修改）。
- **当前变更在工作区尚未提交时**：
  1. 还原 tracked 修改：`git checkout --` 上述 tracked 文件/目录（`dot_config/picom/picom.conf.tmpl`、
     `dot_config/eww/styles`、`dot_config/eww/components`、`dot_config/eww/eww.scss.tmpl`、
     `dot_config/i3/config.tmpl` 及三份 docs）；
  2. 删除上述 untracked 新增文件（`rm -f` 列表，含 `docs/design/motion-system.md`）；
  3. 定点 `chezmoi apply` 受影响目标（picom / EWW / i3 配置与相关脚本；勿全量 apply）；
  4. 重启 picom / EWW（i3 的 autostart 行变更需 reload/重启 i3 生效）。
- **变更已提交后**：用 `git revert <commit>`（或 `git revert <base>..<tip>`）还原，随后同样做
  定点 `chezmoi apply` 并重启 picom / EWW；不要直接改 `~/.config` 渲染产物。
- 状态文件可保留（缺失默认 `on`，不影响回滚后的直接 picom 启动）；如需彻底清理，
  删除 `${XDG_STATE_HOME:-$HOME/.local/state}/desktop-motion/` 即可。
