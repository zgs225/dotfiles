# 主题系统 · 一套令牌，多套皮

> ⚠️ 2026-12-17：令牌已升级为 16 个 Song Modern token（含 `ink_strong` / `fg_muted` / `accent_bright` / `success` / `ochre`），见 [`song-modern.md`](song-modern.md) §2。
>
> ✅ 2026-12-31：主题系统 batch 1 已实施并在 eos-vm 验证：色板库 `.chezmoidata/palettes.yaml`
> （`song/dark` + `song/light`「晨光」，每变体 18 token）、解析器
> `.chezmoitemplates/palette`、`theme` CLI（`dot_local/bin/executable_theme`）、
> rofi 主题 picker（`$mod+Shift+t`）。**核心桌面消费者已全部改走解析器**：eww / i3 /
> rofi / dunst / GTK3 / GTK4 / Kvantum / fcitx5 / 锁屏 / rofi clipboard。
> 仅终端栈（wezterm / tmux / nvim / pi）仍读 legacy `data.colors`，留待 batch 2。
>
> 上游：`song-modern.md`（当前权威）、`song-liquid-glass.md`（历史版本），
> `terminal-unification.md`（终端域目标态，部分实施）。
> 本文件回答三件事：**现在怎么管**、**能不能抽象成多套主题**、**怎么改**。
> 状态：核心桌面（batch 1）已实施并在 eos-vm 验证（见 §7）；终端栈 batch 2 待做。

---

## 0. 一句话

颜色已经收归一源（`.chezmoi.yaml.tmpl` 的 11 个 token），但**「源」只是一张平铺的深色色卡**：
没有明暗轴、没有第二套主题的插槽、造型常量与色值混居、色彩飞地仍在，切换主题没有一个口头。

---

## 1. 现状：颜色是怎么走到屏幕上的

### 1.1 唯一的源

`.chezmoi.yaml.tmpl` → `data.colors`（11 个语义 token）→ `chezmoi init` 渲染成
`~/.config/chezmoi/chezmoi.yaml` → `chezmoi apply` 时注入所有 `.tmpl`。

```
.chezmoi.yaml.tmpl (data.colors, 11 tokens)
      │  chezmoi init / apply --init  ──► ~/.config/chezmoi/chezmoi.yaml
      ▼  chezmoi apply (text/template + sprig)
┌──────────────┬──────────────┬───────────────┬──────────────────┐
│ i3 config    │ eww colors   │ dunst         │ rofi palette      │
│ GTK3 theme   │ GTK4 css     │ Kvantum kvcfg │ fcitx5? ✗         │
│ lock-render  │ lock.sh      │ pi theme      │ wezterm? ✗ tmux? ✗ │
└──────────────┴──────────────┴───────────────┴──────────────────┘
```

### 1.2 已入册（真读 token）的 11 个消费者

| 消费者 | 文件 | token 引用数 |
|---|---|---|
| i3 边框/标题 | `dot_config/i3/config.tmpl` | 6 |
| eww 令牌 | `dot_config/eww/styles/colors.scss.tmpl` | 9 |
| dunst | `dot_config/dunst/dunstrc.tmpl` | 10 |
| rofi 调色板 | `dot_config/rofi/themes/palette.rasi.tmpl` | 6 |
| GTK3 主题 | `dot_themes/catppuccin-glass/gtk-3.0/gtk.css.tmpl` | 9 |
| GTK4 覆写 | `dot_config/gtk-4.0/gtk.css.tmpl` | 9 |
| Kvantum | `dot_config/Kvantum/catppuccin-glass/catppuccin-glass.kvconfig.tmpl` | 34 |
| 锁屏渲染 | `dot_config/i3/scripts/lock-render.py.tmpl` | 5 |
| 锁屏入口 | `dot_config/i3/scripts/executable_lock.sh.tmpl` | 5 |
| pi TUI | `dot_pi/agent/themes/song-liquid-glass.json.tmpl` | 8 |

### 1.3 在册飞地（**不读 token，自带另一面旗**）

| 面 | 现状色 | 证据 |
|---|---|---|
| wezterm ANSI + chrome 兜底 | Tokyo Night 18 色 | `dot_config/wezterm/colors/palette.lua` |
| tmux 17 槽 | Tokyo Night（由 Lua 生成） | `dot_tmux.conf.local.tmpl:88-104`，`scripts/sync-tmux-colors.lua` |
| eww 旧 Catppuccin 别名 | 13 个硬编码 hex | `dot_config/eww/styles/colors.scss.tmpl:17-34` |
| rofi `glass-*` | 14 个手维护 `rgba()` | `dot_config/rofi/themes/palette.rasi.tmpl`（§8.4 妥协） |
| rofi `drun-grid` | **整套 Catppuccin Mocha** | `dot_config/rofi/themes/drun-grid.rasi.tmpl` — *死文件，无引用* |
| rofi `launchpad` | macOS 灰蓝 | `dot_config/rofi/themes/launchpad.rasi.tmpl` — *死文件，无引用* |
| Kvantum SVG | 106 处 hex | `dot_config/Kvantum/catppuccin-glass/catppuccin-glass.svg` |
| fcitx5 候选窗 | 6 个 Song hex 手抄 | `dot_local/share/private_fcitx5/themes/song-liuli/*.svg` |
| nvim | NvChad `tokyonight` | `dot_config/nvim/lua/chadrc.lua:58` |
| pgcli | Solarized（44 hex） | `dot_config/pgcli/config` |
| opencode TUI | `tokyonight` | `dot_config/opencode/tui.json:3` |
| bat | `OneHalfDark` | `dot_zsh/configs/85-bat.zsh:1` |
| p10k | rainbow（216 色终端槽） | `dot_zsh/configs/90-p10k.zsh` |

### 1.4 结构诊断（6 条）

1. **没有明暗轴**。`colors` 是单张深色色卡。画家已经撞上这个问题并打了补丁：`ink_text` /
   `ink_text_dim` 是「浅底上的暗字」，本质是**把亮色主题的两个 token 塞进了深色主题**
   （`lock-render.py` 用它们在浅壁纸上写字）。这不是 token，是缺轴的创可贴。
2. **没有主题插槽**。主题身份泄漏成 4 个名字：数据层叫 `colors`，视觉层叫「绢纱琉璃」，
   GTK/Kvantum 叫 `catppuccin-glass`，fcitx 叫 `song-liuli`，pi 叫 `song-liquid-glass`。
   想加第二套，无处可插。
3. **造型与颜色混居**。圆角 3/4/5、玻璃 alpha 阶梯 0.30/0.55/0.60/0.65/0.90、字体栈、
   发丝线 alpha — 这些是**配方**，却散落在 eww SCSS、GTK CSS、rasi、kvconfig 里，跟着色值一起硬编码。
4. **alpha 靠手抄**。rasi 不能从 hex 生成 alpha（§8.4），于是 `palette.rasi.tmpl` 里 14 个
   `rgba()` 字面量必须人工与令牌同步——这是全仓库最容易腐烂的一处，**且已经证明可以消灭**（见 §3.4）。
5. **切换无口头**。改主题 = 改 `chezmoi.yaml.tmpl` → `chezmoi init` → `chezmoi apply` →
   再手工 `i3-msg reload`、`eww reload`、重启 dunst、重启 picom、重启 fcitx5、重启终端……
   漏一步就是「半套主题」。
6. **纪律无门禁**。「禁止硬编码色值」写在 §2.1，但没有任何检查；动脉里跑着 106+44+18 个野色。

---

## 2. 主流方案调研：Arch 生态里，别人怎么统一

按「抽象层级」分四族，不是四个软件。

### 族 1 — 换皮包（per-app port）：**Catppuccin / Nord / Everforest**

做法：每个应用一份手写配色文件，主题方维护 N 个仓库（Catppuccin 有 200+ port）。
统一靠**人肉**。优点：每处都是原生格式、最好看。缺点：跨应用同步靠自觉，加主题 = 加一整套文件。
**本仓库现状属于这一族**（只不过把色值换成了 chezmoi 模板变量）。

### 族 2 — 生成器（generator）：**pywal → wallust → matugen**

做法：从壁纸（或单色）提取色板 → 按模板渲染进各应用配置 → 发信号让应用重载。
- `pywal`（Python，2021 后基本停更）：16 色 + 内置 100+ 模板，事实标准。
- `wallust`（Rust，pywal 的逻辑续作）：更快，支持 pywal/colorz/kmeans 后端。
- `matugen`（Rust，Arch 官方源 `extra/matugen`）：Material You + base16 双模，
  自带**真正的模板语言**（`{{colors.primary.default.hex}}`、`| set_lightness`、条件/循环/filter），
  是当前 Wayland rice 圈的事实默认（Hyprland/Quickshell 生态大量模板）。

缺点（对本仓库是硬伤）：**命令式**。色板由「当前壁纸」这个运行时状态决定，
与「git = 真相、`chezmoi apply` 幂等」正面冲突；且配色会随壁纸乱跳，破坏
`song-liquid-glass.md` 里「朱砂唯一化」这类**语义纪律**（生成器不懂朱砂只许出现一次）。

### 族 3 — 框架（framework）：**Stylix（Nix）/ KDE Global Themes**

- **Stylix**：目前工程上最完整的一种抽象。模型极简：
  `色板（base16 scheme YAML） × polarity(light/dark) × 每个应用一个 mustache 模板`。
  90+ 个 `modules/<app>/`，每个模块声明「我用哪些色槽」，由 `mkTarget` 统一接线；
  另有 `styling.md`（语义映射规范：背景用 base00、次要背景 base01、error 用 base08 …）。
  **这是本仓库应当抄袭的骨架**（分层、契约、逐应用渲染器），只是宿主换成 chezmoi 而非 Nix。
- **KDE Plasma Global Theme**：唯一**桌面级**整合的成品——一套「全局主题」同时下发
  Plasma 样式、颜色方案、图标、光标、字体、窗口装饰，GTK 应用经 `kde-gtk-config` 桥接。
  代价是绑死 Plasma；i3 用户拿不到。

### 族 4 — 开关（toggle）：**darkman / lswt / GNOME color-scheme / KDE 明暗**

只解决「明/暗」这一根轴，不管配色：`darkman`（按时间/位置自动切）、`lswt`、
`gsettings set org.gnome.desktop.interface color-scheme prefer-dark`、
portal 的 `org.freedesktop.appearance color-scheme`（Electron/Flatpak 读这个）。

### 横向对比

| 方案 | 抽象对象 | 多主题 | 明暗 | 与 chezmoi/git 兼容 | 学习成本 |
|---|---|---|---|---|---|
| Catppuccin ports | 应用 | ✓（换仓库） | ✓ | ✓ | 低 |
| pywal/wallust | 壁纸 | 无限 | 弱 | ✗ 命令式 | 低 |
| matugen | 壁纸/单色 | 无限 | ✓ | ✗ 命令式 | 中 |
| Stylix | 色板 × 应用 | ✓ | ✓ 一等公民 | ✗ Nix | 高 |
| KDE Global Theme | 桌面 | ✓ | ✓ | 部分 | 中 |
| **本仓库现状** | 平铺色卡 | ✗ | ✗ | ✓ | — |

**结论：没有现成工具能直接落地本仓库**（chezmoi 不是 Nix，i3 不是 Plasma，且设计纪律拒绝壁纸派生色），
但 Stylix 的分层 + 语义映射规范 + 「每应用一个渲染器」可以直接搬。

---

## 3. 目标架构：四层，一命令

```
L0 色板数据      .chezmoidata/palettes.yaml        主题 × 明暗 → 完整令牌集（纯数据，进 git）
L1 解析器        .chezmoitemplates/palette         选主题、选变体、派生 ANSI/alpha，输出 JSON
L2 渲染器        <每应用一个 .tmpl>                 消费 L1，输出该应用的原生格式
L3 应用器        dot_local/bin/executable_theme     apply + 重载矩阵 + 明暗切换 + 校验
```

### 3.1 L0：色板与选择

```
.chezmoidata/
  palettes.yaml     # 色板库（多套主题 × 明暗变体）
  appearance.yaml   # 唯一可变状态：activeTheme / activeVariant（进 git，PR 可评审）
```

命名：`<palette>/<variant>`，例如 `song/dark`、`song/light`、`gruvbox/dark`。
`<palette>` 同时用作 GTK 主题目录名、Kvantum 主题名、fcitx5 主题名、pi 主题名 —
**一个字符串贯穿全系统**，消灭 §1.4 的四个名字。

### 3.2 令牌契约（配方的上半部分）

每套色板**必须**提供下列 token（缺一即 `theme lint` 报错）。这是 Stylix `styling.md` 的等价物，
但保持宋式语义而非 base16：

| 组 | token | 语义 |
|---|---|---|
| 地 | `bg_base` `bg_elevated` `ink` `ink_lit` `shadow` | 窗口底 / 浮层底 / 次要面 / 亮阶面 / 阴影（原 `#15151a`） |
| 字 | `fg_primary` `fg_secondary` `fg_dim` | 月白三档（`fg_dim` 原 `#85857d`） |
| 反字 | `ink_text` `ink_text_dim` | 浅底上的暗字（锁屏题跋、浅色变体的正文字） |
| 义 | `accent` `seal` `warn` `error` `success` `info` | 天青 / 朱砂 / 藤黄 / 赭石 / 苔绿 / 深天青 |
| 衬 | `on_accent` | 实底天青上的字色（现为 `bg_base`，浅色主题下不能沿用） |
| 端 | `ansi.black…ansi.bright_white`（16） | 缺省由义组派生，可整套覆盖 |

派生规则写进 L1（不是写进每套色板）：
`border = accent@0.35`、`hairline = accent@0.15`、`diagonal = fg_secondary@0.40` …… alpha 由消费者格式化。

### 3.3 L1：解析器（chezmoi 原生，无需新语言）

`chezmoitemplates` 里的模板可以被 `includeTemplate` 取用并 `fromYaml/fromJson` 解析 ——
**本仓库已经在用这个机制**（`.chezmoitemplates/eww-sizes` → `includeTemplate "eww-sizes" . | fromJson`）。
主题解析器是同一模式：

```gotemplate
{{- /* .chezmoitemplates/palette → YAML */ -}}
{{- $p := get .palettes .activeTheme -}}
{{- $v := get $p.variants .activeVariant -}}
{{- $c := merge (dict "radius" "5px") $v -}}
```

每个消费者开头一行：

```gotemplate
{{- $c := includeTemplate "palette" . | fromYaml -}}
$accent: {{ $c.accent }};
```

`chezmoi` 每次 apply 都重读 `.chezmoidata/`，**改 `appearance.yaml` 后直接 `chezmoi apply` 即可**，
不需要 `chezmoi init`，也不需要 `--override-data`。试色另有快路（§3.6）。

### 3.4 L2：渲染器与「alpha 不必手抄」

已实测（2026-11-25，rofi 2.1.1）：**rasi 支持 8 位 hex `#RRGGBBAA`**：

```
$ printf '* { bg: #1a1a1ecc; }\n' > /tmp/t.rasi && rofi -dump-theme -theme /tmp/t.rasi
    bg: rgba ( 26, 26, 30, 80 % );
```

因此 `palette.rasi.tmpl` 的 14 个手维护 `rgba()` 全部可改为 `{{ $c.bg_base }}cc`，
**§8.4 妥协点作废**。同理：
- dunst 已用 `"{{ .colors.accent }}59"`（hex+alpha），保持；
- GTK3/4 CSS 用 `alpha(@token, .65)`，保持；
- Kvantum 用 `#AARRGGBB`（Qt 侧），由模板拼；
- eww SCSS 用 `rgba($token, .65)`，保持；
- wezterm Lua 用 `wezterm.color.parse(...):with_alpha()`，运行时可算。

渲染器清单（新增/改造），**每个应用一个模板、一个 `includeTemplate "palette"`**：

| 域 | 目标文件 | 现状 |
|---|---|---|
| 桌面壳 | i3 / eww / dunst / picom(阴影) | 已入册，改取 L1 |
| 菜单 | rofi（palette + 删 2 个死主题） | 改取 L1，杀飞地 |
| 原生 UI | GTK3 主题（`~/.themes/<palette>-<variant>/`）、GTK4 css、Kvantum kvconfig+SVG | 拆成「SVG 模板 × 色板」 |
| 输入法 | fcitx5 `song-liuli` → `<palette>` 四件 SVG | 6 处手抄改模板 |
| 终端 | wezterm（ANSI+chrome）、tmux、nvim（自建 colorscheme）、bat(tmTheme) | `terminal-unification.md` 的落地形态 |
| CLI | pgcli、mycli、fzf、btop、yazi、lazygit | 按需 |
| TUI | opencode、pi | 一份 JSON 模板 |
| 锁屏/登录 | lock-render、lightdm greeter（`/usr/share/themes` 安装） | 已入册 |
| 造型 | 圆角/alpha/字体/字号阶梯 → `.chezmoidata/style.yaml` | 新拆分 |

### 3.5 L3：一个命令

```
theme list                     # 列出可用色板 × 变体
theme switch gruvbox dark      # 写 appearance.yaml → chezmoi apply → 重载矩阵
theme toggle                   # dark ⇄ light（同色板）
theme preview nord light       # --override-data-file，不落盘
theme lint                     # 契约/野色/对比度/死文件
theme import-base16 <yaml>     # 把 base16 色板映射进契约（吃 Gruvbox/Nord/Catppuccin）
```

重载矩阵（实测过的机制，不是猜的）：

| 目标 | 命令 | 备注 |
|---|---|---|
| i3 | `i3-msg reload` | |
| eww | `eww reload` | 重编译 SCSS |
| dunst | `pkill dunst && dunst &` | 1.13.2 **没有** `dunstctl reload` |
| picom | `pkill -USR1 picom` | picom 收 SIGUSR1 重初始化（man 已确认） |
| rofi | 无需 | 每次启动读 rasi |
| GTK3/4 | `gsettings set … gtk-theme/color-scheme/accent-color` | 运行中的应用即时跟随 |
| Qt/Kvantum | 应用重启 | `kvantum.kvconfig` 冷读 |
| fcitx5 | `fcitx5 -r -d` | |
| wezterm | 自动 | 配置变更自动重载 |
| tmux | `tmux source-file ~/.tmux.conf` | |
| nvim/opencode/pi | 重启 | |
| 锁屏 | `systemctl --user restart lockscreen-render.service` 后 `systemctl --user start lockscreen-refresh.service` | 先重启守护进程重读已渲染的 `lock-render.py` 常量/底图，再刷新立轴图缓存（仅 refresh 会沿用旧常量） |

### 3.6 明暗轴的平台事实（决定了能切到什么程度）

- **GTK4 / libadwaita（1.10 已装）**：只能通过
  `org.gnome.desktop.interface color-scheme`（`default|prefer-dark|prefer-light`）与
  **`accent-color`**（`blue|teal|green|yellow|orange|red|pink|purple|slate`，当前 = `blue`）
  干预。把 `accent-color` 设成 `teal` 就能让 GTK4 应用的天青与令牌对齐 ——
  这是 §9.1「GTK4 accent 是 Adwaita 蓝」这条妥协**现在可以收窄**的部分（全量换色仍需自制主题）。
- **GTK3**：`~/.themes` 里生成两套目录（`<palette>` 与 `<palette>-dark`）最稳；
  `prefer-dark` 只对支持 variant 的主题有效。
- **Electron/Chromium**：只认 portal 的 `color-scheme`（已装 `xdg-desktop-portal-gtk`），
  `ELECTRON_OZONE_PLATFORM_HINT=auto` 已在 `dot_xprofile`；应用内部色（侧栏、代码块）
  不受控，属登记飞地。
- **Qt**：`QT_QPA_PLATFORMTHEME=gtk3` 提供字体/对话框，`QT_STYLE_OVERRIDE=kvantum` 提供绘制 ——
  明暗切换 = 换 Kvantum 主题名（`<palette>` / `<palette>-light`）。
- **时间自动切换**：可用 user timer 调 `theme toggle`（对应 darkman 的位置），但**默认不启用**。

### 3.7 门禁（`theme lint`，接进 CI/pre-commit）

1. **契约**：每套色板的每个变体，§3.2 token 一个不少、均为合法 hex。
2. **野色**：`dot_config/**`、`dot_themes/**`、`.chezmoidata/**` 里除色板数据外不得出现
   `#rrggbb` 字面量（等价于 §8.1 的 ASCII 门禁，扩一条）。
3. **对比度**：`fg_primary/bg_base` ≥ 7:1，`fg_secondary/bg_base` ≥ 4.5:1，
   `on_accent/accent` ≥ 4.5:1 —— 浅色变体最容易翻车，必须机器判。
4. **朱砂纪律**：`seal` 只能出现在 `bar.scss`（workspace 印章）与 tmux 当前窗口名两个模板里。
5. **死文件**：未被任何模板/脚本引用的主题文件（如 `drun-grid.rasi`）报错。

---

## 4. 迁移路径（每步可独立回滚）

| 阶段 | 内容 | 验收 |
|---|---|---|
| P0 | 本文件 + §1 清单冻结 | 清单与 `git grep` 一致 |
| P1 | 抽出 `.chezmoidata/palettes.yaml`（仅 `song/dark`）+ `.chezmoitemplates/palette` | `chezmoi cat` 全部产物与 HEAD **逐字节相同** |
| P2 | 三个试点消费者改走 L1：eww / i3 / rofi（顺手用 8 位 hex 灭 §8.4） | 同上 + 截图采样 |
| P3 | dunst / GTK4 / Kvantum / fcitx5 / pi / lock 改走 L1；Kvantum SVG 模板化 | 同上 |
| P4 | 删死飞地（`drun-grid`/`launchpad`/`launchpad` 引用、eww Catppuccin 别名）；`theme lint` 上线 | lint 全绿 |
| P5 | 加 `song/light` 变体 + `theme switch/toggle` + 重载矩阵 | 一次命令完成明暗往返，无残留 |
| P6 | 终端域收编（`terminal-unification.md` 的 G1–G6）落到同一 L1 | 该文件的 §7 判据 |
| P7 | 第二套色板（如 `gruvbox` 或 base16 导入）证明扩展性 | 新增主题 ≤ 1 个 YAML 文件 + 0 行代码 |

**关键约定**：P1–P4 每一步都要求「渲染结果与改前逐字节相同」。抽象不应该顺手改色 ——
这样任何视觉回归都能立刻归因。

---

## 5. 非目标与已知边界

1. **不从壁纸派生**：拒绝 pywal/matugen 的运行时色板，色板是人工审定的静态数据。
   需要「从壁纸取色」时，走 `theme import-base16`（离线生成一份 YAML 再人工裁剪）。
2. **不给 GTK4 自制主题**：libadwaita 应用的控件色只跟 `color-scheme` + `accent-color`，
   全量换色成本远超收益（沿用 §9.1，收窄而非推翻）。
3. **Electron/Chromium 内部色**是登记飞地（§9.7），只能控制 chrome 与菜单。
4. **不动手感**：明暗切换不改变布局、间距、动效、键位。
5. **不引入新运行时依赖**：全部靠 chezmoi 模板 + POSIX shell；`theme lint` 用 shell/python 现成栈。
6. **`catppuccin-glass` 这批历史名字会消失**：`<palette>` 成为唯一身份；`/usr/share/themes`
   的安装脚本需同步改名（`lightdm.yml` + `.chezmoiscripts/linux/run_after_install-gtk-theme.sh`）。

---

## 7. 实现状态（batch 1：共享核心 + 核心桌面消费者）

已落地（本批次，不含 batch 2 的终端栈）：

| 层 | 文件 | 契约 |
|---|---|---|
| L0 色板库 | `.chezmoidata/palettes.yaml` | `palettes.<name>.variants.<variant>.tokens`，每变体 18 个 `#RRGGBB` token：原 16 个 Song token + `on_accent`、`fg_inverse` |
| L1 解析器 | `.chezmoitemplates/palette` | 读运行时状态（见下），校验后输出该变体的 18-token map 加 `_palette`/`_variant` 元数据（JSON）。消费者：`{{- $c := includeTemplate "palette" . \| fromJson -}}`，再用 `$c.bg_base` 等；明暗分支用 `$c._variant == "light"`（如 GTK `prefer-dark`、浅色玻璃 alpha） |
| L3 应用器 | `dot_local/bin/executable_theme` | `list` / `current` / `switch <pal> <var>`（或 `<pal>/<var>`）/ `toggle` / `lint`；`switch` 原子写状态 → `chezmoi apply --force --no-tty --exclude scripts` → 重载矩阵（i3/eww/dunst/picom/fcitx5/GTK color-scheme/锁屏（重启 `lockscreen-render` 守护进程重读常量 + `lockscreen-refresh` 重渲染图片缓存），best-effort，失败不回滚状态） |
| rofi picker | `dot_config/rofi/scripts/executable_theme-picker.sh` + `theme-picker.rasi.tmpl` | script modi；热键 `$mod+Shift+t`（`dot_config/i3/config.tmpl`；原回收站移至 `$mod+t`）。行格式 `text\0info\x1f<palette>/<variant>`，当前行带 `✓` |
| rofi 调色板 | `dot_config/rofi/themes/palette.rasi.tmpl` | 已改走解析器；16+2 token 全部来自 `$c`；手维护 `rgba()` 改为 8 位 hex 派生，浅色变体经 `$c._variant` 抬高玻璃 alpha（bg 0.92 / card 0.72 / hover 0.85；深色仍 0.88 / 0.55 / 0.72），无野色 hex |
| 门禁 | `scripts/tests/verify-theme.sh` | token 完整性/hex 格式、对比度阈值、legacy `.colors` 漂移守护、解析器 dark/light/坏状态回退、核心桌面目录零 `.colors.` 残留（仅报告终端栈 batch 2） |
| 消费者 | eww / i3 / rofi（palette + clipboard 预览 + theme picker）/ dunst / GTK3 / GTK4 / Kvantum（kvconfig + SVG 模板化）/ fcitx5（4 SVG + theme.conf 模板化）/ 锁屏（`lock-render.py` + `lock.sh`） | 全部 `includeTemplate "palette"`；accent/状态实底上的字形用 `on_accent`，锁屏自适应亮字用 `fg_inverse`；浅色玻璃 alpha 通过 `$c._variant` 收紧；Kvantum/fcitx5 SVG 与证书在暗色下保持字节一致 |
| 锁屏缓存 | `dot_config/i3/scripts/lock-render.py.tmpl` + `dot_config/systemd/user/lockscreen-render.service.tmpl` | base 缓存名 `base-<wallpaper|solid>-<layout8>-<bg6hex>.png` 按主题 `BG_BASE` 分键；`theme switch` 先重启 `lockscreen-render.service` 重读渲染后的颜色常量，再启动 `lockscreen-refresh.service` 重渲染缓存 |

**运行时状态**（不在 git 里）：`${XDG_STATE_HOME:-~/.local/state}/theme/active.json`，
形如 `{"palette":"song","variant":"dark"}`。缺失/非法/未知一律回退 `song/dark`，
解析器静默降级（`cat` 失败即空）。状态目录 `0700`、文件 `0600`，写入用 tmp+rename 原子替换。

**`song/light`** 为「晨光」暖纸昼色（`bg_base #f5f2ea` 等 18 token，值定稿见
`.chezmoidata/palettes.yaml`）：深黛绿强调、朱砂收深以满足浅纸 AA；浅色变体下
`accent_bright` 是更深的强调（hover），`success`/`accent` 接近、靠图标区分。

**Legacy**：`.chezmoi.yaml.tmpl` 的 `data.colors` 保持不变并加注说明——它仍被
batch 2 的终端模板（wezterm/tmux 等）消费，迁移完成前不得删除；verify 脚本用
漂移守护保证它与 `song/dark` 的 16 个 token 逐字节一致。

**验证（eos-vm，2026-12-31）**：`verify-theme.sh`、`verify-design-tokens.sh`、
`lint-abs-paths.mjs`、`verify-lock-multimonitor.sh`（53/0）全绿；暗色基线 16 色值保持
（dunst/lock.sh/clipboard.py/Kvantum kvconfig/fcitx5/SVG/gtk settings 字节一致；rofi
palette 的 `rgba()`→8 位 hex 为等价 alpha 变换）。live `DISPLAY=:0` 下
`theme switch song dark|light`、斜杠形式、`theme toggle` 全部成功，i3/eww/picom/
fcitx5/i3lock 存活、dunst 与 lockscreen-render 正常重启；切换前后 `git status` 哈希
不变（状态只在 `~/.local/state/theme/active.json`）。Xvfb 下 rofi picker 实际输入
`light` 回车切换成功（live PID 未被测试影响），亮暗截图 ROI 亮度 7.15→54.9；
锁屏亮暗渲染无缺口（守护进程随切换重启），亮色流动性验证另见
`~/theme-verify/artifacts/REPORT.md`（eos-vm）。

**batch 2（未做）**：仅终端栈（nvim / wezterm / tmux / pi）仍读 legacy
`.chezmoi.yaml.tmpl data.colors`；它们迁到 `includeTemplate "palette"` 后即可删除该
legacy block（届时 `verify-theme.sh` 的漂移守护同步移除）。
