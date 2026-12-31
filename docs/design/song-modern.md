# 墨青极简 · Song Liquid Glass 2.0 — 桌面设计规范

> 本文件是桌面 UI 设计的**唯一权威依据**（Song Modern / 墨青极简 · Ink & Celadon）。
> 它取代 `song-liquid-glass.md` 作为新实现的视觉规范；旧文档在后续 docs pass 中补链，不在此改动。
> 适用环境：Arch Linux + X11 + i3wm + eww + picom + rofi + dunst + GTK/Kvantum + fcitx5 + WezTerm/tmux/nvim。
> 参考帧：**168dpi（2560×1600，scale=1.75，rel=1.0）**；文中的 px 除非特别说明均为该机器上的实际 CSS px。
> 色彩唯一来源：`.chezmoidata/palettes.yaml` 的 `song/dark`（经 `.chezmoitemplates/palette`
> 解析；运行时主题状态见 `docs/design/theme-system.md` §7）。`.chezmoi.yaml.tmpl` 的
> `data.colors` 仅作为 batch 2 终端模板（wezterm/nvim/pi）的 legacy 镜像保留，值须与
> `song/dark` 一致。禁止在组件里硬编码 hex（rofi 的 `rgba()` 字面量已被 8 位 hex 取代，
> 见 `docs/design/theme-system.md` §3.4/§7）。

---

## 1. 名称与理念

**墨青极简 · Song Liquid Glass 2.0** — modern minimal（2025–2026）的宋式克制：
不出挑、不堆叠、不装饰过度，用**明度层次 + 1px 发丝线**替代重阴影和花哨特效。

核心原则：

1. **玻璃只用在 chrome / 瞬态层**：常驻 bar、弹层、菜单、通知、OSD 才允许半透明玻璃；
   内容卡片用低对比墨青面，不把整屏做成玻璃。
2. **深度靠明度差 + 1px 发丝线**，不靠多层 CSS 外阴影叠加；外阴影只允许 picom 一处统一投影。
3. **唯一强调色**：汝窑天青 `#9ec8c0`（hover/强调用 `accent_bright #b8dcd4`）。
   不再引入蓝紫、粉红等第二种强调色。
4. **朱砂唯一化**：`seal #c8452c` 只用于「当前 workspace / 当前标记」一处语义
   （eww bar 当前 workspace 印章；终端域仅 tmux 当前窗口名可作呼应）。
5. **留白与尺度**：更大的圆角、更宽松的间距、更清晰的文字层级，宁少勿多。
6. **单一 token 源**：所有颜色从 `.chezmoidata/palettes.yaml` 经解析器来；组件只消费
   token / rgba 派生，不在局部创造第三套色板。亮色日间变体 `song/light`「晨光」与
   `on_accent`/`fg_inverse` 契约见 `docs/design/theme-system.md` §7。

---

## 2. 色彩体系

### 2.1 Token 表（`song/dark`，`.chezmoidata/palettes.yaml`；legacy 镜像 `.chezmoi.yaml.tmpl data.colors`）

| Token | Hex | 角色 / 语义 | 典型用法 |
|---|---|---|---|
| `bg_base` | `#131619` | ink canvas — 最深基底 | 壁纸兜底、窗口底、bar/popup 玻璃基色、scrim 基色 |
| `bg_elevated` | `#1a1f23` | 浮层/抬升面基色 | 卡片/弹层强调格、菜单/OSD 玻璃基色 |
| `ink` | `#232a2f` | surface / separators | 分隔、凹槽、非活跃边框、次要表面 |
| `ink_strong` | `#2e373d` | raised surface / hover / active fill | hover 底、激活填充、抬升层、遮罩 |
| `fg_primary` | `#eae8e1` | 月白 — 主文字 | 标题、正文、主图标、高亮文字 |
| `fg_secondary` | `#a4aaa5` | 蟹壳青 — 次文字 | 次级文本、静默图标、未选中项 |
| `fg_muted` | `#7e8884` | 弱化三级文字 | 占位符、时间戳、微标签、限制性说明 |
| `accent` | `#9ec8c0` | 汝窑天青 — 唯一强调色 | focus、active、link、进度条、选中边框、图标激活 |
| `accent_bright` | `#b8dcd4` | 天青高亮 | hover emphasis、关键强调文字、focus 文本 |
| `seal` | `#c8452c` | 朱砂 — **仅**当前 workspace / 当前标记 | bar 当前 workspace 印章；tmux 当前窗口名（终端延伸） |
| `warn` | `#d8a23c` | 藤黄 — warning / attention | 警告、待更新角标、提醒、退格态 |
| `error` | `#cc6650` | 陶红 — error / destructive | 错误、危险、破坏性操作、critical 通知 |
| `success` | `#8fbf8f` | 苔青 — success | 成功、已连接、完成状态、终端 ANSI green |
| `ochre` | `#a0522d` | 赭石 — 副暖色 / 印章底 | 锁屏题跋印章（非新 error 红）、终端 ANSI red、暖色点缀 |
| `ink_text` | `#111814` | 深色字（浅底/亮底上的暗字） | 天青/浅色实底上的字、锁屏亮底诗句与时辰 |
| `ink_text_dim` | `#2a3531` | 次阶深色字 | 浅底上的次级文字、锁屏亮底落款 |

### 2.2 旧 token / 旧值迁移表

| 旧值 / 旧语义 | 新映射 | 说明 |
|---|---|---|
| `bg_base #1a1a1e` | `bg_base #131619` | 更深的墨青底 |
| `bg_elevated #21212a` | `bg_elevated #1a1f23` | 抬升面 |
| `ink #2e2e36` | `ink #232a2f` | 分隔/表面 |
| 旧 `surface1 #3a3a44` / `surface2 #464652` 等 Catppuccin 别名 | `ink_strong #2e373d` | 新代码只使用语义 token，不再新增别名 |
| `fg_primary #e8e6df` | `fg_primary #eae8e1` | 月白 |
| `fg_secondary #9a9a92` | `fg_secondary #a4aaa5` | 蟹壳青 |
| 旧 `#85857d` / `#6f6f68` 弱文字 | `fg_muted #7e8884` | 统一三级文字 |
| `accent #9ec8c0` | `accent #9ec8c0`（不变） | hover/强调加 `accent_bright #b8dcd4` |
| `seal #c8452c` | `seal #c8452c`（不变） | 语义更严格：仅当前 workspace / 当前标记 |
| `warn #d8a23c` | `warn #d8a23c`（不变） | — |
| **旧 `error #a0522d`** | **旧用途改 `ochre #a0522d`**；新错误语义用 `error #cc6650` | 关键拆分：锁屏印章/暖色底保留赭石；错误/危险统一用陶红 |
| 旧苔绿 `#8a9a6b`（终端/成功） | `success #8fbf8f` | 成功、ANSI green |
| `ink_text #202024` | `ink_text #111814` | 深色字 |
| `ink_text_dim #3a3a34` | `ink_text_dim #2a3531` | 次阶深色字 |

**语义纪律**：
- 选中 / 激活 / focus / 链接 → `accent`（hover → `accent_bright`）；禁止蓝紫系。
- 警告 / 提醒 / 待更新 → `warn`；错误 / 删除 / critical → `error #cc6650`。
- 当前位置 / 当前标记 → `seal #c8452c`，全屏最多出现一处（终端 tmux 当前窗口名除外，作为跨端呼应）。
- 锁屏题跋印章、暖色装饰 → `ochre #a0522d`，不占用新 error 红，也不僭越朱砂。

### 2.3 对比度（在 `bg_base` / `bg_elevated` 上）

| 前景 | on `bg_base #131619` | on `bg_elevated #1a1f23` | 目标 / 备注 |
|---|---|---|---|
| `fg_primary #eae8e1` | ≈14.8:1 | ≈13.6:1 | ≥13:1，满足 AAA 正文 |
| `fg_secondary #a4aaa5` | ≈7.7:1 | ≈7.0:1 | ≥7:1，AAA 次级 |
| `fg_muted #7e8884` | ≈5.0:1 | ≈4.5:1 | ≥4.5:1，AA 边界；更小字号建议配 `fg_secondary` |
| `accent #9ec8c0` | ≈9.9:1 | ≈9.1:1 | 强调/链接安全 |
| `warn #d8a23c` | ≈7.9:1 | ≈7.2:1 | 安全 |
| `success #8fbf8f` | ≈8.7:1 | ≈7.9:1 | 安全 |
| `error #cc6650` | ≈4.8:1 | ≈4.4:1 | `bg_base` 上达 AA；`bg_elevated` 上小字请加粗或改用在 `bg_base` |
| `ochre #a0522d` | ≈3.2:1 | ≈3.0:1 | **印章底/色块用**，不作为常规正文文字色 |
| `ink_text #111814` on `accent` | — | — | ≈9.9:1，天青实底上的暗字安全 |
| `ink_text` on `seal` | — | — | ≈3.7:1；印章字须大/粗或改用 `fg_primary` 以保证可读 |

---

## 3. 玻璃 / 透明度阶梯（168dpi 实际 CSS px）

| 层级 | 规格 | 用途 |
|---|---|---|
| Bar shell（常驻） | `rgba($bg-base, 0.76)` + picom blur（bar 不再列入 `blur-background-exclude`）+ 玉色 sheen/rim；1px hairline + inset top highlight + top accent rim + 柔和接触阴影；圆角 12 | eww bar 浮动外壳 |
| Popup shell（瞬态） | `rgba($bg-base, 0.86)` + `1px solid rgba($fg-primary, 0.10)` hairline + inset top highlight `inset 0 1px 0 rgba($fg-primary, 0.06)` | 所有 eww popup / rofi 卡片 / dunst 卡片 |
| Cards / normal cells | `rgba($bg-elevated, 0.55)` + `1px solid rgba($fg-primary, 0.07)` hairline | 弹层内常规卡片、列表行、信息块 |
| Emphasized cells | `rgba($accent, 0.10)`（选中/激活语义）或 `rgba($bg-elevated, 0.72)`（抬升强调卡片） | 按角色二选一，不叠加第三种 alpha |
| Transient menus / OSD / dunst / tray-menu | alpha `0.88–1.0`（tray menu **必须不透明**，eww menu 窗口非 ARGB） | OSD、dunst、右键菜单、eww 托盘菜单/提示 |
| Scrim | `rgba($bg-base, 0.55)` | 全屏点击遮罩（不模糊、不投影） |
| 唯一外阴影 | picom 统一：`0 6px 16px rgba(#06090b, 0.42)` | 常规窗口/弹层唯一外阴影；bar 例外仅允许 `0 2px 4px rgba(#06090b, 0.38)` 接触阴影 |

> 规则：常规外阴影全屏只有 picom 一份；scrim、rec-frame 在 picom 中排除阴影/模糊/圆角
> （`rounded-corners-exclude` / `blur-background-exclude` / `shadow-exclude`）。bar 仍排除阴影与圆角，
> 但已从 `blur-background-exclude` 移除以吃到背景模糊。玻璃层级之间以
> 0.76 / 0.86 / 0.55 / 0.88–1.0 区分，禁止随手写 0.3/0.65/0.75 之类散值。

---

## 4. 发丝线（Hairlines）

| 级别 | 值 | 用途 |
|---|---|---|
| subtle | `rgba($fg-primary, 0.06)` | 内部分隔、列表项之间、极弱轮廓 |
| default | `rgba($fg-primary, 0.10)` | shell 外框、卡片边框、窗口边线（统一 1px） |
| strong / focus | `rgba($accent, 0.55)` | focus ring、选中/激活边框（**唯一允许带天青色的发丝线场景**） |

- 发丝线固定 1px（在 168dpi 下仍为 1 设备 px），不随 DPI 缩放到 2px 以上。
- 天青染色的边框只做 focus / selected / active 的例外；常态分隔一律用 `fg_primary` 低 alpha，
  避免整屏发青。**例外**：bar shell 顶缘的玉色 rim 使用 `rgba($accent, 0.32)`，作为材质高光
  而非 focus/状态色（其余边框仍为 `fg_primary` 0.12）。
- 组件内的强调竖条（如 rofi selected 3px bar、dunst 左侧 3px stripe）属于状态标记，不算通用发丝线。

---

## 5. 圆角（168dpi 实际 px）

| Token | 值 | 用途 |
|---|---|---|
| xs | 6 | 小角标、小图标底、输入框内小元素、极小 chip |
| sm | 8 | 按钮、小卡片、行内 hover 底、app 图标框 |
| md | 12 | 卡片、列表行、popup 内常规容器 |
| lg | 14 | popup / 窗口 / dunst / 弹层外壳 |
| xl | 16–18 | rofi 窗口（16–18） |
| full | 999 | **仅**开关、滑块轨道/滑块、胶囊 chip；禁止到处用胶囊 |

> floating bar shell 圆角已调整为 **12**（原 16）；其内部圆角按嵌套递减：
> lead 左角 11 / 模块 hover 8 / tray 8 / workspace seal 6（无独立轨道圆角，含 active 朱砂印）。popup / 窗口圆角（14）不变。
> 旧的 3–5px 碎圆角体系作废（seal 印章可按 xs=6 保留方正感，属例外审美元素）。

---

## 5A. 线与转角（Stroke & Corner System）

> 基础层：本节登记「线与转角体系」的 token 与几何下限。eww 侧由
> `dot_config/eww/styles/colors.scss.tmpl` 的 `$stroke-*` 与提高后的发丝线 alpha 实现
> （`base.scss.tmpl` 的 glass mixin 已改用 2px 结构边）；Cairo 侧（i3 选区/OCR 框）由纯头文件
> `dot_config/i3/scripts/selection-draw.h` 提供同源常量与绘制函数，两套数值必须一致。

### 5A.1 描边 token 表（168dpi 基准 px）

| Token | 值 | 角色 | 典型用法 |
|---|---|---|---|
| `$stroke-hairline` / `SD_STROKE_HAIRLINE` | 1 | 发丝级内线 | 内缩 hairline、分隔细节（sel 双层框内层） |
| `$stroke-rim` / `SD_STROKE_RIM` | 2 | **结构边（默认）** | glass-shell / glass-bar / glass-card / glass-accent 边框、选区主边框 |
| `$stroke-bold` / `SD_STROKE_BOLD` | 3 | 加重边 | 强调状态边、角标线宽、状态界引条纹 |
| `$stroke-keyline` / `SD_STROKE_KEYLINE` | 4 | 外层 keyline | 选区双层框外描边（同路径加宽绘制，见 §5A.4） |

- 发丝线 alpha 同步上调（`colors.scss.tmpl`）：subtle `0.06→0.12`、default
  `0.10→0.18`、card `0.07→0.14`、focus `0.55→0.65`；旧值在亮壁纸上不可见，
  新值保证 2px 结构边在深底上有存在感。legacy 别名（含 `$hairline-*` 名称）全部保留。
- 结构边规则：不再用单层 1px 弱边充当外框。eww 玻璃 mixin 一律
  `border: $stroke-rim solid <hairline>` + 顶部 inset 高光
  （`inset 0 1px 0 rgba($fg-primary, 0.22~0.28)` 模拟 rim 光），mixin 签名不变，
  调用方布局尺寸不变（仅边宽 +1px，组件原 padding 不另加）。
- 1px hairline 保留用于：内部分隔线、内缩 hairline、列表项之间轮廓；
  **禁止**再用 1px 作为容器外框唯一边线。

### 5A.2 圆角阶梯（与 §5 同源，Cairo 常量对齐）

| Token | 值 | 用途 |
|---|---|---|
| xs / `SD_RADIUS_XS` | 6 | 小角标、小 chip、极小元素 |
| sm / `SD_RADIUS_SM` | 8 | 按钮、小卡片、行内 hover 底；弧角标半径亦取 8（`SD_ARC_BRACKET_RADIUS`） |
| md / `SD_RADIUS_MD` | 12 | 卡片、列表行、popup 内常规容器 |
| lg / `SD_RADIUS_LG` | 14 | popup / 窗口 / dunst / 弹层外壳 |
| xl / `SD_RADIUS_XL` | 16 | rofi 窗口（16–18 区间取下限）；截图选区圆角 |
| full | 999 | 仅开关、滑块、胶囊 chip |

- 圆角必须按嵌套递减：内层圆角 = 外层圆角 − 边宽入侵量（2px rim 场景约 −1~2）。
- Cairo 侧 `radius` 自动限幅到 `min(w,h)/2`，`r<=0` 退回直角矩形；调用方不得假设
  窗口给定的半径一定能画出（小选区自动收敛）。

### 5A.3 弧角标 helper（当前未用于选框 / OCR HUD）

- `sd_draw_arc_brackets()`（`selection-draw.h`）仍保留为可选 helper（半径
  `SD_ARC_BRACKET_RADIUS = 8`×scale，线宽默认 `SD_STROKE_BOLD = 3`，round cap/join）；
  每段弧前用 `cairo_new_sub_path()` 断子路径（否则 `cairo_arc` 会把上一段
  路径的当前点连到弧起点，出现斜穿选区的怪异曲线）。
- **当前 `selection-overlay.c` 与 `ocr-hud.c` 均不使用弧角标**：两者统一为
  干净的标准圆角矩形框，避免角标碎片与裁剪边界混淆/右侧多条平行线。

### 5A.4 选区 / OCR HUD 圆角框（Rounded Frame）

- 规范：选区框与 OCR HUD 框 = **2px accent-bright 主边框 + 4px keyline
  （`bg-base@0.55`）** 同路径居中绘制（`sd_draw_round_frame()`，
  `border_w=SD_STROKE_RIM`、`keyline_w=SD_STROKE_RIM`，总宽 6px），外侧再叠两层
  低 alpha 天青/状态色柔光晕（16px@0.10 + 8px@0.14~0.15）；圆角半径取
  `SD_RADIUS_SM = 8`（×scale），框内缘与精确裁剪边界对齐（不外探入裁剪区）。
  keyline 不是第二条独立矩形，而是同路径以 `(border_w + 2*keyline_w)` 加宽描边，
  主边以 `border_w` 覆盖其中心，露出两侧 keyline 形成层次。所有线 round cap/join。
  HUD 不再绘制内缩发丝线 / 弧角标（否则沿右边会出现多条平行线）。
- 选区外 dim：`sd_fill_dim_aperture()` 用 EVEN_ODD 填充「全画布 − 圆角孔洞」，
  选区拖拽态 alpha 取 **0.38**，idle 提示态取 **0.32**；强遮罩仍用
  `$glass-scrim 0.55`（全屏点击 scrim）。弱遮罩不得用于需要阻断点击的模态层。
- 渲染：`selection-overlay.c` 使用服务端双缓冲（冻结 BMP 一次性上传 base
  Pixmap；每帧合成到 back Pixmap 后单次 `XCopyArea` 呈现），避免全屏重绘产生
  黑帧/高速闪烁；指针移动按 ~8ms 帧间隔（~125fps）合并重绘。OCR HUD 保持
  ARGB 透明窗 + click-through + 扫描线/状态 badge（纯图标无文字）。
- 尺寸徽标：玻璃药丸（`bg-base@0.86` + `fg@0.16` 1px 边 + full radius），
  左侧 4.5px 天青 accent 圆点 + Inter 13px `W × H` 文本；默认贴选区下方
  10px（无空间翻转至上方），屏幕边缘 clamp。

### 5A.5 例外

- **全屏窗口 / 贴边选区**：全屏选区（孔洞=整屏）时 dim 填充为空操作，
  不得画出黑角；贴边选区时圆角框由绘制函数自动限幅/round join，不得越界绘制。
- **极小选区**（任一边小于约 2×(keyline+hairline inset)）：只画主边框，
  keyline/hairline 自动跳过（函数内以几何 guard 实现），不得出现自交路径。
- seal 印章 xs=6 方正感、rofi selected 3px 界引条、dunst 3px 左条属状态标记，
  不按结构边规则计（同 §4）。

---

## 6. 间距与布局

- **阶梯**：4px 基准，`4 / 8 / 12 / 16 / 20 / 24 / 32`。
- **Popups**：抽屉式 popup padding `32px`（`drawerPad`，168dpi）；内部卡片 padding `14–18px`；
  卡片/行间距 `12–18px`；行高 `42–52px`。非抽屉弹层（OSD / rec-controls / screenshot-popup）
  沿用旧值（popup padding `24px`，`popupPad` 不变）；tray-menu 使用独立 tray 度量 token
  （`menuPad` 12、`menuItemPadV` 14、`menuItemPadH` 18、`menuSepMargin` 10 等，168dpi 基准），
  字号对齐 `drawerBodySize` 24px。
- **Floating bar**（168dpi）：外壳高度 `48px`（`min-height 46 + 2px border`）+ 上/下 inset `6px` = 预留 `barHeight 60px`（不变）；
  页面左右 margin `16px`；`popupGap 10px` → popup 顶端距屏幕顶 `70px`；
  bar shell 圆角 `12px`、1px hairline；`edgeGap 16px`，popup 左右边缘与 bar shell 对齐。
- **Dunst**：`origin = top-right`，`offset = (16, 70)`，宽度约 `460px`（168dpi 当前档），高度上限 `480px`，圆角 `14px`；
  字体 `LXGW WenKai 11pt`（约 `25.7px`）；与 bar 下缘对齐，gap 遵循 4px 阶梯。
  启动前由 `dunst-start.sh` 等待 displayctl 写入 `Xft.dpi = 168`，避免 dunst 启动时缓存 96dpi 缩放。
- **尺寸求值**：eww 尺寸经 `.chezmoitemplates/eww-sizes`（消费 `.chezmoitemplates/scale`，
  `rel = scale/1.75`）在 apply 时烘焙；rofi 尺寸经 displayctl 生成的 `/tmp/rofi-dpi.rasi`。
  这些文件是尺寸真相，不在组件里写死与 DPI 无关的 px 常量。

---

## 7. 字体与排版

| 角色 | 字体 | 字重 | 字号（168dpi 档） | 备注 |
|---|---|---|---|---|
| 抽屉正文 / 列表项 / 按钮 | LXGW WenKai（霞鹜文楷） | Regular 400 | `drawerBodySize` 24px | 主要阅读与操作文本；行高 1.4–1.5 |
| 抽屉次级 / 元信息 / section label | LXGW WenKai / Source Han Serif CN | Regular 400 / Bold 700 | `drawerMetaSize` / `drawerLabelSize` 20px | 信息性次级文字用 `fg_secondary` |
| 抽屉标题 | Source Han Serif CN（思源宋体） | Bold 700 | `drawerTitleSize` 30px | popup-title / profile-host / bt-pair-device / weather-temp |
| 抽屉主数值 | JetBrainsMono Nerd Font | Bold 700 | `drawerValueSize` 36px | power-watts / bat-pct；bt-pair-code 48px（2 × body） |
| 中文界面正文（legacy / bar） | LXGW WenKai | Regular 400 | 13–14px（`fontSize` 14） | bar 与未重设计表面沿用（tray-menu 字号现对齐 `drawerBodySize` 24px）；行高 1.4–1.5 |
| 标题 / 时钟展示（legacy） | Source Han Serif CN | SemiBold 600 / Bold 700 | clock 沿 `clockFontSize` 17；legacy popup title `popupFontSize` 18 | bar / OSD 等 legacy 表面；字距 ±2px |
| section label（legacy） | Source Han Serif CN 或 LXGW WenKai | SemiBold 600 | 12px | 未改用 drawer 令牌的旧表面，**克制使用** |
| 西文 / 数字 / 等宽 | JetBrainsMono Nerd Font | Regular 400 / Medium 500 | 随组件阶梯；micro 11–12px | 时钟、百分比等启用等宽数字 `tnum` |
| 图标 | Symbols Nerd Font | Regular 400 | 抽屉 `drawerIconSize` 28px；legacy 沿用 `iconSize` 23 / `popupIconSize` 22 | 图标色阶见 §9 |
| 印章 / workspace 字形 | Chong Xi Small Seal（崇羲篆体） | Regular | 随印章尺寸 | 回退 LXGW WenKai；>10 回退数字 |
| Dunst 通知 | LXGW WenKai | Regular 400 | 11pt（168dpi 约 25.7px） | 字号由启动时 `Xft.dpi` 决定（见 §6） |

- **禁止 300 及以下细字重**；最小 400。行高 1.4–1.5。
- 抽屉（`open-popup.sh` 11 个 popup/对话框）采用 20 / 24 / 30 / 36 四阶字号，对应
  `.chezmoitemplates/eww-sizes` 的 `drawerMetaSize`/`drawerLabelSize` 20、`drawerBodySize` 24、
  `drawerTitleSize` 30、`drawerValueSize` 36，图标 `drawerIconSize` 28；信息性次级/元信息文字
  使用 `fg_secondary`，装饰性箭头/圆点可保留 `fg_muted`。
- Legacy 表面（bar / OSD / rec-controls / screenshot-popup 及共享基础样式）保持
  既有令牌与值不变：`iconSize` 23、`fontSize` 14、`clockFontSize` 17、`popupIconSize` 22、
  `popupFontSize` 18、`popupPad` 24、`osdW/H` 350/198 与 screenshot 尺寸；旧
  `fontSize / popupFontSize` 体系不再用于抽屉排版。
- tray-menu：字号现对齐 `drawerBodySize`（168dpi 基准 24px），tray 专属度量 token 已放大
  （168dpi 基准 `menuPad` 12、`menuItemPadV` 14、`menuItemPadH` 18、`menuSepMargin` 10、
  `tipFontSize` 20、`tipPadV` 10、`tipPadH` 16），箭头/check 由 `drawerBodySize` 比例推导；
  共享 legacy 令牌（`fontSize` 14 等）保持不动。
- 时钟与电池/百分比数字使用 tabular numerals（`font-feature-settings: "tnum"` 或等宽字体）。
- 西文回退：fontconfig 已把请求 `LXGW WenKai` 的字体栈替换为
  `[JetBrainsMono Nerd Font, LXGW WenKai]`，组件只需声明单一文楷字体名，无需重复字体栈。

---

## 8. 动效

> 动效 token、统一减少动态效果开关、picom 窗口动画与 EWW 微交互边界以
> `motion-system.md` 为准（本节仅保留视觉规范摘要）。

- **强度 token**：快 `120ms` / 标准 `160–180ms` / 慢 `240ms`；曲线与用途见 `motion-system.md` §2。
- **窗口动画**：由官方 picom 13 动画统一提供，实际范围为普通窗口 open/close/show/hide、
  EWW 弹层 open、Rofi open/close、Dunst open/close；EWW 弹层 close 因 `open-popup.sh` 的
  prehide 防闪屏保护默认即时关闭（无 close 动画）。配置分 `picom.conf`（动画 ON）与
  `picom-off.conf`（动画 OFF）；窗口级 scale/translate 仅限 token 内的克制幅度。
- **EWW 微交互**：仅做控件级微交互（hover/focus/active、开关/滑块/进度/指示器），只过渡
  颜色 / 透明度 / 边框 / 盒阴影等属性，时长取 §2 token；不做逐字动画，不承担窗口级动画
  （弹层 open 由 picom 提供）。
- **禁止**：bounce、过冲 / 弹性曲线；**除 `urgent-pulse` 必要状态反馈外禁止任何无限循环
  动画**（bar 当前 workspace urgent 的 `1s ease infinite alternate` 透明度脉冲为唯一例外）；
  静态元素不做持续动画。
- **减少动态效果**：`~/.local/bin/motion-mode on|off|toggle` 统一控制状态文件、gsettings
  `enable-animations`、picom 配置与 EWW `motion_mode`；关闭时窗口动画与控件过渡即时完成，
  仅保留 `urgent-pulse` 必要状态反馈。

---

## 9. 组件规范

### 9.1 Floating bar

- **结构**（左 → 右）：
  - 左端：**与 bar 融为一体的 App 引首区 + 满高融合工作区段**：
    - **app-grid 引首区（`.bar-lead`）**：占满 bar 内部高度（`46px = barShellH - 2`）、宽 `44px`，
      紧贴 bar 内侧的左/上/下边缘，左侧圆角 `11px`（outer radius 12 - 1），背景透明；
      hover 时整段铺 `fg_primary@0.06` 淡底 + 图标提亮，lead 图标 `32px`。**不再是独立的圆角 chip**。
    - **通高 1px 发丝分隔线**（`.bar-left-divider`，`fg_primary@0.07`）紧接引首区右缘，
      明确功能区划分但不留空隙（不变）。
    - **满高融合工作区段（`.bar-track`）**：紧接 lead 分隔线，**无浅槽、无独立圆角**，透明底、无边框/阴影、
      padding 0、margin 0，高度占满 bar 内高 `46px`（`barShellH - 2`）；内为篆体天干组：单元 `44×46`
      （宽同 lead `barLeadW`）、**无独立框**，篆体（Chong Xi Small Seal）`30px`，间距 `4px`，
      仅当前项是朱砂实底印章（圆角 xs=6、乳白字、top inset 高光），occupied 用天青，
      idle 用 `rgba($fg-primary, 0.70)`，urgent 用 warn pulse；hover 整格铺 `fg_primary@0.06` 淡底/淡环，
      active 悬停时保持朱砂实底（仅叠加淡环与 top 高光）。
    - 四枚独立 keycap 方框已废除，避免“键盘键帽堆叠 + 朱砂块过重”。
  - 右端：systray（托盘）+ 极简状态簇（网络/电量/更新/常亮/控制中心等按现有语义）- clock（落款）- bell（通知）。
    - 模块按钮：`40×40` hit target，padding `0 6px`，hover 圆角 8；模块图标 font-size `30px`。
    - systray：图标 `28px`，tray gap 6、tray pad 5、tray 盒高 40px；通知 bell 包裹 `30px`。
    - 字号：clock `19px`；bar 正文 / 电池百分比 `15px`；分隔符 `15px`。
    - 右组间距 6、shell 右内边距 12。
  - **去掉冗余分隔符**：只在语义大分组之间保留少量「·」（`.bar-sep`，文本契约见 §10），
    组内不插分隔符。
- **几何**：floating shell 高 48（`min-height 46 + 2px border`）+ 上下 inset 6（预留 60）；左右页边距 16；
  圆角 12；`rgba($bg-base, 0.76)` + 1px hairline；picom blur 开启（`blur-strength 8`）。
- **玻璃材质（`.bar-shell`）**：
  - 底色 `rgba($bg-base, 0.76)`；
  - sheen 渐变 `linear-gradient(to bottom, rgba($accent, 0.12) 0%, rgba($accent, 0.04) 18%, rgba($accent, 0) 48%, rgba(#06090b, 0.16) 100%)`；
  - border `1px solid rgba($fg-primary, 0.12)`，`border-top-color: rgba($accent, 0.32)`（玉色 rim）；
  - box-shadow `inset 0 1px 0 rgba($fg-primary, 0.18), inset 0 -1px 0 rgba(0, 0, 0, 0.22), 0 2px 4px rgba(#06090b, 0.38)`；
  - picom 背景模糊已对 bar 开启（见 §9.6）。
- **视觉噪音最小化**：减少边框套边框；图标统一走 Symbols Nerd Font；hit target 至少 40px
  （横向可点区 generous，不把按钮挤成 20px）。
- **颜色层级**：休息态 bar 前景 `rgba($fg-primary, 0.74)`（图标与文字同此色）；hover `fg_primary`；active/当前 `accent`；
  当前 workspace 印章唯一用 `seal #c8452c`；低电/告警用 `warn` 或 `error`（按严重度）；
  更新/未读角标 = 8px `warn` 圆点（badge），不放大成红点。
- **workspace seal**：篆体印章保留；active 为朱砂实底（圆角 xs=6），occupied / idle / urgent 均**不再画独立方框**
  （无 box-shadow 轮廓），只用字色与 hover 区分；紧接 lead 分隔线、满高融合排列（单元 `44×46`、
  字号 `30px`、间距 `4px`），hover 整格淡底且 active 保持朱砂实底，active 不缩放。

### 9.2 Popups（eww）

- 统一玻璃卡片：popup shell `rgba($bg-base, 0.86)`、圆角 14、抽屉 padding `32px`
  （`drawerPad`）、1px `rgba($fg-primary, 0.10)` hairline、inset top highlight
  `rgba($fg-primary, 0.06)`；非抽屉弹层（OSD / rec-controls / screenshot-popup）
  保持既有 padding `24px`（`popupPad`）等旧值不变；tray-menu 走 tray 专属放大度量、
  字号对齐 `drawerBodySize`（见 §6 / §7）。
- Header：back 按钮 42×42、标题（Source Han Serif CN Bold 30px = `drawerTitleSize`，
  `fg_primary`，bottom padding 20）、close/操作图标按钮 44×44（图标 25px =
  `mulf drawerIconSize 0.90`）；header 图标 hover 用 `ink_strong` 底 + `accent` 图标。
- 抽屉排版四阶（168dpi）：标题 `30px`（`drawerTitleSize`，serif）；正文/列表项名/按钮/操作标签
  `24px`（`drawerBodySize`）；section label / 次级 / meta / 时间 / 版本 / 提示 / 空态 `20px`
  （`drawerLabelSize` / `drawerMetaSize`）；主数值 `36px`（`drawerValueSize`，power-watts / bat-pct），
  bt-pair-code 48px（`2 × drawerBodySize`）。图标基准 `drawerIconSize` 28px，沿用既有比例倍数
  （如 0.88/0.92/1.08/1.35）。
- 颜色：信息性次级/meta 文字用 `fg_secondary`（section-label 同步改为 `fg_secondary`），
  主文字 `fg_primary`；装饰性 chevron/箭头/圆点可保留 `fg_muted`；section-label padding
  `16px 2px 10px 2px`，separator margin `16px 0`。
- 开关（switch）：胶囊 full 999，`160ms`（`motion-standard`，见 `motion-system.md`），`60×32`、knob `25px`（on margin-left `29px`）；
  mini-switch `50×28`、knob `20px`（on margin-left `23px`）；开 = `accent` 底 + `ink_text` 或
  `fg_primary` 滑块；关 = `ink` / `ink_strong` 底。
- 卡片 / 行：`rgba($bg-elevated, 0.55)` + 1px `rgba($fg-primary, 0.07)`；圆角 md 12；
  padding `14–18px`；行高 `42–52px`；间距 `12–18px`；hover `rgba($ink-strong, ...)` / `accent 10%`；
  active/selected = `rgba($accent, 0.10)` + 1px `rgba($accent, 0.55)` border。
- 滑块（slider）：胶囊/大圆角轨道（track，`ink` 55%），填充 `accent`，thumb 高对比 `fg_primary`/`accent_bright`，
  圆角 full 999。
- 图标色阶统一：resting `fg_secondary`、hover `fg_primary`、active/selected `accent`；
  badge 8px `warn` 点。
- 抽屉几何（168dpi，`.chezmoitemplates/eww-sizes`）：

| Popup | 宽高 token | W×H |
|---|---|---|
| profile-card | `profileW/H` | 620×921 |
| network-popup | `networkW/H` | 680×860 |
| bluetooth-popup | `btW/H` | 660×440 |
| control-center | `controlW/H` | 740×917 |
| calendar-popup | `calendarW/H` | 760×878 |
| notification-popup | `notificationW/H` | 700×660 |
| updates-popup | `updateW/H` | 640×700 |
| audio-popup | `audioW/H` | 640×430 |
| power-popup | `powerW/H` | 680×1068 |
| storage-popup | `storageW/H` | 680×540 |
| bt-pair-dialog | `btPairW`（高度自适应） | 640 |

> 注：profile-card / control-center / calendar-popup / power-popup 的固定高度按实际渲染内容设定；
> GTK 会在内容 min-height 超过固定窗口高度时自动撑高窗口，因此需预留足够高度避免溢出。

- 滚动与截断（collector 侧，shared）：长列表用 `scroll` 包裹（wifi-list、calendar events）；
  `notifications.py` 图标 48px（`2 × drawerBodySize`）、标题 `limit-width 18`、正文 `28`、
  item spacing `14`、scroll spacing `6`；`events.py` 标题 `limit-width 14`、list spacing `12`；
  `wifi_scan.py` ssid `limit-width 16`；`bluetooth.py` 设备名 `limit-width 14`、row spacing `12`；
  `updates.py` pkg-name `limit-width 18`、item spacing `12`。
- 明确不变：bar、OSD、rec-controls、screenshot-popup 的视觉与令牌不在本次抽屉
  排版改造范围内（legacy `popupFontSize 18` / `popupIconSize 22` / `popupPad 24` / `iconSize 23` /
  `fontSize 14` / `clockFontSize 17` / `osdW 350` / `osdH 198` / screenshot 尺寸全部保留）。
  tray-menu 不在抽屉 popup 改造范围内，但字号已对齐 `drawerBodySize`（168dpi 24px）、
  tray 专属度量 token 已放大（`menuPad` 12 / `menuItemPadV` 14 / `menuItemPadH` 18 /
  `menuSepMargin` 10 / `tipFontSize` 20 / `tipPadV` 10 / `tipPadH` 16，168dpi 基准）；
  共享 legacy `fontSize 14` 等令牌保持不动。
- OSD 同族：居中玻璃卡片、圆角 lg 14、alpha 0.88–0.9、图标与百分比层级清晰、tabular 数字。

### 9.3 Rofi

- 所有 active 模式（launcher / drun / window / clipboard / powermenu / keepawake / keyhint）
  **共享同一卡片外壳**：圆角 16–18（xl）、`1px solid rgba($fg-primary, 0.10)` hairline、
  玻璃 `rgba($bg-base, 0.88)`（`--rofi-glass-bg` 手维护 rgba 与 token 同步）。
- **居中 launcher** 宽度约 680–720 logical px；实际宽度通过 `/tmp/rofi-dpi.rasi` 的
  `rofi-launcher-width` / scale 约定求值，禁止在 rasi 里写死 px。
- 条目行高 `44–48px`；选中态统一：`rgba($accent, 0.12)` 填充 + 1px `rgba($accent, 0.55)`
  边框，**或**左侧 3px `accent` 界引竖条（同一模式内二选一，保持一致）。
- 字体统一 LXGW WenKai（西文经 fontconfig 回退 JetBrains Mono）；标题/提示层级一致；
  inputbar 底 `rgba($bg-elevated, 0.55)` 或 `ink` 系，focus 用 `accent` 底线/边框。
- 清理死主题：`drun-grid`、`launchpad` 等未被引用的旧主题不再注册/引用，删除死代码由实现负责；
  `palette.rasi.tmpl` 成为唯一调色板导入源。
- rofi 2.0 元素状态必须两段式选择器：
  `element normal.normal, element alternate.normal { ... }`、
  `element selected.normal, element selected.active { ... }` 等，否则默认 Solarized 风会抢样式。
- 行协议：每行 `文本\0info\x1f<payload>\0icon\x1f<icon>\n`；**info 必须在 icon 之前**
  （rofi 先见 icon 会丢后续 info）；`ROFI_INFO` 消费的 `<payload>` 与 label 文案保持契约不变。

### 9.4 Dunst

- 玻璃卡片：圆角 14（lg）、玻璃 `rgba($bg-base, 0.88–0.90)`、1px `rgba($fg-primary, 0.10)` hairline；
  critical 可提高到 0.94–1.0。
- 左侧 `3px` 强调条纹 **或** 图标底 `accent` 着色（统一一种语言）：low/normal = `accent`，
  critical = `error #cc6650`；icon 圆角 8–12，最大 28–32px。
- 层级：标题 `fg_primary` SemiBold，正文 `fg_secondary`，时间/元信息 `fg_muted` micro。
- 进度条（若有）：圆角 full，track `ink` / `rgba($fg-primary,0.10)`，fill `accent`。
- 位置：`origin = top-right`，`offset = (16, 70)`（对齐 bar 下方），宽度约 420px @168dpi，
  gap 8–10。

### 9.5 i3

- `gaps inner 12`（168dpi 实际 12px；经 scale 机制求值）；`default_border pixel 2`。
- 颜色：
  - focused：边框 `accent`，标题/文字 `fg_primary`，indicator `accent`。
  - focused_inactive：边框 `ink`，文字 `fg_secondary`。
  - unfocused：边框 `ink`（或更暗一点的 `ink` 阶），文字 `fg_muted`。
  - urgent：边框/文字 `error #cc6650`（不再用旧赭石）。
- **不新增标题栏**（保持当前无 titlebar 设置，不与 `pixel 2` 边框冲突）。
- 所有既有 keybinding、模式、热键一律保留，不在美化中改动行为/键位。
- 壁纸脚本默认纯色 `#131619`（`run_once_after_generate-default-wallpaper.sh`）。

### 9.6 Picom

- 模糊：`blur-method = "dual_kawase"`，`blur-strength = 8`（从 6 提到 8，配合 bar 玻璃；若 popup 回归可回退 6），
  `blur-background = true`，`blur-background-fixed = true`。
- bar 已从 `blur-background-exclude` 移除，因此 bar 吃到背景模糊；bar 仍保留在
  `shadow-exclude` / `rounded-corners-exclude` / `opacity-rule`（100）。popup-scrim 仍在 blur 排除中。
- 圆角：全局 `corner-radius = 14`（lg 档），`detect-rounded-corners = true`；
  rofi 的圆角由 rofi CSS 自绘（`corner-radius-rules` 对 Rofi 置 0）；bar/scrim/rec-frame/desktop/slop 排除。
- 阴影：唯一外阴影 `0 6px 16px rgba(#06090b, 0.42)`：
  `shadow = true`、`shadow-radius = 16`、`shadow-offset-x = 0`、`shadow-offset-y = 6`、
  `shadow-opacity = 0.42`、`shadow-color = "#06090b"`（实现若版本支持）、`shadow-clipping = true`。
- 保留现有 opacity-rule（fullscreen=100、override_redirect=100、popup-scrim、bar、Rofi、Dunst、
  wezterm、lightdm 等），不得破坏「全屏视频不透明」「popup 点击前 prehide」语义。
- `blur-background-exclude` / `shadow-exclude` / `rounded-corners-exclude` 的窗口名必须与 eww
  实际窗口名逐字一致：`Eww - bar`、`Eww - popup-scrim`、`Eww - rec-frame`、`Notification` 等
  （注意 `Eww - bar` 目前只出现在 shadow/rounded-corners exclude，不在 blur-background-exclude）；
  改 eww window 名必须同步 picom（见 §10）。
- 保留 fcitx5 的 `override_redirect = true && class_g != 'fcitx'` 例外（候选窗 ARGB 需模糊）；
  保留 `detect-client-opacity = true`（open-popup 的 prehide 依赖）。
- 窗口/弹层动画范围、时长与开关见 `motion-system.md`（普通窗口 open/close/show/hide、EWW 弹层 open、Rofi open/close、Dunst open/close；EWW 弹层关闭即时无动画）。

### 9.7 GTK3/4 + Kvantum + fcitx5

- 全部颜色映射到新 token：背景 `bg_base` / `bg_elevated` / `ink`，文字 `fg_primary` /
  `fg_secondary` / `fg_muted`，强调 `accent` / `accent_bright`，语义 `warn` / `error` / `success` /
  `ochre`，反字 `ink_text` / `ink_text_dim`。不要再出现 Catppuccin Mocha 的 `#1e1e2e` / 蓝紫
  accent / Adwaita 默认蓝。
- 主题目录名可继续叫 `catppuccin-glass`（安装脚本/lightdm 兼容性依赖路径），但内部样式必须按
  Song Modern token 重绘；不要改目录名破坏既有安装链路。
- GTK3：`~/.config/gtk-3.0/gtk.css` 必须保持为空（USER 优先级会压过 eww）；主题走
  `~/.themes/catppuccin-glass/`。
- GTK4：`settings.ini` 保持 `gtk-theme-name = Adwaita` + `gtk-application-prefer-dark-theme = 1`；
  `gtk.css` 覆盖 popover/menu/tooltip/entry 使用新 token；不要设置 `GTK_THEME` 环境变量。
- Kvantum：`kvantum.kvconfig` 必须 INI 格式 `[General]\ntheme=catppuccin-glass`；SVG/配置颜色
  从新 token 重映射（可保留目录/主题名）。
- fcitx5：`song-liuli` 主题 SVG/`theme.conf` 同步新 token（面板玻璃 0.86、圆角 14、
  发丝线 accent 0.55、高亮 accent 14% 等按现有结构映射）；picom 的 fcitx 例外必须保留。
- 字体统一 LXGW WenKai + JetBrains Mono 回退；菜单类控件按 pt/DPI 阶梯保持物理尺寸恒定。

### 9.8 WezTerm / tmux / nvim（终端统一）

- 终端全部收敛到 token 体系（只在 `useI3` 机器生效；他机保持原配置不动）：
  - 背景 `bg_base #131619`，前景 `fg_primary #eae8e1`，次要 `fg_secondary #a4aaa5`，
    弱化 `fg_muted #7e8884`，表面 `ink #232a2f`，抬升 `ink_strong #2e373d`。
  - 强调/选中/链接 `accent #9ec8c0`（hover `accent_bright #b8dcd4`）。
  - ANSI 语义：red = `ochre #a0522d`（不僭朱砂），green = `success #8fbf8f`，
    yellow = `warn #d8a23c`，blue/cyan = `accent` / `ochre` 或天青明暗对（按既有方案映射），
    错误诊断使用 `error #cc6650`。
  - 朱砂 `seal #c8452c` 仅 tmux 当前窗口名（印章语义延续）；wezterm active tab 用 `accent` 天青界引。
- 替换 Tokyo Night / Solarized / rainbow tmux 状态栏：tmux 状态栏背景用透明底（`default`，
  透出 wezterm 背景图与 82% `#131619` 遮罩），只保留前景/印章色：`fg_secondary` 字、`accent` 当前、
  `seal` 当前窗口名，去掉多色段。92b29bc 给 tmux chrome 加的 `bg_base`/`bg_elevated` 实色底
  属于误改，已恢复为透明底。
- nvim 使用自建 token 主题（替换 `tokyonight` 第三方主题）：background/foreground/accent/语义色
  均可溯源到 token；diagnostics Error→`error`、Warn→`warn`、Info/Hint→`accent`。
- 壁纸/背景：只保留克制、低饱和的 curated backdrops（水墨/绢本/纯墨）；不更换交互、键位、
  透明度手感（保留既有 overlay/背景图设置）。

### 9.9 锁屏（立轴）

- 保留既有**立轴（竖幅书画）**构图：右上竖排诗句 + 朱文/白文干支印，左下时辰横匾 + 竖款 + 随形闲章，
  中央偏下解锁环；留白比例、自适应翻色逻辑、字体层级全部沿用。
- **印章颜色用 `ochre #a0522d`**（干支方印与随形闲章均如此），**不得**使用新 `error #cc6650`，
  也不僭用 `seal #c8452c`（朱砂唯一化）；印文 `fg_primary #eae8e1`。
- 兜底底色 `bg_base #131619`（`lock.sh` fallback 的 `i3lock -c` 也须同步）；模糊壁纸为绢面。
- 文字映射：暗底诗句/时辰 `fg_primary`，亮底 `ink_text #111814`；暗底落款 `fg_secondary`，
  亮底 `ink_text_dim #2a3531`。
- 解锁环：常态/验证中 `accent #9ec8c0`（透明层级按既有），退格 `warn #d8a23c`，
  错误 `error #cc6650`；无填充纯线环。
- 静态画面，无动画；`lock-render.py` 的题跋/诗句色彩、`lock.sh` 的缓存与兜底同步更新。
- **锁屏生命周期行为**（与上条并列，不改视觉）：`lock.sh` 在 i3lock 后台化后
  best-effort 调用 `timeout 2 keepawake _lock_enter --pid $$`（失败不影响锁屏），
  EXIT trap 顺序为 stop_esc_blank → `_lock_exit --pid $$` → 恢复 dunst，主路径与
  fallback 均覆盖，`flock` 第二实例不触发钩子；导出 `LOCK_BLANK_SEC`（默认 30，可覆盖）。
  锁屏期 `keepawake` 进入 quiet/defer（`locked=1` 时 `apply_display`/`restore_display`
  no-op、电源栈 defer，X 更改解锁后由 `_lock_exit` 落地），熄屏权独占转移给
  `esc-blank.py` + 纯状态机 `esc_blank_state.LockDisplay`（lit/dark）：ESC 切换熄屏、
  空闲 `LOCK_BLANK_SEC=30` 秒在 `active==1 && screen==1` 时熄屏一次（非无限 watchdog，
  select ≤1s、disabled 时推迟一个周期再查），ESC 去重按 per-device、release 不动状态。
  细节契约见 §10 第 8 条与 `dot_agents/docs/keepawake.md`。

### 9.10 壁纸 / 默认底图

- 默认生成图：纯色 `#131619`（`run_once_after_generate-default-wallpaper.sh` 中 magick/convert 两分支）。
- 用户壁纸只选低饱和、留白大的水墨/绢本/极简 textures；高饱和大图会破坏玻璃层级与对比度目标。

---

## 10. 非协商项 / 约束清单（改动前必读）

1. **eww SCSS 必须纯 ASCII**：任何非 ASCII（中文注释、破折号、`·`）进入 SCSS 会让 grass 注入
   `@charset "UTF-8"`，GTK3 丢弃整个样式表（bar 裸奔）。提交前必须跑：
   `grep -rPn '[^\x00-\x7F]' dot_config/eww/ --include='*.scss*'` → 无输出。
   中文字形只允许出现在 `.yuck` 与脚本中。
2. **禁止直接编辑渲染后的 `~/.config/eww`**：所有改动改 chezmoi 源（`dot_config/eww/...`），
   再定点 `chezmoi apply`（目标子树），然后 `eww reload`；不要做全量 `chezmoi apply` 以免触碰无关冲突。
3. **eww `onclick` 200ms SIGKILL 规则**：eww 0.5 在 click handler 超时 200ms 时 SIGKILL 子进程。
   所有 click 处理必须立即 detach（`setsid nohup ... &` / `open-popup.sh` 意图队列 + 单 worker），
   绝不在 handler 内同步跑慢操作（`eww`、`xdotool`、`pactl`、网络请求等）。
4. **`open-popup.sh` 的 `POPUPS` 列表**是唯一合法弹层名单：
   `profile-card network-popup control-center audio-popup bluetooth-popup calendar-popup
   notification-popup updates-popup power-popup storage-popup`。
   新弹层必须注册进该列表并走既有 flock 意图队列/单 worker 协议，不得绕过或复制第二套状态机；
   子进程注意关闭继承的锁 fd（`9>&-`/`8>&-`），外部调用必须 `timeout` 包裹。
5. **picom 窗口名排除必须与 eww window 名一致**：`Eww - bar`、`Eww - popup-scrim`、`Eww - rec-frame`、
   `Notification` 等；重命名或新增 eww window 必须同步更新 `picom.conf.tmpl` 的
   shadow/blur/rounded-corners exclude 与 opacity-rule，否则会出现阴影黑板/模糊泄漏。
6. **rofi 行协议**：每行 `文本\0info\x1f<payload>\0icon\x1f<icon>\n`——**info 必须排在 icon 前**
   （否则该版 rofi 丢掉 info，`ROFI_INFO` 为空）；label 文案保持既有精确契约（如
   `✓ 常亮（不锁屏 · 不熄屏 · 不睡眠）`、`演示模式`、`常亮 30 分钟` 等），不改文案/不换 payload 格式
   除非同步改消费脚本。rasi 的 `rgba()` 不能从 hex 生成 alpha，`palette.rasi.tmpl` 里手维护
   `glass-*` 字面量必须与 token 同步并保留注释。
7. **ewwstate 协议**：collector 异步采集写 `$XDG_RUNTIME_DIR/ewwstate/<topic>`；eww 侧只通过
   `ewwstate get <topic> [fallback]` / `ewwstate listen <topic>` 读取（cat 瞬时，不阻塞，不靠
   `defpoll` 跑重脚本）。topic 名 == eww 变量名；值 == 旧脚本字符串；fallback 含括号/`$`/空格时
   必须单引号（如 `'(box)'`）；collector 不得阻塞、不得让子进程继承锁 fd；不直接编辑生成的 pyc。
8. **keepawake 状态契约**：唯一状态文件 `${XDG_RUNTIME_DIR:-/run/user/$UID}/keepawake/state`
   （`key=value`，原子写 + `flock`，0600），字段 `active/gen/preset/deadline/screen/sleep/lid/
   holder_pid/since/reason/locked/lock_pid`；尾部 `locked=1|0`、`lock_pid=<pid>` 为**内部**
   锁屏生命周期字段（append、默认 0、旧文件缺字段默认 0；不进 `status --json`/eww topic，
   人读 `status` 可见；`locked` 变化不 bump `gen`、不重启持有者，`activate`/`do_off`/`set`/
   `extend` 均保留）：`locked=1` 表示 i3lock 在场、显示链路 quiet/defer，X 更改延迟到解锁由
   内部命令 `keepawake _lock_exit --pid <lock.sh pid>` 按当前 `active/screen` 一次性落地；
   锁屏期 `idle-lock`/`dpms-auto` 的 `handle_transition` defer（不 apply、不更新 `applied_sig`、
   不碰 xset/xidlehook，idle-lock 不 respawn xidlehook），启动时已锁则跳过首次 apply、
   `applied_sig=""`，解锁 USR1 后正常 apply。CLI `keepawake status --json` 是 UI 数据源；`preset` 仅
   `full|noscreen|lockonly`；bar 图标纯字形无文字、倒计时只在 rofi 菜单；`lid` 已无效（合盖由
   lid-watchdog 强制挂起，常亮不得否决合盖）；不要在别处另存第二份状态。
9. **锁屏 flock / socket 协议**：`$XDG_RUNTIME_DIR/i3-lock.$UID.lock` 上 `flock -n` 保证单实例；
   渲染 daemon 通过 `~/.cache/lockscreen/sock` 接受 `L\n` 返回 `ok`，缓存图
   `~/.cache/lockscreen/_compose.jpg`；socket 等待超时保持 8s（不要加长，隐私回归），
   失败时回落到同步渲染/纯 `i3lock`；不要改动协议或绕过 flock。
10. **状态分隔符文本契约**：bar 分组分隔符统一为 U+00B7 `·`（`.bar-sep`），只在语义大分组之间出现
    （当前右端两处），不用 `|`、不堆点；模块文字/标签/时钟格式（如十二时辰 `辰时 · 08:08`）保持既有
    契约精确不变，改文案需同步脚本/测试。
11. **文档同步**：任何行为/令牌/几何/协议改动必须同步更新本文件与相关 `docs/design/*.md`；
    设计规范以本文件为权威，旧文档需要补链时统一在 docs pass 处理，不在实现改动里顺手重写无关文档。

---

## 11. 实施顺序与验证门禁（摘要）

**实施顺序**（每步独立可回滚，互不越界）：

1. **令牌根**：更新 `.chezmoi.yaml.tmpl` `data.colors`（16 tokens）；备份
   `~/.config/chezmoi/chezmoi.yaml` 后 `chezmoi init` 重新烘焙；验证 `chezmoi data` 与模板解析。
2. **eww**：`styles/colors.scss.tmpl` 新 token；`base.scss.tmpl` 玻璃/发丝线/圆角阶梯；
   `bar.scss`/`tray-menu`/各 popup、`osd`；尺寸从 `.chezmoitemplates/eww-sizes` + `scale` 求值。
3. **rofi / dunst / picom**：`palette.rasi.tmpl` + 各 active 模式共享壳 + 清理死主题；
   `dunstrc.tmpl` 玻璃/位置/urgency；`picom.conf.tmpl` blur 8 / radius 14 / shadow / 排除清单（bar 不再排除 blur）。
4. **GTK3/4 + Kvantum + fcitx5**：主题文件与 SVG/配置映射新 token（目录名保持兼容）。
5. **i3 + 终端**：`i3/config.tmpl` gaps 12 / 边框色 / 保留键位；WezTerm/tmux/nvim 令牌化。
6. **锁屏 + 壁纸**：`lock-render.py.tmpl`、`lock.sh.tmpl`（ochre 印章、fallback `#131619`）；
   wallpaper 脚本已同步 `#131619`。

**验证门禁**：

- 令牌：`chezmoi data --format json | jq .colors` 含全部 16 值；`chezmoi execute-template`
  抽查 `bg_base`/`accent`/`seal`/`ochre`/`error` 输出正确。
- 静态：`grep -rPn '[^\x00-\x7F]' dot_config/eww --include='*.scss*'` 无输出；
  `chezmoi diff` 仅含预期文件；rofi rasi 无旧 Catppuccin 色残留；无硬编码旧 hex（搜索 `#1a1a1e`、
  `#21212a`、`#2e2e36`、`#e8e6df`、`#9a9a92`、`#a0522d` 作为 error、`#cba6f7` 等）。
- eww：`chezmoi apply` 定点后 `eww reload`；`eww logs` 无 CSS 解析错误；打开每个 popup 验证布局、
  玻璃层级、圆角、行高；点两次 `open-popup.sh` 验证开关/切换无卡死；确认 `popup_open` 状态同步。
- 视觉（截图 `import -window root` + 像素采样）：bar 为 `#131619` 玻璃 0.76（启用 picom blur，blur-strength 8），popup 0.86/radius 14；
  全屏 `#c8452c` 只出现在 bar 当前 workspace 印章（以及锁屏外 tmux 当前窗口名）；新 error 红
  `#cc6650` 只用于错误/危险态。
- rofi：launcher / clipboard / powermenu / keepawake / keyhint 至少各渲染一次；确认选中态、
  发丝线、圆角、行高一致；`ROFI_INFO` 在 info-before-icon 协议下非空；行文案未漂移。
- dunst：发普通/低/紧急通知各一，检查位置 (16,70)、宽度、玻璃、左侧 accent/error 条纹与层级。
- picom：重启后无报错；检查窗口圆角 14、阴影、窗口动画（范围见 `motion-system.md`）、全屏视频仍 100% 不透明、bar/scrim 无
  独立阴影泄漏（bar 吃到背景模糊）、rofi 圆角未被二次裁切、fcitx 候选窗仍模糊。
- 锁屏：运行 `greeter`/锁屏预览或 `lock-render.py` 渲染，确认立轴构图、印章为 ochre `#a0522d`
  （不是 `#cc6650`/`#c8452c`）、fallback 底色 `#131619`、环状态色正确。
- 终端：WezTerm/tmux/nvim 截图/取色确认无 Tokyo Night/Solarized 残留；tmux 状态栏无 rainbow；
  ANSI red 为 ochre；`seal` 只在 tmux 当前窗口名。
- 回归：i3 全部键位可用、keepawake 菜单/状态读写正常、open-popup 单 worker 正常、锁屏单实例
  flock 与 socket 协议正常。
