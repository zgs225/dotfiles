# HiDPI 尺度系统：去硬编码方案（待审核）

> 目标：把"应用启动时为适配 DPI 而硬编码的 SCALE 等环境变量/像素常量"收敛到**一个可计算的尺度模型**，
> 让同一套 chezmoi 配置在 1080p / 1440p(2K) / 2560x1600 / 2160p(4K) / 超宽 / 电视 上都能得到正确的 UI 尺寸。
> 本文只给方案，不含实现。审核通过后按 §6 分阶段落地。

---

## 0. TL;DR 与需要拍板的 5 件事

**结论**：可以用 chezmoi 计算，但**不能放在 `.chezmoi.yaml.tmpl` 的 `data:` 里**——那里是 `chezmoi init` 时烘焙进
`~/.config/chezmoi/chezmoi.yaml` 的（实测该文件停留在 11-26，`isVM: false` 已冻结）。正确位置是
`.chezmoitemplates/` 里的**单一 partial**，它每次 `apply/diff/status` 都重新求值（实测同一个 partial 在
`DISPLAY=:0` 下产出 51、`env -u DISPLAY` 下产出 32）。这与 chezmoi 官方对"动态环境数据"的建议一致：
*"Dynamic environment data should be read from templates using the `output`, `fromJson` … functions."*

**现状是 4 套尺度真值并存**（§2.1），不是"几个环境变量"那么简单：`eww-sizes` 手调表、`screenrecord.sh`
运行时档位表、displayctl 宽度分档函数、`20-rofi-dpi` 的 144 基线算术。改一个档位要动 4 处。

**需要你拍板**：

| # | 决策 | 推荐选项 |
|---|------|----------|
| D1 | 谁是"本屏该用多少 DPI"的所有者 | **displayctl 继续拥有**（它已管 EDID 指纹/profile/热插拔），chezmoi 只消费 |
| D2 | 档位表放哪 | **单一 `.chezmoitemplates/scale`**，`data:` 只放机器常量，绝不放 DPI |
| D3 | 各档尺寸怎么来 | **96 档保留手调表**，其余档 = `round(基准144表 × s/1.5)`（实测可字节复现现 168/192 档） |
| D4 | 数值型 scale env 放哪 | **只在 per-app wrapper**，不 export 到会话（GTK4 无 `GDK_DPI_SCALE`，全局 `GDK_SCALE` 会让 GTK4 文字双缩放） |
| D5 | 是否给 displayctl 加 PPI 模式 | Phase 3 可选（改 Go 仓库），不加也能覆盖常见分辨率 |

---

## 1. 范围与方法

- 盘点范围：chezmoi 源（542 个受管路径）+ `~/.local/bin` 非受管 wrapper + eos-bootstrap + displayctl Go 仓库。
- 4 个只读 explorer 并行扫描 + 2 个联网调研 agent；所有 `file:line` 均为实测。
- 实证手段：`chezmoi execute-template`、`xrdb -query`、`xrandr --query`、`displayctl current --json`、
  `stat ~/.config/chezmoi/chezmoi.yaml`、`chezmoi data`。

---

## 2. 现状盘点：硬编码都长在哪

### 2.1 四套并存的"尺度真值"（根因 #1）

| # | 位置 | 内容 | 触发时机 |
|---|------|------|----------|
| T1 | `.chezmoitemplates/eww-sizes:12,15-24` | 读 `xrdb` → 两套字面量 JSON（96 档 32 键 / 144 档 34 键）+ 两个魔数比例 `7/6`、`4/3` | `chezmoi apply` |
| T2 | `dot_config/i3/scripts/executable_screenrecord.sh:131-138` | `dpi_font_size()`：`≥192→26, ≥168→23, ≥144→20, else 15` | 录像开始时 |
| T3 | `~/Workspace/Golang/displayctl/internal/dpi/dpi.go:11` | `width>=3000→192, >=2700→168, >=2000→144, else 96` | 会话启动 + 热插拔 |
| T4 | `dot_config/display/post-switch.d/executable_20-rofi-dpi:8-19` | `scale=dpi/96`、`rel=scale/1.5`、font `12·scale`、pad `8·scale`、icon `1.333·scale` | 每次切换 |

叠加问题：

- T1 的档位阈值 `<144 / ≥144 / ≥168 / ≥192` 与 T3 的宽度阈值**语义不同**（一个吃 DPI，一个吃 resolution 宽度），
  却表达同一个概念。
- T1 的 `<144` 直接落到 96 档手调表 ⇒ **1.25x(120 DPI) / 1.375 的屏幕会得到 1x 尺寸的 eww**（真实 bug）。
- T3 用"宽度"当代理：实测反例见 §5.3，同一 3840 宽在 24" 上应是 2.0x、在 55" 电视上应是 1.0x。

### 2.2 固定 DPI 常量（根因 #2：policy 与 value 混写）

| 位置 | 值 | 说明 |
|------|----|------|
| `dot_config/display/config.toml:18` | `dpi = 168` | 生成型 profile 的兜底 |
| `dot_config/display/profiles/laptop-only.toml:22` | `value = 168` | 覆盖上面的 168（重复） |
| `dot_config/display/profiles/dock-extend.toml:30` | `value = 168` | 第三次 168 |
| `dot_config/display/profiles/sunshine.toml:9` | `value = 192` | 串流虚拟屏 |
| `dot_config/display/profiles/{monitor.toml.tmpl:6,9, xrdp.toml:8}` | `tiers = true` | 走 T3 宽度分档 |
| `dot_config/i3/scripts/executable_lock.sh.tmpl:78`、`screenrecord.sh:134` | `${dpi:-96}` | 两处 96 兜底 |

### 2.3 SCALE 类环境变量（用户直接问的那一类）

| 位置 | 变量 | 取值方式 | 问题 |
|------|------|----------|------|
| `dot_local/bin/executable_bowel:16-21` | `GDK_SCALE` | `awk int((dpi+48)/96)` | 自算整数档；`-F': *'` 一种 awk 方言 |
| `dot_local/bin/executable_thunar:21-33` | `GDK_SCALE`, `GDK_DPI_SCALE` | `TEXT_SCALE=1.00` 常量 + 同一 `int((dpi+48)/96)` | 第二份重复实现，`gsub` 另一种方言 |
| `dot_local/bin/executable_remmina:45-58` | `GDK_SCALE`, `GDK_DPI_SCALE` | 与 thunar **逐行相同**（同样 `TEXT_SCALE=1.00`） | 第三份重复实现 |
| `~/.local/bin/dingtalk`:6-14（**非 chezmoi 受管**） | `--force-device-scale-factor`, `QT_QPA_PLATFORM`, `QT_AUTO_SCREEN_SCALE_FACTOR` | `case 192*→2.0 144*→1.5 *→1.0` | **无 168 分支 ⇒ 当前 168 会话渲染 1.0x**；且该文件在 dotfiles 里没有源 |
| `dot_xprofile:19-27` | `QT_QPA_PLATFORMTHEME=gtk3`, `ELECTRON_OZONE_PLATFORM_HINT=auto` | 静态（无数值） | 健壮：靠 Xft.dpi 驱动，无需数字 |
| `dot_config/bilibili-flags.conf:1-5` | — | 只有 GPU 开关 | Electron 应用**完全没有 scale 杠杆** |
| `dot_local/bin/executable_wechat2:15` | — | 只有 HOME 隔离 | 同上 |
| `dot_config/gtk-3.0/settings.ini.tmpl:6` | `gtk-cursor-theme-size = 0` | 交给 GTK | 正确做法，保持 |
| `dot/gtk-4.0/settings.ini.tmpl:6` | 同上 | | |

受管 wrapper 里 **3 份逐行同构的 `int((dpi+48)/96)` 实现**（thunar / remmina / bowel），加上一处非受管的
第四种写法（dingtalk）——这是用户所说"application 启动时硬编码 SCALE"的核心形态。

eos-bootstrap 侧零命中（无 Xorg conf / Xresources / 系统级 DPI），唯独
`ansible/roles/display/tasks/lightdm.yml:23` 的 greeter 字体固定 10pt，且 greeter 的 X server 不跑 displayctl
⇒ **永远没有 DPI 杠杆**（登记为已知飞地）。

### 2.4 完全没有缩放的 px 常量（根因 #3：px 与 DPI 解耦后无人负责）

按"改动收益/风险"排序（数字 = 硬编码点数量）：

| 文件 | 点数 | 典型值 |
|------|-----:|--------|
| `dot_config/eww/styles/*.scss.tmpl`（17 个） | ~150 | `padding: 22px`、开关 `50×28` / `42×24`、圆点 `8px/9×9`、`letter-spacing: 2px`、`min-height: 300px` |
| `dot_config/i3/config.tmpl` | 7 | `gaps inner 8`、`default_border pixel 2`、`resize 10 px`；`font pango:LXGW WenKai 10` |
| `dot_config/dunst/dunstrc.tmpl` | 12 | `width 300`、`padding 10`、`max_icon_size 28`、`offset (12,12)`、`gap_size 8` |
| `dot_themes/catppuccin-glass/gtk-3.0/gtk.css.tmpl` | ~40 | 菜单/登录界面 `6px 12px`、`font-size 13px/16px/18px/20px`、`min-width 296px` |
| `dot_config/rofi/themes/launchpad.rasi.tmpl` | ~25 | `width 480`、`radius 24px`、`calc(50% - 560px)`、`"Roboto 12"`——**整文件不 import `/tmp/rofi-dpi.rasi`** |
| `dot_config/Kvantum/.../*.kvconfig.tmpl` | ~20 | `small_icon_size=20`、`check_size=16`、`toolbar_icon_size=16` |
| `dot_config/wezterm/config/fonts.lua:5` + `appearance.lua:57-62` | 2 | `font_size = 13`、`window_padding={5,5,10,5}` |
| `dot_config/picom/picom.conf` | 2 | `corner-radius = 5`、`shadow-radius = 12` |
| `dot_config/i3/scripts/lock-render.py.tmpl` | 8 | 印章/时辰/落款 pt 字号（22/36/72/18） |
| `rofi` 其他主题 + `gtk-4.0/gtk.css.tmpl` | ~20 | 与上重叠的半径/内边距 |

另有 3 处"DIP 值重复但含义应统一"的漂移：圆角 `5px` 出现在 eww/picom/gtk/rofi 四家；`LXGW WenKai` 字号在
i3/dunst/gtk3/gtk4/fcitx5 声明 5 次且 10 vs 11 不一致；`popupFontSize*26` 在 eww 与 screenrecord 各算一次。

### 2.5 无杠杆应用（需要 wrapper，且当前完全没管）

bilibili（electron45）、WeChat 主实例、QQ Music、Wemeet、Responsively、lightdm-gtk-greeter。
clash-verge 的菜单已由 eww systray 收编（docs/design/song-liquid-glass.md:357），不算。

### 2.6 盘点结论

三个根因，一个比一个深：

1. **同一概念 4 套求值点**（档位表 / 宽度函数 / 基线算术），改一处必漏三处。
2. **policy 与 value 混写**：`168` 既是"这台机器的选择"又是"代码里的常量"，导致换屏只能手改。
3. **px 与 DPI 没有统一责任层**：约 300 个字面量 px，随 DPI 变化完全不响应；其中一部分（i3 gaps、边框）
   本来*应该*随 DPI 变，另一部分（1px 发丝线）*应该*保持 1px。

---

## 3. 调研结论（带出处）

### 3.1 chezmoi 三层数据，只有一层是"活的"

| 层 | 文件 | 何时求值 | 能否放 DPI |
|----|------|----------|-----------|
| 静态 | `.chezmoidata.$FMT`、`.chezmoidata/` | 每条命令读一次 | ✗ 官方明确"cannot be templates" |
| 烘焙 | `.chezmoi.$FMT.tmpl` 的 `data:` | **仅 `chezmoi init`**（`apply --init` 才重算） | ✗ 会无限期陈旧 |
| 实时 | `*.tmpl`、`.chezmoitemplates/*` | **每次 apply/diff/status** | ✓ 唯一正确位置 |

出处：<https://www.chezmoi.io/reference/special-files/chezmoi-format-tmpl/>、
<https://www.chezmoi.io/reference/special-files/chezmoidata-format/>、
<https://www.chezmoi.io/reference/templates/functions/output/>（"The execution occurs **every time** that the
template is executed … idempotent and fast"）。

本机实证：`~/.config/chezmoi/chezmoi.yaml` mtime = 11-26，而源模板 mtime = 11-25；`isVM` 仍是 `false`。
统一化执行成本：partial 每被一个文件 `includeTemplate` 就 fork 一次 shell（34 个 eww 文件 = 34 次），
因此**每个 partial 只允许一次 `output`**，结果用 `dict` 传下去。

**禁止**：在 `post-switch.d` hook 里调 chezmoi。实测会
`chezmoi: timeout obtaining persistent state lock`；且 chezmoi 自己的警告是脚本"break chezmoi's declarative
approach"，而热插拔场景下已启动的进程本来也不会重读环境变量。

### 3.2 工具链矩阵（X11 下真正有效的杠杆）

| 目标 | 机制 | 分数支持 | 备注 |
|------|------|----------|------|
| Xft/GTK/Qt/i3 字体 | `Xft.dpi` | 浮点 | 已有，**免费**；只影响字体/pt，不影响 px |
| GTK3 | `GDK_SCALE` + `GDK_DPI_SCALE` | 整数 + 浮点（文字） | `GDK_SCALE=1.5` 被 `atol()` 吞成 1 |
| GTK4 | `GDK_SCALE` | 整数（X11） | **无 `GDK_DPI_SCALE`** ⇒ 全局设 `GDK_SCALE` 会让 GTK4 文字双缩放 |
| Qt5 | `QT_ENABLE_HIGHDPI_SCALING=1` + `QT_SCALE_FACTOR` | 浮点 | 需 `QT_SCALE_FACTOR_ROUNDING_POLICY=PassThrough` |
| Qt6 | 默认开启 | 浮点 | `QT_SCREEN_SCALE_FACTORS` 官方"not recommended" |
| Electron/Chromium | `--force-device-scale-factor=S` | 浮点 | 不设则从 GTK 推导（`ELECTRON_OZONE_PLATFORM_HINT=auto` 下通常够） |
| Firefox | `layout.css.devPixelsPerPx` | 浮点 | 默认 -1.0 跟随系统 |
| Java | `-Dsun.java2d.uiScale` | **整数**（截断） | |
| i3 gaps/border | 无 | — | `gaps inner N` / `default_border pixel N` 是**物理 px**，i3 不会帮你缩放 |
| i3bar | `logical_px()` | — | 但 `dpi/96 < 1.25` 时原样返回（1.25x 屏被当 96） |
| cursor | `Xcursor.size` | 需吸附 | 主题只有 24/32/48/64 名字尺寸，非整数会被重采样 |

出处：<https://docs.gtk.org/gtk3/x11.html>、<https://docs.gtk.org/gtk4/x11.html>、
<https://doc.qt.io/qt-6/highdpi.html>、<https://wiki.archlinux.org/title/HiDPI>、
<https://wiki.archlinux.org/title/Xorg#Display_size_and_DPI>、
<https://i3wm.org/docs/userguide.html>、<https://raw.githubusercontent.com/i3/i3/next/libi3/dpi.c>。

**X11 天花板**：`Xft.dpi` 是 root window 的 X resource，整屏一个；GTK 对每个 RandR output 调
`gdk_monitor_set_scale_factor(monitor, x11_screen->window_scale)` ⇒ Xorg 下没有真正的逐屏分数缩放
（ArchWiki HiDPI#Multiple_displays、Qt "X11 provides either global logical DPI or per-screen physical DPI"）。
所以"每屏一个档位"在本机不成立，只能选一个会话档位；业界做法（Omarchy）是取所有输出中**最小**的档位。

### 3.3 档位共识

`96 × scale`，25% 粒度：`1.0 / 1.25 / 1.5 / 1.75 / 2.0 / 2.25`。GNOME/GTK 官方博文原话：
*"The common fractional scales are 125%, 150%, 175%, 200% and 225%."*（
<https://blogs.gnome.org/gtk/2024/03/07/on-fractional-scales-fonts-and-hinting/>）
Qt 建议：*"Integer scale factors … are preferred … 'Rounding' the scale factor to 25% increments can also give
good results. Setting the scale factor or DPI to the exact physical display DPI may not give good visual results."*

已知代价：1.25 / 1.75 下 GTK3 整数缩放 + 位图资产会发软；1.0 与 2.0 最锐利。**不要**用"精确物理 DPI"
（如 188.7 → 1.97）——这正是本机 pin `168` 而不是 `192` 的合理性来源。

---

## 4. 目标架构

```
                       ┌──────────────────────────────────────────────┐
     displayctl ──────►│ 会话真值（唯一所有者，启动 + 热插拔）          │
     (Go, v1.5.0)      │  Xft.dpi / Xcursor.size / DISPLAYCTL_*        │
                       └───────────────┬──────────────────────────────┘
                                       │  xrdb -query  (只读)
                                       ▼
                    .chezmoitemplates/scale   ← 唯一求值点（每 render 一次）
                    dpi → scale → {px 表, rel, assetScale, env 字典}
                                       │
      ┌────────────┬──────────────┬────┴─────┬──────────────┬────────────────┐
      ▼            ▼              ▼          ▼              ▼                ▼
  eww-sizes    i3 gaps/        dunst/     gtk css/      scale.env        rofi 主题
  (eww 34 文件) border/font   picom      kvantum/      (0600, 静态)      (.rasi @import)
                              wezterm    lock pt            │
                                                           ▼
                                              per-app wrapper（只读 env，不自算）
                                              thunar / bowel / dingtalk / bilibili / wechat2

      runtime 支路（热插拔，不碰 chezmoi）：
      post-switch.d/15-scale-env → ~/.local/state/scale/runtime.env   （wrapper 优先读它）
      post-switch.d/20-rofi-dpi  → /tmp/rofi-dpi.rasi                 （保持唯一生产者）
```

四条不变量（后面每个阶段都要守住）：

1. **一个求值点**：任何地方需要"当前尺度"，只能来自 `.chezmoitemplates/scale`（静态）或
   `~/.local/state/scale/runtime.env`（动态），不允许第三方重新读 `xrdb` 后自己算。
2. **单一 shell 调用**：partial 内部最多一次 `output`；fallback 链在模板里用 `fromToml` 读
   `dot_config/display/config.toml`（已验证 `fromToml` 可用），不额外 fork。
3. **不跨层**：hook 不调 chezmoi；chezmoi 不写 `/tmp`；运行时档位变化不触发 `apply`。
4. **字体走 pt，几何走 px**：pt 交给 `Xft.dpi` 免费缩放；只有 px 几何进 scale 字典。

### 4.1 `.chezmoitemplates/scale` 的输入与输出

输入解析优先级（前一个成功即止，全部失败落到 96）：

1. `CHEZMOI_SCALE` 环境变量（测试/无头 apply 用，例：`CHEZMOI_SCALE=168`）
2. `xrdb -query Xft.dpi`（会话内 apply，唯一常态路径）
3. `dot_config/display/config.toml` 的 `[defaults] dpi`（无 DISPLAY 时；修掉今天"静默退化成 96"的坑）
4. `96`

输出 dict（JSON 化后供 `fromJson` 消费）：

```json
{"dpi":168, "scale":1.75, "rel":1.1667, "tier":"175",
 "px":{"barHeight":51,"iconSize":27,"fontSize":22,"popupFontSize":23, "...":"..."},
 "env":{"GDK_SCALE":"2","GDK_DPI_SCALE":"0.5","QT_SCALE_FACTOR":"1.75",
        "QT_ENABLE_HIGHDPI_SCALING":"1","QT_SCALE_FACTOR_ROUNDING_POLICY":"PassThrough",
        "ELECTRON_SCALE":"1.75","FIREFOX_UI_SCALE":"1.75","XCURSOR_SIZE":"42"}}
```

`env` 字典由**一个** `scale.env` 文件承载；session-wide 只允许"惰性"变量（`QT_QPA_PLATFORMTHEME=gtk3` 之类），
数值型变量（`GDK_SCALE`）只在 wrapper 里 `export`——见 D4 与 §5.4。

---

## 5. 尺度模型

### 5.1 档位阶梯（`scale = dpi/96`，吸附到 25%）

| scale | DPI | 典型设备 | 备注 |
|------:|----:|----------|------|
| 1.00 | 96 | 1080p 24"/27"、4K 55" 电视、29" 2560x1080 | 保留手调表 |
| 1.25 | 120 | 1440p 24"/27"、34" 3440x1440、1080p 15.6"（1.47→1.5 更近时） | 今天会被错当成 96 |
| 1.50 | 144 | 1440p 笔记本、4K 32"、1080p 15.6" | 手调基准 |
| 1.75 | 168 | 2560x1600 16"（物理 189 PPI，取舒适值）、4K 27" | 本机当前 |
| 2.00 | 192 | 4K 24"、2560x1600 16"（整数派） | |
| 2.25 | 216 | 4K 27" @225% | 上界，超出 clamp |

### 5.2 尺寸公式（唯一一条）

```
rel  = scale / 1.5                    # 相对手调基准
px[k] = round(base144[k] * rel)       # 除 scale==1.0 外全部档位
scale == 1.0 → 沿用现有 96 手调表（barHeight 32，而非 29）
```

**已验证可字节复现当前输出**：`barHeight 51 / iconSize 27 / fontSize 22 / popupFontSize 23`（168）、
`59 / 31 / 25 / 27`（192）。即 P1 阶段在 1.75 与 2.0 上应当是**零视觉变化**，风险集中在 1.0/1.25 两档
（今天 1.25 用的是 1.0 表，属于 bug 修复而非回归）。

生成后的关键值：

| key | 1.0 | 1.25 | 1.5 | 1.75 | 2.0 | 2.25 |
|-----|----:|-----:|----:|-----:|----:|-----:|
| barHeight | 32 | 37 | 44 | 51 | 59 | 66 |
| iconSize | 15 | 19 | 23 | 27 | 31 | 35 |
| fontSize | 13 | 16 | 19 | 22 | 25 | 29 |
| popupFontSize | 15 | 17 | 20 | 23 | 27 | 30 |
| cellPad | 24 | 30 | 36 | 42 | 48 | 54 |
| controlW | 320 | 400 | 480 | 560 | 640 | 720 |
| calendarW | 333 | 417 | 500 | 583 | 667 | 750 |

### 5.3 常见分辨率 → 档位（为什么不能用"宽度"）

`PPI = hypot(W,H)/对角线`，`ideal = PPI/96`，吸附到 §5.1 阶梯：

| 分辨率 | 尺寸 | PPI | ideal | **应得档位** | displayctl 现宽度分档 | 差异 |
|--------|-----:|----:|------:|-------------:|----------------------:|------|
| 1920x1080 | 24" | 91.8 | 0.96 | **1.0** | 96 (1.0) | ✓ |
| 1920x1080 | 15.6" | 141.2 | 1.47 | **1.5** | 96 (1.0) | ✗ 差两档 |
| 2560x1440 | 27" | 108.8 | 1.13 | **1.25** | 144 (1.5) | ✗ |
| 2560x1440 | 24" | 122.4 | 1.27 | **1.25** | 144 (1.5) | ✗ |
| 3440x1440 | 34" | 109.7 | 1.14 | **1.25** | 192 (2.0) | ✗ 差三档 |
| 2560x1600 | 16" | 188.7 | 1.97 | **2.0**（pin 1.75） | 144 (1.5) | ✗ |
| 3840x2160 | 27" (619x348mm) | 157.6 | 1.64 | **1.75** | 192 (2.0) | ✗ |
| 3840x2160 | 32" | 137.7 | 1.43 | **1.5** | 192 (2.0) | ✗ |
| 3840x2160 | 24" | 183.6 | 1.91 | **2.0** | 192 (2.0) | ✓ |
| 3840x2160 | 55" (TV) | 80.1 | 0.83 | **1.0** | 192 (2.0) | ✗ 灾难 |

> 注意：4K 27" 常被写成 163 PPI（按对角 27" 算），但**本机实测 EDID 是 619x348 mm = 27.96"
> ⇒ 157.6 PPI**。PPI 必须用 `xrandr` 报的 `mm`，不能用标称尺寸。

结论：宽度分档在 10 个样本里错 7 个，最坏差三档。**必须用 PPI（`xrandr` 的 `mm`）而不是宽度**，
且 PPI 只用来选档，最终值仍吸附到 25% 阶梯（Qt 建议）。

### 5.4 各工具链拿到什么（D4 的具体形态）

| 消费者 | 拿到 | 形式 |
|--------|------|------|
| Xft/GTK/Qt 字体、i3 标题 | `Xft.dpi` | 已由 displayctl 写好，免费 |
| eww / i3 gaps / dunst / picom / wezterm / kvantum / lock | `px[k]` | apply 时烘焙进文件（这些程序不支持运行时变量） |
| GTK css / Kvantum 字号 | pt（不缩放） | 让 `Xft.dpi` 换算 |
| rofi | `/tmp/rofi-dpi.rasi` | hook 从同一 `px` 表渲染（保持唯一生产者） |
| thunar / bowel / bilibili / wechat2 | `scale.env` | `GDK_SCALE`, `GDK_DPI_SCALE` 等，**仅本进程** |
| dingtalk | `scale.env` + `--force-device-scale-factor` | 修掉"168 无分支"的 bug |
| Firefox | `layout.css.devPixelsPerPx`（wrapper 或 user.js） | 可选 |

> **为什么不 export `GDK_SCALE` 到会话**：GTK4 在 X11 没有 `GDK_DPI_SCALE`，全局设 2 会让 GTK4 文字
> = `Xft.dpi(1.75) × GDK_SCALE(2)` ≈ 3.5x。GTK3 可用 `GDK_DPI_SCALE=1/2` 抵消，GTK4 不行。
> 只有"自绘/固定 1px chrome"的个别应用才需要整数杠杆，所以只给它 wrapper。

### 5.5 多屏同一性（用户关心的核心问题）

**物理事实**：X11 只有 1 个 `Xft.dpi = D`。屏幕 i 的密度 `p_i`，则 UI 元素的**物理尺寸误差**
`e_i = D/p_i`（推导：宽 mm = S·(D/96)·25.4/p_i，理想 = S·25.4/96）。两块不同密度屏不可能同时为 0，
"误差"无法消除，只能选择**分布**。因为尺寸是乘性量，误差必须在对数/比值空间度量 ⇒
最小化 `Σ(ln D − ln p_i)²` 的唯一解是 **PPI 的几何平均**；最小化 `max|ln(D/p_i)|` 的解是**两端 PPI 的
几何平均**（两块屏时两者相同）。

本机实测两块屏：eDP-1 189.0 PPI、DP-1-1 157.6 PPI（比值 1.20）。在各候选策略下：

| 策略 | 原始值 | 吸附后 | Xft.dpi | 笔记本误差 | 外接误差 | max\|错\| |
|------|-------:|-------:|--------:|-----------:|---------:|--------:|
| **min(PPI)**（最疏的屏决定） | 1.6416 | 1.75 | 168 | −11.1% | +6.6% | **11.1%** |
| geomean | 1.7978 | 1.75 | 168 | −11.1% | +6.6% | **11.1%** |
| 算术平均 | 1.8053 | 1.75 | 168 | −11.1% | +6.6% | 11.1% |
| 面积加权 | 1.7498 | 1.75 | 168 | −11.1% | +6.6% | 11.1% |
| max(PPI) / 主屏 | 1.9690 | 2.00 | 192 | +1.6% | +21.8% | 21.8% |
| 本机现状（pin 168） | — | 1.75 | 168 | −11.1% | +6.6% | 11.1% |

**结论 1：在你这台机器上，所有"合理"策略（min / geomean / 加权）都吸附到 1.75 = 你现在的 168。**
也就是说"PPI 化"不会改变你今天的观感，只是让换屏时自动得到同样的结论。

**结论 2：跨 8 组组合做 minimax**（笔记本单屏 / 你的坞站 / +1080p24 / +1440p27 / +4K55"TV / 纯外接 /
双 1080p / 4K27+4K55）：

| 策略 | 最坏误差 | 平均误差 | 备注 |
|------|---------:|---------:|------|
| **min(PPI)** | **49.2%** | 24.7% | 严格 minimax 最优 |
| geomean | 49.8% | **24.0%** | 平均最优；两端屏时与 minimax-log 同解 |
| 面积加权 | 83.0% | 29.8% | 会为了大屏牺牲笔记本 |
| 算术平均 | 79.8% | 30.3% | |
| max / 主屏 / reference | 139.8% | 58.7% | **不可接受**：把笔记本电脑的密度强加给 55" 电视 |

49% 的下界是"笔记本 189 PPI + 55" 电视 80 PPI"这种 2.36 倍跨度本身的极限，阶梯救不了。

**结论 3：`max(PPI)`／主屏策略只有在"同时给低密度屏做 per-output 逻辑缩放"时才成立。** 业界证据一致：
Windows 的 "System (Enhanced)" 就是"按整数倍渲染再用 DWM 缩小"（官方文档承认"noticeable fuzziness"）；
macOS 的 "looks like" 模式同理（render 2×，downsample）；X11 上对应 `xrandr --scale`（本质是带双线性滤镜
的 `--transform`）。方向很关键：

- `--scale > 1`（如外接 4K 用 `1.199x1.199`）→ 逻辑分辨率 4606x2591，GPU **下采样**回 3840x2160：
  质量可接受（render high → downsample），代价是 +44% 像素填充。
- `--scale < 1`（如 4K 用 `0.5x0.5`）→ 逻辑 1920x1080 **上采样**：文字发虚。

对本机坞站：外接要匹配笔记本密度需 `--scale 1.199`，逻辑 4606x2591。**比值只有 1.20，不值得**——
现有 11% / 6.6% 的尺寸差异肉眼几乎不可辨，而 `--scale` 要付下采样模糊 + 填充率 + `--fb` 记账 +
`--auto` 会丢 scale（实测有报告）+ 截图/录屏坐标语义变化。**建议：比值 < 1.5 不启用。**

**结论 4：现状的 `dpi = 168` 不是"随便写死的"，它恰好等于**面积加权（165.6）与 geomean（172.6）之间、
以及 min/max 的中点；真正特殊的是**笔记本单屏时仍然 pin 168 而不是 192**——那是舒适度偏好
（把 UI 压到 −11%），必须继续用 `[dpi] value` 显式表达，不能交给 policy 推导。

#### 落地方案（displayctl 侧）

```toml
[dpi]
# policy = 多屏不同密度时如何合成唯一 Xft.dpi（缺省 min）
#   min     | 最疏的屏决定（minimax，推荐）
#   geomean | PPI 几何平均（平均误差最小）
#   max     | 最密的屏决定（只有配合 scale 才合理）
#   reference | 由 reference 指定的那一块屏决定（旧行为）
policy = "min"
# 显式覆盖永远最高优先（保留现状语义）
# value = 168
# 两端 PPI 比值超过该阈值时提示（或在启用 scale 时自动等化）；0 = 关闭
spread_limit = 1.5
# 尺度上界（clamp on the *scale* = dpi/96，不是 dpi 本身）：2.25 表示 DPI 不超过 216。
# 作用在吸附阶梯之前的原始 PPI 上，只会压低、不会抬高；显式 value 不受它约束。
max_scale = 2.25
```

决策顺序：`value` > `reference` 单屏取值 > `policy` 聚合 > `tiers`（无 mm 时的宽度兜底）> 0（不动）。

---

## 6. 迁移计划

每阶段独立可回滚、独立验收；P0 不改变任何输出。

### P0 — 冻结阶梯，建立单一求值点（无行为变化）
- 新增 `.chezmoitemplates/scale`（`px` 表 + 输入链 + `env` 字典）。
- 新增 `scripts/tests/render-scale-matrix.sh`：对 `{96,120,144,168,192,216}` 渲染 partial，输出 golden JSON。
- 断言：现值 168 渲染结果与旧 `eww-sizes` 逐字节相同。
- 改动：+2 文件，删 0。

### P1 — eww 改用 scale（唯一被 34 个文件消费的层）
- `.chezmoitemplates/eww-sizes` 改为 `includeTemplate "scale"` → 取 `.px`，或直接删除并把 34 个消费点
  改为 `includeTemplate "scale"`。
- 保留 96 手调表作为例外。
- 验收：`chezmoi apply` 后 `git diff` 对 34 个 eww 文件为空（168）。
- **风险**：`includeTemplate` 改名涉及 34 处机械改动 → 交给一个 subagent 独占这些文件。

### P2 — 其余静态 px 层接入（按风险从低到高）
1. `i3/config.tmpl`：`gaps`/`default_border`/`resize px` 改成 `round(base*scale)`；`font` 保持 pt。
2. `dunst/dunstrc.tmpl`：12 个常量接入。
3. `picom.conf`、`wezterm/appearance.lua`、`Kvantum/*.kvconfig.tmpl`。
4. `gtk-3.0/gtk.css.tmpl` 的登录界面块（仅 greeter 相关，可最后做，因为 greeter 没有 DPI 杠杆）。
5. `rofi/themes/launchpad.rasi.tmpl`：补 `@import "/tmp/rofi-dpi.rasi"`（今天是孤儿主题）。
- 验收：跨 6 档渲染，抽查上表数值。

### P3 — env 收敛（用户直接问的"SCALE 环境变量"）
- 新增 `dot_config/scale.env.tmpl` → `~/.config/scale.env`（0600，由 scale partial 生成）。
- `dot_xprofile` 只 `[ -f ~/.config/scale.env ] && . ~/.config/scale.env`，且文件内只放**惰性**变量。
- `executable_thunar` / `executable_remmina` / `executable_bowel` / `dingtalk` 改成：source env → 取
  `GDK_SCALE`，**删掉四处 `xrdb`+awk 重算**（thunar/remmina 的代码几乎一致，可共享一个
  `~/.local/lib/scale-gtk.sh` helper，或直接让 `scale.env` 提供 `GDK_SCALE`/`GDK_DPI_SCALE` 两个成品变量）。
- `dingtalk` 从 `~/.local/bin`（非受管）搬进 `dot_local/bin/executable_dingtalk` 受管。
- 新增 `dot_config/display/post-switch.d/executable_15-scale-env`：把 `DISPLAYCTL_DPI` 写成
  `~/.local/state/scale/runtime.env`，供 wrapper 优先读取（热插拔后新启动的应用拿到新值）。
- 验收：`grep -rn 'xrdb -query.*Xft.dpi' ' ~/.local/share/chezmoi` 只剩 `scale` partial 一处。

### P4 — 无杠杆应用 + displayctl 改成 PPI 驱动（已确认要动 Go 仓库）
- `bilibili`、`wechat2`、`wemeet`、`qqmusic` 的 wrapper/desktop override（`--force-device-scale-factor` 取自
  `scale.env`）。
- **displayctl 侧改动（按依赖顺序，每一项都有现有测试护着）**：
  1. `internal/dpi/dpi.go`：新增 `PPI(width, height, wmm, hmm) float64`、`SnapLadder(x) int`
     （`[96,120,144,168,192,216]`，clamp `[2.25]`、向下取整破平）、
     `CalculateFromOutputs(outs, policy) int`（`min`/`geomean`/`max`）；保留 `CalculateFromTiers` 作为
     **无 mm 兜底**（VM / RDP / Virtual-1 / 无 EDID）。
  2. `internal/layout/layout.go:102-109,142-171`：`resolveReference` 目前只回 `modeWidth`；改为让 profile
     输出的 `(mode, WidthMM, HeightMM)` 一起进入聚合。`xrandr.Output.WidthMM/HeightMM` 已经解析好，只是没人读。
  3. `cmd/daemon.go:127-182` `refreshDPI`/`effectiveDPI`：走同一个聚合函数（现在只看 primary 的 mode 宽度）。
  4. `cmd/apply.go:175-187`：删掉"按 framebuffer 宽度算档"的**第二条重复 policy**，统一调用 (1)。
  5. `internal/profile/profile.go:46-50`：`DPIConfig` 增加 `Policy string`、`SpreadLimit float64`、`MaxScale *int`；
     `summarize`（`profile.go:268`）输出要带上 policy，`displayctl list/current --json` 才能自解释。
  6. 任一输出 `mm == 0` → 整组退到 `tiers`（宽度），并在 `apply` 时 warn 一次（沿用现有 "warn-only" 风格）。
- **可选（本次不建议启用）**：`scale` per-output 逻辑缩放的完整化——现状 `OutputConfig.Scale` 只生成
  `--scale sxs`，但 `Capture`/`save` 不持久化、`AutoArrange` 的 `pos` 累加不除 scale（会重叠）、
  `daemon` resize 不重发 `--scale`、`plan.DPI` 仍用 mode 宽度。只有 `spread_limit` 被触发时才需要做这 7 处。
- （远期）greeter：lightdm-gtk-greeter 需要独立的 Xresources 注入，属飞地。

---

## 7. 验证方案

### 7.1 静态门（CI 可跑，不需要 X）
| # | 检查 | 通过标准 |
|---|------|----------|
| V1 | `render-scale-matrix.sh` | 6 档 golden JSON 全等；`dpi` 单调 → `px` 单调；`px ≤ 上限`（如 barHeight ≤ 80） |
| V2 | 幂等 | `chezmoi apply` 后 `chezmoi diff` 为空；连跑两次第二次无 `run_` 触发 |
| V3 | 无头降级 | `env -u DISPLAY chezmoi execute-template …` 取 `config.toml` 的 168 而非 96 |
| V4 | 越界 | `CHEZMOI_SCALE=300` clamp 到 2.25；`CHEZMOI_SCALE=abc` 回落 96 |
| V5 | 硬编码闸门 | `grep -rnE '(^|[^a-z])Xft\.dpi' dot_config dot_local .chezmoitemplates` 只命中 `scale` partial |
| V6 | 无重复档位表 | `grep -rnE '≥?\s*(144|168|192)' dot_config --include='*.sh*'` 为空（`screenrecord` 的 `dpi_font_size` 必须消失） |
| V7 | 全树 x-DPI diff | `chezmoi --destination /tmp/d96 apply` vs `… /tmp/d192 apply`，diff 必须是"单调且只差 scale 相关行" |
| V13 | **PPI 策略单元测试**（Go） | 8 组组合 × 3 策略的 golden 表（§5.5）；必须含"你的坞站 189+157.6 → 168"、"1080p24+笔记本 → min=96 / geomean=120"、"4K27+4K55TV → 96" |
| V14 | mm 缺失兜底 | 任一输出 `mm=0`（Virtual-1/RDP）时不 panic、退回宽度分档、只 warn 一次 |

### 7.2 运行时门（需要 X，人工 + 脚本）
| # | 检查 | 通过标准 |
|---|------|----------|
| V8 | 当前会话回归 | 168 下 eww/i3/dunst/rofi 与改造前截图逐像素对比（`compare -metric AE`） |
| V9 | 嵌套 X 矩阵 | `Xephyr :1 -screen 1920x1080` / `2560x1440` / `3840x2160`，分别在每个 :N 里 `xrandr --dpi` + 启动 eww/i3，确认 `xdpyinfo` 与 `xrdb` 一致、eww bar 高度符合上表 |
| V10 | wrapper 正确性 | 每个受管 wrapper 在 168 下 `env GDK_SCALE` 与手算一致；`dingtalk` 当前必须拿到 1.75 而非 1.0 |
| V11 | 热插拔 | 拔/插坞站：`runtime.env` 与 `/tmp/rofi-dpi.rasi` 在 300ms debounce 内更新；`chezmoi` 未被调用（`strace -f -e trace=execve` 或 `ps` 断言） |
| V12 | 无 X 启动 | tty 里 `chezmoi apply` 不报错、不生成本机 96 档文件 |

### 7.3 验收标准（Definition of Done）
1. 上表 10 个常见分辨率中，**9/10 得到 §5.3 的"应得档位"**（2560x1600@16" 由 pin 1.75 解释，属预期）。
2. `xrdb` 重算点从 **7 处**（`eww-sizes`、`screenrecord.sh`、`lock.sh.tmpl`、`bowel`、`thunar`、`remmina`、
   非受管 `dingtalk`）降到 1 处；档位表从 4 套降到 1 套（displayctl 宽度分档在 P4 前仍存在但不再被本机使用）。
3. 1.25x 屏（如外接 1440p）不再渲染 1x eww。
4. `~/.local/bin` 里没有非受管的 scale 逻辑。
5. 168 会话视觉零回归（V8）。

---

## 8. 风险与明确不做的事

| 风险 | 缓解 |
|------|------|
| partial 每次 render 都 fork shell（34×） | 每 partial 只 1 次 `output`；结果一次性 `fromJson` 复用；不新增第二次 |
| 34 处 `includeTemplate "eww-sizes"` 改动面大 | P1 整体交给单 subagent 独占；改完立即 V1+V2 |
| 1.25 档首次出现，视觉未调 | 直接沿用 `base144 × 0.833` 数学值，先在 Xephyr 里截图审阅再合并 |
| displayctl 与 chezmoi 对"该用哪档"判断不一致 | P0–P3 不让 chezmoi 做 policy，只消费 `Xft.dpi`；P4 才统一到 PPI |
| 无 DISPLAY 时烘焙 96 | 输入链第 3 级读 `config.toml [defaults] dpi`（V3 把关） |

**明确不做**：

- 不把 DPI 放进 `.chezmoi.yaml.tmpl` 的 `data:`（init 烘焙，实测会陈旧）。
- 不在 `post-switch.d` 里跑 `chezmoi`（实测 deadlock + 已启动进程不reload）。
- 不恢复 `40-eww-dpi` 那种"每次插拔重新 apply"的钩子。
- 不用 `GDK_SCALE` 的分数值（`atol()` 会吞成整数）。
- 不用 `Xft.dpi` 的精确物理值（188.7 → 1.97），一律吸附 25%。
- 不用"分辨率宽度"推断档位（§5.3 反例）。
- 不给会话全局 `GDK_SCALE`（GTK4 双缩放）。
- 不追 greeter 的 DPI（它有自己的 X server，无杠杆；登记为飞地）。

---

## 9. 已定项与剩余问题

**已定（本轮）**：

- **D1 ✓** displayctl 继续作为 DPI 的唯一所有者；chezmoi 只消费 `Xft.dpi`。
- **D3 ✓** 96 档保留手调表，其余档 `round(base144 × s/1.5)`。
- **P2 ✓** i3 / dunst / picom / wezterm / kvantum 与 P1 一起做。
- **D4 ✓（调研结论支持）** 数值型 scale env 只在 per-app wrapper；会话只放惰性变量。
- **P4 ✓** 可以改 Go 仓库 → 按 §6 P4 的 6 步做 PPI 策略。

**剩余需要你定的**：

1. **多屏默认策略**：`min(PPI)`（严格 minimax 49.2%，推荐）还是 `geomean`（平均误差 24.0% 最优）？
   在你的坞站上两者都是 168，只在"笔记本 + 无 mm 的老屏"之类的极端组合上有差别。
2. **笔记本单屏**：继续 pin `168`（现状 −11% 舒适值），还是让 policy 推出 `192`（物理正确）？
   我倾向继续 pin `168`，因为这是你 7 月定的观感，不该被策略悄悄改掉。
3. **`spread_limit` 阈值**：定 1.5 吗？超过时只 warn，还是要真的启用 per-output `--scale`（含 7 处补齐）？
4. **P1/P2 的执行顺序**：eww（34 文件，纯模板）先落还是 i3/dunst 先落？（我建议 eww 先，因为它有 V1+V8
   两道回归门，能先把 scale partial 的接口冻住。）

---

## 6. 应用缩放矩阵（Phase 5 登记簿）

探针：`scripts/tests/probe-app-scale.sh`。判定三类：`FOLLOWS`（已跟 `Xft.dpi`，**禁止**加杠杆，加了就是双缩放）/
`IGNORES`（1 CSS px = 1 device px，需要杠杆）/ `PARTIAL`（只缩了一部分）。

| 应用 | 工具链 | 探针结论 | 杠杆 | 数值来源 | 日期 |
|------|--------|----------|------|----------|------|
| eww / i3 / dunst / picom / Kvantum / rofi | 自绘 / pt | 已在 apply 时烘焙 | `base × rel` | `.chezmoitemplates/scale` | 2026-12-08 |
| thunar / remmina / bowel | GTK3 | 已验证（stub 实测 `2 / 0.5000`） | wrapper `GDK_SCALE` + `GDK_DPI_SCALE` | `scale.env` → `scale-gtk.sh` | 2026-12-08 |
| dingtalk | Chromium 壳 | IGNORES（旧 wrapper 无 168 分支 → 1.0） | wrapper `--force-device-scale-factor` | `ELECTRON_DSF`（168→1.75） | 2026-12-08 |
| **bilibili** | Electron 45 | **IGNORES**：96/192 下窗口均 1180x730；原 `~/.config/bilibili-flags.conf` 未被任何代码读取（启动器日志 `flagPath: ~/.config/bilibili/bilibili-flags.conf`） | flags 文件 `--force-device-scale-factor`（启动器会打印 `append flag:`） | `ELECTRON_DSF`（168→1.75，192→2.00） | 2026-12-08 |
| **wemeet** | Qt5（205 个 Qt 库）+ 自带 CEF；bwrap 沙箱 | **headless 不可观测**（bwrap `--tmpfs ~/.config`，且需登录态）；机制判 **FOLLOWS**：启动器已 `export QT_AUTO_SCREEN_SCALE_FACTOR=1`，Qt5 的 DPI 优先级含 `Xft.dpi` | **无**（加 `QT_SCALE_FACTOR` 会双缩放；放 `~/.config` 的 flags 进不去沙箱） | — | 2026-12-08 |
| wechat | Qt5 私有运行时（`libmm*`/`libowl`） | 未测 | 待定 | | |
| qqmusic | Electron（`/opt/qqmusic`） | 未测 | 待定（预计 wrapper） | | |
| code / clash-verge / responsively | Electron / Tauri(WebKitGTK) | 未测 | 倾向不加 | | |

**探针自身已知限制**（防止后人被误导）：
- Xvfb 没有 XSETTINGS 管理器，且 `xrdb -merge` 在该 Xvfb 上没能落地（`xrdb -query` 为空）⇒ "跟随模式"在嵌套
  X 里对 GTK/Chromium 不可靠，只能当"几何是否随 DPI 变"的粗筛。
- 真正有判别力的是**机制/杠杆响应**：bilibili 看启动器自己的 `flagPath` / `append flag:` 日志；wemeet 用
  `QT_AUTO_SCREEN_SCALE_FACTOR=0` 做对照。
- bwrap 类应用（wemeet）在 `~/.config` 放任何 flags 都无效（被挂成空 tmpfs），只能靠环境变量或它的
  `~/.local/share/<app>` 状态目录。
