# rofi / desktop GUI 隔离验证手册

在 agent 会话里验证 rofi / X11 UI 时，**绝不**在真实 `DISPLAY=:0`、真实剪贴板、
真实 greenclip 历史或真实 `~/.cache/thumbnails` 上做探索性测试。真实桌面上还有
greenclip daemon、其它 agent/用户活动，可能互相污染；且 `greenclip` 忽略
`XDG_CONFIG_HOME`，必须隔离 `HOME`。

## 1. 环境隔离清单

- 使用私有 Xvfb：`Xvfb :93 -screen 0 2560x1600x24 -crtcs 1@2560x1600 -nolisten tcp -noreset`
  - `-noreset` 必需，否则最后一个客户端断开后 X server 重置，`xrdb -merge` 设置的
    `Xft.dpi` 会丢失（即使 rofi 本身主要用 `/tmp/rofi-dpi.rasi` token，也保持一致）。
  - `-crtcs 1@WxH` 让 RandR monitor 几何与 screen 一致（`%`/`calc()` 依赖 active
    monitor 宽）。
- 临时根目录：如 `/tmp/clip-opt-verify/`
  - `HOME=$TMP/home`（`.config/rofi` 可只读 symlink 到真实 `~/.config/rofi`，
    但新建 `greenclip.toml` 指向临时 `history_file` + `image_cache_directory`）
  - `XDG_RUNTIME_DIR=$TMP/run`、`XDG_CACHE_HOME=$TMP/cache`、`XDG_CONFIG_HOME=$TMP/cfg`
  - 复制真实 `~/.cache/greenclip.history` 和图片缓存到临时目录，或使用合成测试数据
  - 所有可能碰 X 的命令都显式 `DISPLAY=:93`（rofi / greenclip / xclip / xdotool / import）
- 不改真实 `/tmp/rofi-dpi.rasi` 做 DPI 档位测试：复制 hook 到 `/tmp` 并把输出路径
  改成临时文件；或仅读取/写临时 token 文件，通过 `ROFI_DPI_FILE` 传给 renderer。
- 不执行会匹配自身命令行的 `pkill -f`；按保存的 PID 或进程 env 中的
  `DISPLAY=:9x` / 临时 `HOME` 清理。
- 真实 `~/.cache/greenclip.history` 可能被 `:0` 上其它活动并发修改，不能用固定
  md5 作为“测试未触碰”的唯一证据；改为检查自己启动的进程 env 与测试输入输出。

## 2. 验证 rofi 预览与宽度

### 1:1 像素验证（preview-cmd）
- 用测试 preview-cmd 输出一张不透明纯色/图案 PNG，尺寸等于 token
  `rofi-clip-content-w × content-h`。
- 启动私有 Xvfb rofi（`-pid /tmp/...`），截图：`import -display :93 -window root out.png`。
- 用 PIL 找预览内容区 ROI，与探针 PNG 合成到 `@glass-card` 背景上做逐像素对比：
  - 通过标准：除圆角遮罩像素外 **0 像素差异**；整框 ≥99.8% within ±1，diff 仅在
    四个角（`radius-md` 区域）。
- 用真实 renderer 时，同样断言：
  - cache PNG 尺寸 == key 的 W×H；
  - key 包含 `v3-<sig>-<W>x<H>-<md5(raw)>`；
  - 初始打开 200 行只生成被选中行的 1 个预览（不是每行都生成）；
  - 二次打开 cache mtime 不变（复用）；预览区截图 diff ~0。
- 清晰度：对同一 ROI 计算灰度中心差分梯度均值/p99，对比旧截图或基线；应显著提升
  （本次参考：均值 +61%、p99 +74%）。同时检查中文、长文本（无自动 `-`、footer
  `已截断 · 共 N 字符`、`…`）、空占位符居中（bbox 中心 Δ≤1px）、图片 1:1 fit。

### 宽度矩阵
- 对每个 monitor `{1920x1080, 2560x1440, 2560x1600, 3840x2160}` × DPI
  `{96,120,144,168,192,216}`：
  - 用 hook 生成对应 DPI 的 token 文件；用临时主题副本（只改 token import 路径，
    保留布局规则）和 dummy modi 启动 rofi。
  - 从 root 截图测 window/list/preview bbox：
    - `window_w == min(int(monitor_w * 0.68), 60*em)`（em 由 token 表给出）
    - preview outer width == token `rofi-clip-preview-w`
    - preview/body height == token `rofi-clip-content-h + 2`
    - 所有 cell 水平 fit（`x>=0 && x+w<=monitor_w`）
  - 已知既有例外：1920x1080@192/216 纵向超出（>1080）是 10 行 + DPI 缩放的既有
    问题，宽度改动不负责；记录但不作为新失败。
- 参考 168 值：window 1740×973、list 1096、preview 549×811 内容区（卡片 551×813）。

### 功能回归
- 合成/临时历史：200 行含文本/多行 NBSP/超长 130000/空/图片/缺失图片。
- 验证列表输出：200 行、每行 1 个 NUL、header keep-selection/keep-filter、info
  递增、icon `thumbnail://v3-...-<W>x<H>-<md5>`、display ≤111 字符。
- 校验复制（在 Xvfb `:93` 的 xclip 上，不碰真实剪贴板）：
  - 小文本/图片/长文本（xclip 分支）分别与预期字节一致；图片 compare cache 文件；
  - 筛选后进入仍按 `ROFI_INFO` 选中正确原始行；
  - Shift+Delete：rofi 仍存活、筛选/选中不变、剪贴板不变；Esc 关闭。
- 检查无 `preview-error.log`；无临时 `.preview.*` 残留；进程全部清理。

## 3. 清理

- 保存启动的 PID：Xvfb、rofi、测试用 xclip/greenclip；结束前按 PID kill。
- 额外检查 `pgrep -af 'Xvfb :93|rofi -pid /tmp|clipboard.py --preview'`，确认没有
  自己遗留的进程；不要误杀真实 `:0` 的 `greenclip daemon`、`xclip` 或其它 Xvfb。
- 删除临时目录前确认报告/截图已保存；不要触碰真实配置、缩略图缓存与历史文件。
