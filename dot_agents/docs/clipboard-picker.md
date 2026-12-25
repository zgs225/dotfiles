# Clipboard Picker — rofi 双栏 + 高清 1:1 预览

`$mod+Shift+v` 打开的剪贴板面板：左侧单行历史列表（greenclip），右侧选中项的
内容预览卡片（与列表等高），支持文本/图片、长文本截断、搜索、回车复制、图片
预览；外接 4K 显示器不再过宽，预览按目标设备像素 1:1 渲染，无 rofi 二次缩放。

## 一句话架构

```
$mod+Shift+v（i3）
  └─ rofi -modi 剪贴板:~/.config/rofi/scripts/clipboard.sh -theme ~/.config/rofi/clipboard.rasi
       ├─ clipboard.sh ─exec─▶ /usr/bin/python3 clipboard.py
       │    ├─ 列表模式（ROFI_RETV=0/3）:
       │    │    greenclip print ─▶ snapshot ─▶ rows:
       │    │    <display>\0info\x1f<idx>\x1ficon\x1fthumbnail://v3-<sig>-<W>x<H>-<md5>
       │    └─ 接受（ROFI_RETV=1）:
       │         snapshot[idx] ─▶ greenclip print <line>（或 xclip 超长回退）
       └─ preview-cmd（rofi 选中行触发）:
            clipboard.py --preview <key> <output> <size>
              ─▶ PNG 精确 W×H ─▶ ~/.cache/thumbnails/<bucket>/<md5(key)>.png
              ─▶ icon-current-entry 原尺寸显示（1:1）
```

预览由 rofi 的 `preview-cmd` + `thumbnail://` 条目图标 + 主题里的
`icon-current-entry` 组合实现；`element { children: [element-text]; }`
隐藏行内图标，保证只有选中的行触发预览生成。

## 文件与目标

| 源（chezmoi repo） | 目标 / 用途 |
|---|---|
| `dot_config/rofi/scripts/executable_clipboard.sh` | `~/.config/rofi/scripts/clipboard.sh` — 入口 wrapper，`exec /usr/bin/python3 clipboard.py "$@"` |
| `dot_config/rofi/scripts/executable_clipboard.py.tmpl` | `~/.config/rofi/scripts/clipboard.py` — 列表 modi + 预览渲染器（模板注入 `.colors`） |
| `dot_config/rofi/clipboard.rasi.tmpl` | `~/.config/rofi/clipboard.rasi` — 两栏主题、`preview-cmd`、宽度上限 |
| `dot_config/display/post-switch.d/executable_20-rofi-dpi` | `~/.config/display/post-switch.d/20-rofi-dpi` — 写 `/tmp/rofi-dpi.rasi`；含剪贴板预览几何 token |
| `.agents/skills/rofi-script-modi-dev/` | rofi modi/主题/HiDPI 开发 skill（含隔离验证 reference） |

`clipboard.rasi` 只 import `~/.config/rofi/config.rasi`，继承 Song 主题 shell +
palette + `/tmp/rofi-dpi.rasi`；颜色全部来自模板 `.colors`/rasi token，不硬编码 hex。

## 布局与几何 token 契约

主题关键布局：

```rasi
window { width: calc(68% min 60em); }
mainbox { children: [inputbar, body]; }
body { orientation: horizontal; spacing: @space-12; children: [listview, preview]; }
preview { width: @rofi-clip-preview-w; padding: 0px; border: @rofi-border; /* ... */ }
icon-current-entry { expand: true; squared: false; size: @rofi-clip-icon-size; }
listview { lines: 10; fixed-height: true; }
element { children: [element-text]; }
```

- `calc(68% min 60em)`：宽度随 active monitor 取 68%，但上限 60em。rofi 2.1.2
  支持 `calc()/min`；`%` 相对于 active monitor 全宽（默认 `-m -5` 为鼠标所在显示器，
  不是 EWMH workarea）；`em` 是 rofi Pango 行高，约 `round(1.6 * font_pt)`（168 DPI
  下 1em=29px）。因此 3840×2160@168 时窗口被限定为 1740px（≈2560 屏的当前宽度），
  列表 1096px，不会膨胀到 2611px。
- **几何 token 单一来源**在 `20-rofi-dpi` hook，按 DPI 计算并写入 `/tmp/rofi-dpi.rasi`：
  - `rofi-clip-preview-w`：预览卡片外宽，`19 * em`
  - `rofi-clip-content-w`：卡片内容宽，`preview_w - 2*1px`
  - `rofi-clip-content-h`：卡片内容高，`list_h - 2*1px`
  - `rofi-clip-icon-size`：`max(content_w, content_h)`，`icon-current-entry.size`
  - `list_h = 10 * (2*el_v + 2*1 + em) + 9*el_sp`（`el_v=r(22)`, `el_sp=r(7)`，
    1px 是 `@rofi-border`）
- 各 DPI 档位（96/120/144/168/192/216）的精确内容尺寸：
  `302×474 / 397×593 / 454×692 / 549×811 / 644×930 / 701×1029`；
  168 DPI 下 `preview-w=551, content=549×811, icon=811`。
- 改动 `listview lines`、元素 padding/spacing、preview 宽度或 border 时，必须同步
  更新 hook 公式并重新生成 `/tmp/rofi-dpi.rasi`（命令见下）；否则 1:1 渲染会失配。
- 既有 20 个 rofi-dpi token 必须保持不变（`scripts/tests` 的 scale 门禁对它们敏感）；
  新增的 4 个 token 是有意扩展。

## 列表模式细节（rofi script modi）

- 每行协议：`<display>\0info\x1f<idx>\x1ficon\x1f<thumbnail://...>\n`
  - 文本行只在一个 `\0` 之后接字段；字段键值对之间**只用 `\x1f`**，绝对不要再插
    `\0`，否则后续字段被静默丢弃（老脚本 `info\0icon` 的 bug）。
  - `<idx>` 是 1-based 快照行号；选中时通过 `ROFI_INFO` 回查快照，避免把长文本放
    argv/环境变量。
  - `keep-selection` / `keep-filter` header 必须**每次列表输出**都带：rofi 2.1.2
    在调用脚本前就快照了上一轮解析出的 flags，下一轮才应用。`ROFI_RETV=3`
    （Shift+Delete）greenclip 无单条删除能力，因此不复制、重新输出行并保持筛选/选中。
- 列表文本截断到 110 字符（`…`）以防超长条目每帧 Pango 排版烧 CPU；U+00A0 在列表
  显示为空格，控件字符归一为空格；空条目显示 `（空）`。
- greenclip 输出按新到旧、每行一条；换行/回车在 `greenclip print` 中被替换为
  U+00A0。图片行是 `image/png  <hash>`（appName 为空时两个空格）、`image/jpeg`、
  `image/bmp`；图片文件在 `~/.config/greenclip.toml` 的 `image_cache_directory`
  下，扩展名 `.png` / `.jpeg` / `.bmp`。列表显示为 `图片 <mime>  <hash>`。
- 接受复制：
  - 文本/图片行且字节数 ≤ 100000：`greenclip print <line>`（图片行同样可还原）。
  - 文本 > 100000 字节（超出 argv 限制）：把原始字节中的 `b"\xc2\xa0"` 一次性
    替换为 `b"\n"` 后经 stdin 交给 `xclip -selection clipboard -i`。**不要用
    bash `tr '\302\240' '\n'`**（按字节映射会把换行翻倍）。
- 快照在 `$XDG_RUNTIME_DIR/rofi-clipboard/snapshot`（fallback `/tmp/rofi-clipboard`），
  目录 0700 / 文件 0600，原子写；接受时若快照缺失则回退重新 `greenclip print`。

## 预览模式与 1:1 清晰渲染

- 为什么不能直接画 1024 高：rofi `preview-cmd` 的 `{size}` 是缩略图 bucket
  （128/256/512/1024），不是控件尺寸；`thumbnail://` 图标会被 rofi：
  1. `rofi_icon_fetcher` 缩进 `icon_size × icon_size` 方框（GDK 缩放一次），
  2. `icon_draw` 再按控件内容区缩放一次（且等比居中可能 letterbox）。
  实测旧版 717×1024 PNG → 365×522 → 1.504× 放大到 549×785，文字 hinting 被毁。
- 现方案：list 模式从 `/tmp/rofi-dpi.rasi` 读 `rofi-clip-content-w/h`（可用
  `ROFI_DPI_FILE` 覆盖测试），key 写为
  `thumbnail://v3-<sig8>-<W>x<H>-<md5(raw)>`；渲染器解析 key 的 W×H，直接创建
  精确 W×H 画布（忽略 `{size}` bucket），rofi 不再缩放（除卡片圆角遮罩）。
- `sig8` 包含颜色、版本、aspect、字体/图片模式与 W×H；颜色/尺寸/版本变化自动
  使缓存失效。旧 `v2` key 的缩略图会变成孤儿文件，可留可清。
- 文本：`pad_x=0.075W, pad_y=0.06H`，`font_px=max(10, round(0.046W))`，PangoCairo
  **显式**设置 `GRAY + SLIGHT + HINT_METRICS_ON`（无 RGB subpixel 边缘）；
  `Pango.WrapMode.WORD_CHAR` + `attr_insert_hyphens_new(False)`（避免长无空格
  字符串自动加连字符）；保留 4000 字符预览上限、二分截断 + `…` + 右下角
  `已截断 · 共 N 字符` footer。占位文案（空/图片缺失/预览不可用）用 ink extents
  单次居中（不能再叠加 Pango CENTER + 手动偏移）。168 DPI 下文字墨迹线高 24px，
  与左侧原生列表文字一致。
- 图片：`GdkPixbuf` 源图直接 `scale_simple(dw, dh, HYPER)` 到 padded fit 尺寸
  （BILINEAR 仅在 HYPER 不存在时回退），在 rounded-rect clip 内 1:1 绘制；不再
  经过大画布二次缩放。缺图/未知 key 渲染居中占位文案。
- 错误处理：异常写 `rofi-clipboard/preview-error.log` 并原子写 fallback PNG；输出
  PNG 原子写（同目录 temp + replace），不产生半成品文件；无 `preview-error.log`
  视为正常。
- 缺 token / 非法 token 的兼容回退：key 去掉 W×H（`v3-<sig>-<md5>`），渲染器按
  legacy 尺寸 `H={size}, W=round(0.70H)` 工作，不崩溃。

## 常用命令

```bash
# 打开面板（热键等价）
rofi -modi "剪贴板:$HOME/.config/rofi/scripts/clipboard.sh" \
     -show 剪贴板 -theme ~/.config/rofi/clipboard.rasi

# 主题/脚本/hook 改动后应用（源在 ~/.local/share/chezmoi）
chezmoi apply ~/.config/display/post-switch.d/20-rofi-dpi \
              ~/.config/rofi/clipboard.rasi ~/.config/rofi/scripts/clipboard.py

# 重新生成当前 DPI 的 /tmp/rofi-dpi.rasi（hook 平时由 displayctl profile 切换触发）
DISPLAYCTL_DPI=168 ~/.config/display/post-switch.d/20-rofi-dpi
# 确认新增 token（168 下应为 551/549/811/811）
grep 'rofi-clip' /tmp/rofi-dpi.rasi

# 直接渲染一个预览（key 从 rofi 列表输出或缓存文件名反查；输出尺寸应为 W×H）
mkdir -p /tmp/clip-preview-test
ROFI_DPI_FILE=/tmp/rofi-dpi.rasi \
  ~/.config/rofi/scripts/clipboard.sh --preview '<key>' /tmp/clip-preview-test/out.png 1024

# 预览缓存（真实缓存；按 DPI/尺寸 key 分文件）
ls -lt ~/.cache/thumbnails/xx-large/ ~/.cache/thumbnails/x-large/ 2>/dev/null | head
ls -lt "${XDG_RUNTIME_DIR:-/tmp}/rofi-clipboard/"  # snapshot + 可选 preview-error.log
```

## 踩坑清单

- rofi 2.1.2 的 script modi 字段分隔符只能是 `\x1f`（见上）；`ROFI_INFO`/`icon`
  顺序不再是问题，但单个 `\0` 必须恰好在文本之后、字段之前。
- `keep-selection`/`keep-filter` 是“上一轮输出”生效，两处输出都要带。
- rofi 不读取 `Xft.dpi` 做布局/字体缩放；一切看 `/tmp/rofi-dpi.rasi` token。
- `preview-cmd {size}` 不是显示尺寸；`icon-current-entry` 必须 `expand: true;
  squared: false` 且 `size` 使用几何 token，否则二次缩放模糊/letterbox。
- `element` 不隐藏 `element-icon` 时，rofi 会给每一行小尺寸触发 preview-cmd，
  一次打开生成一整屏预览；必须 `element { children: [element-text]; }`。
- greenclip 的 X11 读取遇到 INCR 增量传输会直接丢弃（`xclip` 在 payload
  > 1,048,575 B 时触发），因此大图/大文本会静默缺失；改 `max_selection_size_bytes`
  无效（0 已无限制，拦截发生在配置检查之前）。`~/.config/i3/scripts/screenshot.sh`
  会在写剪贴板前对 >1 MB 的截图做 pngquant 压缩（80-100 → 70-95 → JPEG
  q90/80/70），磁盘原图仍无损保留。
- greenclip 忽略 `XDG_CONFIG_HOME`，测试隔离要设 `HOME`（见 skill verification）。
- 真实桌面/剪贴板不要在探索阶段碰：用私有 Xvfb + 隔离 HOME/XDG + 临时 greenclip
  数据；详见 `.agents/skills/rofi-script-modi-dev/verification.md`。

## 验证

独立验证（私有 Xvfb，隔离环境）覆盖：宽度矩阵 24/24（4 分辨率 × 6 DPI）、
1:1 像素校验（非圆角区域 100% 一致，整框 ≥99.9% within ±1）、清晰度提升
（p99 梯度 +74%、均值 +61%）、占位符居中、长文本截断/no hyphen、图片 1:1 fit、
DPI 96/216 与 legacy 回退、缓存复用、复制/Shift+Delete/筛选/Esc 回归。
验证脚本/记录模板见 `.agents/skills/rofi-script-modi-dev/verification.md`。
