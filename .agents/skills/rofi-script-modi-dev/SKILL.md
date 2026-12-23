---
name: rofi-script-modi-dev
description: Use when modifying/testing/debugging rofi script modi, rofi theme layouts, preview-cmd/icon-current-entry previews, or HiDPI sizing tokens (clipboard picker, launcher, powermenu, keepawake). Covers rofi 2.1.2 protocol quirks, exact 1:1 preview rendering, displayctl token contracts, and isolated Xvfb verification.
---

# rofi script modi / theme 开发

## 何时使用

- 修改 `dot_config/rofi/**`（`clipboard.rasi.tmpl`、`powermenu`、`keepawake`、
  `launcher*` 或 `scripts/*.sh`）。
- 给 rofi 做侧栏/预览/多行布局、接 `preview-cmd` / `thumbnail://` /
  `icon-current-entry`，或排查 rofi 文字模糊、尺寸不对、高 DPI 问题。
- 修改 `dot_config/display/post-switch.d/executable_20-rofi-dpi`（rofi 尺寸 token）。

## 文件地图

| 文件 | 作用 |
|---|---|
| `dot_config/rofi/clipboard.rasi.tmpl` | 双栏布局：窗口宽 `calc(68% min 60em)`；body 横排 listview + preview；`preview-cmd` |
| `dot_config/rofi/scripts/executable_clipboard.sh` | wrapper（exec python helper） |
| `dot_config/rofi/scripts/executable_clipboard.py.tmpl` | 列表 modi + `--preview` 渲染器（模板颜色） |
| `dot_config/display/post-switch.d/executable_20-rofi-dpi` | 生成 `/tmp/rofi-dpi.rasi`；含 4 个 `rofi-clip-*` 几何 token |
| `dot_agents/docs/clipboard-picker.md` | 本功能完整架构/契约/踩坑/运行手册 |
| `.agents/skills/rofi-script-modi-dev/verification.md` | 隔离 Xvfb 验证流程（宽度矩阵、1:1 像素、回归） |

## 核心契约（rofi 2.1.2）

- **script modi 行协议**：`<display>\0info\x1f<idx>\x1ficon\x1f<thumbnail://...>\n`
  - `\0` 只在文本之后出现一次；多个字段键值对之间**只用 `\x1f`**，多插 `\0`
    会静默丢字段（老 clipboard 脚本就是 `info\0icon` 丢 icon/info 顺序坑）。
  - `ROFI_INFO` 用来传行号；行文本截断到约 110 字符，避免超长条目每帧 Pango 烧 CPU。
  - `ROFI_RETV`: 0=首次列表；1=接受；2=自定义输入；3=条目删除（Shift+Delete）；
    10+=custom key。
  - `keep-selection` / `keep-filter` header 在 rofi 2.1.2 是**上一轮输出**解析出的
    标志在这一轮 reload 时生效：每次列表输出都要带；`ROFI_RETV=3` 需要重发行并
    带这两个 header 才能保持筛选/选中。greenclip 不支持单条删除，所以 `retv=3`
    不复制、仅刷新保持。
- **主题布局**：自定义 box 名可用 `children: [listview, preview]` 搭建任意结构；
  `preview-cmd` 可以写在 rasi 的 `configuration {}` 中；`element { children:
  [element-text]; }` 隐藏行图标，否则每行都会触发小尺寸预览生成。
- **预览 1:1 清晰渲染**：
  - rofi `preview-cmd {input} {output} {size}` 的 `{size}` 是缩略图 bucket
    （128/256/512/1024），不是控件像素尺寸；`thumbnail://` 还常被 icon fetcher
    按方框缩放一次、`icon_draw` 再缩放一次 → 模糊。
  - 给定 `icon-current-entry { expand: true; squared: false; size: <token>; }`，
    renderer 输出 PNG 的像素尺寸**等于控件内容区 W×H**，key 里携带目标
    `v3-<sig>-<W>x<H>-<md5>`，rofi 即按 1:1 绘制（实测非圆角区域 100% 像素一致）。
  - 文本用 PangoCairo 并显式设置字体选项 `GRAY + SLIGHT + HINT_METRICS_ON`；
    `Pango.WrapMode.WORD_CHAR` + `attr_insert_hyphens_new(False)` 避免长词自动
    加 `-`；图片 `GdkPixbuf.scale_simple(dw, dh, HYPER)` 直接到目标尺寸绘制，
    不要经过大中间画布。
  - 占位文案（空/缺图/缺失 key）用 Pango ink extents 单次居中；不要把 Pango
    CENTER 与手动 `(W-w)/2` 叠加。
  - 渲染异常应写 error log + 原子 fallback PNG，不能 crash rofi。
- **宽度 / DPI**：
  - rofi 不读 `Xft.dpi`；所有尺寸来自 `/tmp/rofi-dpi.rasi`（由 displayctl hook
    写入，`rofi-font` 字号 token 也由该 hook 按 DPI 生成）。`em` ≈ `round(1.6*font_pt)`。
  - `%` 相对 active monitor 全宽（默认取鼠标所在 monitor，`-m -5`）；`calc()/min`
    可用。`calc(68% min 60em)` 是分辨率无关的宽度上限，避免 4K 外接屏列表过宽。
  - `box` 不支持 `height` 属性：预览卡片高度由 10 行 `fixed-height: true` 的列表
    撑起；精确内容高度需在 hook 按 `list_h` 公式计算并用同一个 token 提供给
    `icon-current-entry.size` / renderer key。
  - 任何几何（lines/padding/spacing/preview width/border）改动：**同步改
    `executable_20-rofi-dpi` 公式 + 主题 token 引用 + renderer**，并重新生成
    `/tmp/rofi-dpi.rasi`；否则 1:1 像素尺寸失配。
  - 不改既有 20 个 rofi-dpi token 的值（`scripts/tests` 的 scale 门禁会校验）；
    新增 token 可以。

## 重载 / 常用命令

```bash
# 1) 改完 chezmoi 源文件先 apply（仅相关目标即可）
chezmoi apply ~/.config/display/post-switch.d/20-rofi-dpi \
              ~/.config/rofi/clipboard.rasi ~/.config/rofi/scripts/clipboard.py

# 2) 手动重生成 /tmp/rofi-dpi.rasi（当前 DPI；平时由 displayctl 切换 profile 触发）
DISPLAYCTL_DPI=168 ~/.config/display/post-switch.d/20-rofi-dpi
grep 'rofi-clip' /tmp/rofi-dpi.rasi

# 3) 校验主题解析
rofi -dump-theme -theme ~/.config/rofi/clipboard.rasi | head

# 4) 直接渲染单个预览（不走 rofi）
ROFI_DPI_FILE=/tmp/rofi-dpi.rasi ~/.config/rofi/scripts/clipboard.sh \
  --preview '<key>' /tmp/preview.png 1024
```

## 改动规则

- 共享的 `rofi-dpi` token 契约 + 主题 + renderer 必须由**同一个 owner**一起改，
  避免公式与主题尺寸漂移。
- 先读 `dot_agents/docs/clipboard-picker.md` 再改 clipboard；其它模式同理，先看
  对应 `dot_agents/docs/*.md` 及现有 rasi。
- 验证必须在隔离环境进行，详见 [verification.md](verification.md)。不要在真实
  `DISPLAY=:0` 上试剪贴板/复制/键盘；不要用真实剪贴板或历史做实验。

## 详细指南

- 完整功能架构、token 表、缓存 key、踩坑与命令 → `dot_agents/docs/clipboard-picker.md`
- 隔离 Xvfb 验证、宽度矩阵、1:1 像素/清晰度检查、清理规范 → [verification.md](verification.md)
