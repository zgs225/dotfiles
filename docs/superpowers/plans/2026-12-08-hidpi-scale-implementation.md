# HiDPI 尺度系统 · Implementation Plan（待审核）

> **For agentic workers:** 按 Phase 顺序执行，每个 Phase 由**一个 subagent 独占**其文件集合。
> 完成后回到父会话验收（父会话是唯一执行 `chezmoi apply` / `git commit` 的角色）。
> 设计依据见 `docs/design/2026-12-08-hidpi-scale-system.md`（含调研出处）。

**Goal:** 消除应用启动时硬编码的 SCALE / DPI 常量，改为由一个可计算出 96/120/144/168/192/216
六档的单一尺度模型驱动，使同一套 chezmoi 配置在 1080p / 1440p / 2560x1600 / 4K / 超宽 / 电视上
都得到正确 UI 尺寸；并让 displayctl 的 DPI 决策从"分辨率宽度分档"升级为"PPI + 策略"。

**Architecture:** displayctl 仍是会话 DPI 的唯一所有者（写 `Xft.dpi` / `Xcursor.size` / `DISPLAYCTL_*`）。
chezmoi 新增 `.chezmoitemplates/scale` 作为**唯一求值点**（每次 render 求值，不用 `data:` 因为它在
`chezmoi init` 时被烘焙）、输出 `{dpi, scale, rel, asset, cursor, env}`；所有静态 px 消费方用
`base × rel` 烘焙（`base` 取**今日 168 下的字面值**，故 168 零回归）；数值型环境变量只进 per-app
wrapper（会话内只放惰性变量）；热插拔路径由 `post-switch.d` hook 写 `runtime.env`，不调 chezmoi。

**Tech Stack:** chezmoi v2.74.2 templates（`includeTemplate` / `include`+`fromToml` / `env` / `mulf·divf·addf`）、
displayctl v1.5.0 (Go 1.x)、i3 4.25.1、eww 0.5.0、dunst、picom、WezTerm、Kvantum、rofi。

---

## 0. 已锁定决策（用户已确认，不再讨论）

| # | 决策 |
|---|------|
| D1 | **displayctl 继续拥有 DPI**；chezmoi 只消费 `Xft.dpi`，不自己算 policy |
| D2 | 尺度求值只在 `.chezmoitemplates/`，**绝不放 `.chezmoi.yaml.tmpl` 的 `data:`**（init 烘焙，会陈旧） |
| D3 | **96 档保留手调表**，其余档 `round(base144 × scale/1.5)`（已验算 168→51/22/23、192→59/25/27 与现输出逐字节相同） |
| D4 | 数值型 scale 环境变量**只在 per-app wrapper**；会话只放惰性变量（否则 GTK4 文字双缩放） |
| D5 | 多屏策略 = **`min(PPI)`**（最疏的屏决定，严格 minimax）；`spread_limit = 1.5` **只 warn**；`--scale` 本次不启用 |
| D6 | 笔记本单屏**继续 pin `[dpi] value = 168`**（舒适度偏好，−11%），不被 policy 覆盖 |
| D7 | 顺序：**eww 先**（冻结 partial 接口）→ i3/dunst/picom/wezterm/kvantum → env/wrapper → displayctl |
| D8 | 允许改 Go 仓库 `~/Workspace/Golang/displayctl` |

## 1. 全局约束（每个 subagent 都必须遵守）

1. **168 零回归**：任何被改造的文件，在 `scale=1.75`（`rel=1`）下渲染结果必须与今日**逐字节相同**。
   这是 G2 门，用 `git show HEAD:<path>` 对比。
2. **px 缩放规则**（唯一一条，机械可审）：`f(base) = base <= 3 ? base : round(base * rel)`。
   ⇒ 1–3px 的画线/边框/分隔线**不缩放**（`default_border pixel 2`、`frame_width = 1`、
   `separator_height = 2`）；≥4px 的几何量（gaps、padding、width、icon、radius、bar height）缩放。
3. **不改的语义**：字体一律 pt（由 `Xft.dpi` 免费换算），不写 px 字号；`gtk-cursor-theme-size = 0` 保持；
   `PerScreenDPI=True` 保持。
4. **禁止**：`data:` 里放 DPI；`post-switch.d` 里调 chezmoi；恢复"插拔即 apply"的钩子；
   `GDK_SCALE` 用分数；对会话 export `GDK_SCALE`/`QT_SCALE_FACTOR`。
5. **subagent 边界**：只写自己 `Files` 列表内的文件；**不跑 `chezmoi apply`、不跑 `git commit`、
   不跑 `git checkout`**（父会话统一做）；不修改 `.chezmoi.yaml.tmpl`、`.chezmoiignore`。
6. **共享文件**：`.chezmoitemplates/scale` 由 Phase 0 独占创建后**冻结**。后续 Phase 若需要新的派生量，
   必须回报"需要新增 key"，由父会话一次小改完成，不得自行编辑。
7. **`output` 退出码陷阱（实测）**：`output` 在命令**非零退出**时直接使整个渲染**报错**，不是返回空串。
   `xrdb -query` 在无 DISPLAY 时 exit=1。所以 partial 里的命令**必须**以恒退 0 的 pipeline 结尾
   （如 `… | awk … | head -1 | cut -d. -f1`，退出状态取自最后一个命令），否则 `env -u DISPLAY` 下
   `chezmoi apply` 会直接失败。此形状今天已在 `eww-sizes` 中能用——**不要改成 `|| true` 以外的形状后忘记验证**。

## 2. 阶段与依赖

```
Phase 0 ──┬─► Phase 1 (i3)        ─┐
          ├─► Phase 2 (dunst/picom/wezterm/kvantum) ─┼─► Phase 3 (env/wrapper/rofi) ─► Phase 5 (可选)
          └─► Phase 4 (displayctl Go，独立仓库) ──────┘
```

| Phase | 内容 | 独占文件集合 | 依赖 | 可并行 |
|-------|------|--------------|------|--------|
| 0 | `scale` partial + `eww-sizes` 去 xrdb + 金标测试 | `.chezmoitemplates/**`、`scripts/tests/**` | — | 否（必须先） |
| 1 | i3：gaps/border/resize + screenrecord + lock | `dot_config/i3/**` | 0 | 与 2、3、4 |
| 2 | dunst / picom / kvantum（**wezterm 不动**） | `dot_config/dunst/**`、`dot_config/picom/**`、`dot_config/Kvantum/**` | 0 | 与 1、3、4 |
| 3 | `scale.env` + `.xprofile` + 4 个 wrapper + runtime hook + rofi | `dot_config/scale.env.tmpl`、`dot_xprofile`、`dot_local/bin/**`、`dot_local/share/applications/**`、`dot_local/share/dbus-1/**`、`dot_config/display/post-switch.d/**`、`dot_config/rofi/**` | 0 | 与 1、2、4 |
| 4 | displayctl PPI 策略（Go） | `~/Workspace/Golang/displayctl/**` + `dot_config/display/profiles/**`、`dot_config/display/config.toml` | — | 与 0-3 |
| 5 | 无杠杆应用 wrapper（bilibili/wechat/wemeet/qqmusic） | `dot_local/bin/executable_{bilibili,wechat,wemeet,qqmusic}`、对应 `share/applications/*.desktop` | 3 | 否 |

**目录级冲突处理**：`dot_config/display/` 被 Phase 3（`post-switch.d/`）和 Phase 4（`config.toml`、`profiles/`）
同时触及 —— 按**子目录**分配，二者文件不重叠；`dot_config/rofi/` 整体归 Phase 3（因为宿主要读 `/tmp/rofi-dpi.rasi`）。

---

## Phase 0 — 单一求值点（eww 在此完成，无 consumer 改动）

**核心洞察**：不重写 34 个 eww 消费方。把 `.chezmoitemplates/eww-sizes` 改成
`includeTemplate "scale"` 的**薄委托**，输出保持今日形状（34 个扁平键），consume 端一行不动。

**Files（独占）**
- Add `.chezmoitemplates/scale`
- Modify `.chezmoitemplates/eww-sizes`（删掉 xrdb 读取与四档 if；保留 `$t96`/`$t144` 两张字面量表）
- Add `scripts/tests/render-scale-matrix.sh`
- Add `scripts/tests/verify-scale-render.sh`（供 Phase 1–3 复用；先只支持 eww）

**Steps**

- [ ] `scale` 的输入链（顺序即优先级）：
  1. `env "CHEZMOI_SCALE"`（无头 apply / 测试用）
  2. `lookPath "xrdb"` → `output "sh" "-c" "xrdb -query 2>/dev/null | awk '/^Xft\\.dpi:/ {print $2; exit}'"`（**唯一一次 `output`**）
  3. `include "dot_config/display/config.toml" | fromToml` → `.defaults.dpi`（无 DISPLAY 时不退化成 96）
  4. `96`
- [ ] 吸附到阶梯（纯整数比较，无浮点，平局向下）：
  `<=108→96, <=132→120, <=156→144, <=180→168, <=204→192, else→216`
- [ ] 输出单行 JSON：
  ```json
  {"dpi":168,"scale":1.75,"rel":1.0,"asset":2,"cursor":42,
   "env":{"GDK_SCALE":"2","GDK_DPI_SCALE":"0.5000","QT_SCALE_FACTOR":"1.75",
          "QT_ENABLE_HIGHDPI_SCALING":"1","QT_SCALE_FACTOR_ROUNDING_POLICY":"PassThrough",
          "ELECTRON_DSF":"1.75","FIREFOX_PX":"1.75","XCURSOR_SIZE":"42"}}
  ```
  `rel = divf scale 1.75`（**168 基准**，故 168 恒为 1.0）；`asset = int (addf scale 0.5)`；
  `cursor = int (divf (mulf 24 $dpi) 96)`。
- [ ] `eww-sizes` 改为：
  ```gotemplate
  {{- $s := includeTemplate "scale" . | fromJson -}}
  {{- $t96 := `{…原 34 键 96 档…}` -}}
  {{- $t144 := `{…原 34 键 144 档…}` -}}
  {{- if le $s.scale 1.0 }}{{ $t96 }}
  {{- else }}{{ $r := divf $s.scale 1.5 }}{{ range … round(base144 × $r) … }}{{ end -}}
  ```
  注意 eww 自己的基准是 144（`divf scale 1.5`），与 `scale.rel`（168 基准）不同，不要混用。
- [ ] `render-scale-matrix.sh`：对 `CHEZMOI_SCALE=96,120,144,168,192,216` 各渲一次
  `includeTemplate "scale"` 与 `includeTemplate "eww-sizes"`，落到 `scripts/tests/golden/scale-<dpi>.json`，
  并断言：`dpi` 单调、`barHeight` 单调、`barHeight ∈ [28,80]`。

**Verify**
```bash
cd ~/.local/share/chezmoi
# 1) 与今日输出逐字节一致（144/168/192）
for d in 144 168 192; do
  CHEZMOI_SCALE=$d chezmoi execute-template '{{ includeTemplate "eww-sizes" . }}' > /tmp/new-$d.json
  printf '  %s 应该与今日相同（基准值来自当前 7/6 与 4/3 推导）\n' "$d"
done
git stash list >/dev/null; # 旧输出：由 eww 消费方渲染结果间接验证（见下）
# 2) 全树 34 个 eww 文件在 168 下渲染必须与 HEAD 一致
scripts/tests/verify-scale-render.sh --phase 0
# 3) 无 DISPLAY 时不退化成 96
env -u DISPLAY chezmoi execute-template '{{ (includeTemplate "scale" . | fromJson).dpi }}'   # 期望 168
```

**Acceptance**
- `scale` 输出 6 档齐全；`168 → {dpi:168, scale:1.75, rel:1.0, cursor:42}`。
- eww 34 个文件渲染结果与 HEAD **零差异**（G2b）。
- `env -u DISPLAY` → 168；`CHEZMOI_SCALE=300` → 216；`CHEZMOI_SCALE=abc` → 168（回落链）。

**Rollback**：`git checkout -- .chezmoitemplates scripts && rm -f .chezmoitemplates/scale`。

---

## Phase 1 — i3（gaps / 边框 / resize / 录像 / 锁屏）

**Files（独占）**
- Modify `dot_config/i3/config.tmpl`（仅 4 处几何量）
- Rename+Modify `dot_config/i3/scripts/executable_screenrecord.sh` → `…_screenrecord.sh.tmpl`
- Modify `dot_config/i3/scripts/executable_lock.sh.tmpl`、`dot_config/i3/scripts/lock-render.py.tmpl`
- 不动：`dot_config/i3/scripts/freeze-overlay.c`、`dot_config/i3/config` 之外的脚本

**Steps**
- [ ] `config.tmpl`：`gaps inner 8` → `gaps inner {{ mulf 8 $s.rel | int }}`（168→8，96→5）。
      `default_border pixel 2` / `default_floating_border pixel 2` **保持 2**（hairline 规则）。
      `resize grow|shrink … 10 px` → `{{ mulf 10 $s.rel | int }} px`（168→10）。文件头加
      `{{- $s := includeTemplate "scale" . | fromJson -}}`。
- [ ] `screenrecord.sh` → `.tmpl`：删除 `dpi_font_size()`（`131-138`，即第二套档位表），
      改为**直接复用 eww 的同一张表**：`POPUP_FONT_SIZE={{ (includeTemplate "eww-sizes" . | fromJson).popupFontSize }}`
      （168 → 23，与今日 tier 完全一致；96/120/144/192 → 15/17/20/27，从此不可能漂移）。
      `pfs*26` / `pfs*3` 保持（由 `pfs` 派生）。`[ -f ... ]` 处若引用自身路径需同步改（`.sh.tmpl` → `.sh`）。
- [ ] `lock.sh.tmpl:77-83`：`dpi=$(xrdb …)` + `s=dpi/96` 改为烘焙 `S={{ $s.scale }}`，
      `SCALE_RING = {{ mulf 80 $s.rel | int }}`、`SCALE_RING_W = {{ mulf 4 $s.rel | int }}`
      （168 下仍是 80/4）。保留运行时 `W/H` 探测。
- [ ] `lock-render.py.tmpl`：字号是 pt，**不动**；只有印章偏移/间距若为 px 则 `×rel`。
- [ ] 追加到 `scripts/tests/verify-scale-render.sh` 的 phase 1 文件表。

**Verify**
```bash
scripts/tests/verify-scale-render.sh --phase 1     # 168 逐字节零差异
grep -n 'dpi_font_size\|Xft\.dpi' dot_config/i3/ -r   # 期望：无命中
i3 -C -c <(chezmoi execute-template < dot_config/i3/config.tmpl) && echo "i3 config OK"
```

**Acceptance**：`i3 -C` 通过；168 下渲染零差异；96 下 `gaps 5`、`resize 6 px`；`screenrecord` 弹窗字号
在 96/168/192 下为 13/23/27（等于 eww `popupFontSize`，对齐不再靠猜）。

**Rollback**：`git checkout -- dot_config/i3 scripts/tests`。

---

## Phase 2 — dunst / picom / kvantum（wezterm 不动）

**Files（独占）**
- Modify `dot_config/dunst/dunstrc.tmpl`
- Rename+Modify `dot_config/picom/picom.conf` → `picom.conf.tmpl`
- Modify `dot_config/Kvantum/catppuccin-glass/catppuccin-glass.kvconfig.tmpl`
- **不动**：`dot_config/wezterm/**`（用户决定；`font_size` 是 pt，`window_padding` 维持现状）、
  `blur-strength`、`+0.2font` 之类的 font-relative 值

**Steps**
- [ ] `dunst`（12 处，按 px 规则）：`width 300→{{ mulf 300 $s.rel | int }}`、
      `height (0,300)`、`offset (12,12)`、`padding 10`、`horizontal_padding 12`、`max_icon_size 28`、
      `corner_radius 5`、`gap_size 8`、`icon_corner_radius 3`（3 → 不缩放，保持 3）；
      `separator_height 2` / `frame_width 1` 保持。`font` 保持 pt。
- [ ] `picom.conf` → `.tmpl`：`corner-radius 5`、`shadow-radius 12` 缩放；`blur-strength 8` 保持
      （滤镜强度不是几何量）。注意 `dot_config/picom/**` 在 `.chezmoiignore` 的 i3 gate 内，改名后仍受管。
- [ ] `kvconfig.tmpl`：`small_icon_size 20`、`large_icon_size 32`、`button_icon_size 16`、
      `toolbar_icon_size 16`、`check_size 16`、`lxqtmainmenu_iconsize 22`、`indicator.size`
      (`10/12/13/5/32`) 缩放；`layout_spacing 3`、`text.margin.*` 的 2/3 保持（px 规则）；
      `+0.2font` / `2.5font` 等 font-relative 保持。
- [ ] 追加到 `verify-scale-render.sh` 的 phase 2 文件表（含"改名前后等价"：HEAD 的裸文件 vs 新 `.tmpl` 渲染）。

**Verify**
```bash
scripts/tests/verify-scale-render.sh --phase 2
dunstctl reload 2>/dev/null || true; dunst -print 2>/dev/null | head    # 人工
picom --config $(chezmoi execute-template < dot_config/picom/picom.conf.tmpl) --diagnostics 2>&1 | head
```

**Acceptance**：168 零差异；96 下 dunst `width=171`、`gap=5`、picom `corner-radius=3`；
`picom --diagnostics` 无解析错误；`chezmoi diff` 无 wezterm 条目。

**Rollback**：`git checkout -- dot_config/dunst dot_config/picom dot_config/wezterm dot_config/Kvantum scripts/tests`。

---

## Phase 3 — 环境变量收敛 + runtime hook + rofi

**Files（独占）**
- Add `dot_config/private_scale.env.tmpl`（→ `~/.config/scale.env`，0600）
- Modify `dot_xprofile`（只加一行 source + 惰性变量注释）
- Modify `dot_local/bin/executable_thunar`、`executable_remmina`、`executable_bowel`
- Add `dot_local/bin/executable_dingtalk`（从非受管 `~/.local/bin/dingtalk` 迁入，修 168 缺口）
- Modify `dot_local/share/applications/bowel.desktop`（`Exec` 改 `{{ .chezmoi.homeDir }}`）
- Add `dot_config/display/post-switch.d/executable_15-scale-env`
- Modify `dot_config/display/post-switch.d/executable_20-rofi-dpi`（数学改由见下）
- Modify `dot_config/rofi/themes/launchpad.rasi.tmpl`（补 `@import "/tmp/rofi-dpi.rasi"`）

**Steps**
- [ ] `scale.env.tmpl` 只含**惰性/成品**变量，且**不 export 全局 GDK_SCALE**：
  ```sh
  # generated by chezmoi — do not edit
  export XCURSOR_SIZE={{ $s.cursor }}
  export QT_ENABLE_HIGHDPI_SCALING=1
  export QT_SCALE_FACTOR_ROUNDING_POLICY=PassThrough
  export ELECTRON_DSF={{ $s.env.ELECTRON_DSF }}
  export FIREFOX_UI_SCALE={{ $s.env.FIREFOX_PX }}
  # per-app 用（勿在 .xprofile export）：
  _SCALE_GDK_SCALE={{ $s.env.GDK_SCALE }}
  _SCALE_GDK_DPI_SCALE={{ $s.env.GDK_DPI_SCALE }}
  export _SCALE_RUNTIME=${XDG_STATE_HOME:-$HOME/.local/state}/scale/runtime.env
  ```
  并在 `.xprofile` 末尾 `[ -f ~/.config/scale.env ] && . ~/.config/scale.env`。
- [ ] wrapper 统一形态（`thunar`/`remmina`/`bowel` 三者原来逐行同构，删掉各自的 `xrdb`+awk）：
  ```sh
  . "${_SCALE_RUNTIME:-/dev/null}" 2>/dev/null || . "$HOME/.config/scale.env"
  exec env GDK_SCALE="${SCALE_GDK_SCALE:-$_SCALE_GDK_SCALE}" \
           GDK_DPI_SCALE="${SCALE_GDK_DPI_SCALE:-$_SCALE_GDK_DPI_SCALE}" /usr/bin/<app> "$@"
  ```
  保留各自的功能性差异（thunar 的 `TEXT_SCALE`、remmina 的 `remmina://` 前缀剥离、bowel 注释）。
- [ ] `dingtalk`：受管化 + 用 `SCALE_ELECTRON_DSF`（=scale）替代 `case 192*/144*`；`168` 分支自然覆盖。
- [ ] `15-scale-env` hook：`DISPLAYCTL_DPI` 非空且非 0 时生成
  `~/.local/state/scale/runtime.env`，含 `SCALE_GDK_SCALE/SCALE_GDK_DPI_SCALE/SCALE_QT/SCALE_ELECTRON_DSF/
  SCALE_XCURSOR_SIZE`（**同一套公式**，但用 shell 实现；数值必须与 `scale` partial 在相同 dpi 下的输出一致，
  G8 交叉断言）。
- [ ] `20-rofi-dpi`：把 `rel=scale/1.5` 改成 `rel=dpi/168`（与 `scale.rel` 同基准），
      使 `/tmp/rofi-dpi.rasi` 在 168 下与今日**逐字节相同**；新增 `@rofi-radius`、`@rofi-launcher-pad` 供 launchpad。
- [ ] `launchpad.rasi.tmpl`：`@import` + 把 `width 480` / `radius 24px/16px` / `padding` 换成
      `@rofi-*` 变量（该主题此前完全不跟随 DPI）。

**Verify**
```bash
scripts/tests/verify-scale-render.sh --phase 3          # scale.env + launchpad 168 零差异
DISPLAYCTL_DPI=168 dot_config/display/post-switch.d/executable_15-scale-env
# 交叉一致性（G8）：hook 写入值 vs partial 在同一 dpi 下的输出
for d in 96 120 144 168 192; do
  DISPLAYCTL_DPI=$d dot_config/display/post-switch.d/executable_15-scale-env
  echo "== $d =="; cat "$HOME/.local/state/scale/runtime.env"
  CHEZMOI_SCALE=$d chezmoi execute-template '{{ (includeTemplate "scale" . | fromJson).env.GDK_SCALE }}'
done
grep -rn 'xrdb -query' dot_local/bin/ dot_config/i3/scripts/ | grep -v screenrecord   # 期望：空
HOME=/tmp/x GDK_SCALE= .local/bin/thunar --version 2>&1 | head -1                      # 冒烟
```

**Acceptance**：三处 wrapper 不再自己读 `xrdb`；`dingtalk` 在当前 168 会话取到 1.75（原来 1.0）；
`/tmp/rofi-dpi.rasi` 在 168 下与 HEAD 逐字节相同；hook 生成的 `runtime.env` 与 `scale` partial 在
96/120/144/168/192 五档数值完全一致（G8）。

**Rollback**：`git checkout -- dot_xprofile dot_local dot_config/display dot_config/rofi dot_config/scale.env.tmpl`。

---

## Phase 4 — displayctl：PPI 策略（Go）

**Files（独占）**
- `~/Workspace/Golang/displayctl/internal/dpi/dpi.go`、`internal/layout/layout.go`、`internal/profile/profile.go`、
  `cmd/daemon.go`、`cmd/apply.go`、`README.md`、对应 `_test.go`
- `dot_config/display/config.toml`、`dot_config/display/profiles/**`

**Steps（6 步，每步保持现有测试绿）**
- [ ] ① `internal/dpi`：新增 `PPI(w,h,wmm,hmm int) float64`、`SnapLadder(x float64) int`
  （`[96,120,144,168,192,216]`，夹 `[96,216]`，平局向下）、`CalculateFromOutputs(outs []xrandr.Output, policy string) int`
  （`min` 缺省 / `geomean` / `max`）。保留 `CalculateFromTiers` 作为**无 mm 兜底**。
- [ ] ② `internal/layout:102-109,142-171`：把 profile 输出的 `(mode, WidthMM, HeightMM)` 一起参与聚合；
      `resolveReference` 在显式 `reference` 时仍单屏取值（旧行为）。
- [ ] ③ `cmd/daemon.go:127-182`：`refreshDPI`/`effectiveDPI` 走同一聚合函数（现在只用 primary 的 mode 宽度）。
- [ ] ④ `cmd/apply.go:175-187`：删除"按 framebuffer 宽度算档"的第二条重复 policy，统一调用 ①。
- [ ] ⑤ `internal/profile:46-50`：`DPIConfig` 增加 `Policy string`、`SpreadLimit float64`、`MaxScale *float64`（尺度上界 = dpi/96，不是 dpi）；
      `summarize` 与 `displayctl list/current --json` 输出 policy。
- [ ] ⑥ 任一输出 `mm == 0` → 整组退 `tiers`（宽度）并 warn 一次。
- [ ] ⑦ 测试：新增 8 组 golden 向量（C1–C8，见设计文档 §5.5），必须含
      `笔记本189.0 + 外接157.6 → min=168`、`+1080p24 → min=96 / geomean=120`、`4K27+4K55TV → 96`；
      现有 `TestPlanDPIFromReference` / `TestRefreshDPIResizeFallsBackToTiers` 需要按新语义调整（它们是
      宽度语义，改成把 mm 设为 0 以走 tiers 分支）。
- [ ] ⑧ chezmoi 侧：`config.toml` 加注释保留 `dpi = 168`（无 mm 兜底）；`profiles/*.toml` 增加
      `[dpi] policy = "min"`、`spread_limit = 1.5`；`laptop-only.toml` / `dock-extend.toml` **保留 `value = 168`**（D6）。

**Verify**
```bash
cd ~/Workspace/Golang/displayctl
go build ./... && go vet ./... && go test ./...
displayctl current --json                     # 真机：dpi 仍为 168，policy=min 可见
displayctl apply auto && xrdb -query | grep Xft.dpi   # 期望 168（value 覆盖仍生效）
```

**Acceptance**：`go test ./...` 全绿；真机 `apply auto` 后仍是 168（D6 未被破坏）；
无 mm 的虚拟屏退回宽度分档且只 warn；`mm` 缺失时不 panic。

**Rollback**：Go 仓库 `git revert`；chezmoi 侧 `git checkout -- dot_config/display`。

---

## Phase 5 — 无杠杆应用（证据驱动，不是一刀切套 wrapper）

**三条铁律**
1. **先测后改**：每个应用先做“它到底跟不跟 `Xft.dpi`”的探针。已经跟随的应用加杠杆就是**双缩放**，比不缩更糟。
2. **杠杆优先级**：① 应用自带的 flags.conf（Electron）→ ② wrapper 注入 env（Qt/Electron）→ ③ desktop `Exec=` 指到 wrapper。能①就不②，能②就不③。
3. **数值只有一个来源**：只用 `~/.config/scale.env` 的 `SCALE_ELECTRON_DSF` / `SCALE_QT_SCALE_FACTOR`（= dpi/96），不得出现字面量 1.75 / 2.0。

### 5.0 已采集事实（本次实测，不是猜的）

| 应用 | 启动链 | 工具链 | 现有杠杆 | 初判 |
|------|--------|--------|----------|------|
| bilibili | `/usr/bin/bilibili` (bash) → `exec electron45 …` | Electron 45 | `~/.config/bilibili-flags.conf`（现只有 GPU flags） | **① flags** 加 `--force-device-scale-factor`，不需要 wrapper |
| qqmusic | `/usr/bin/qqmusic` (bash) → `exec /opt/qqmusic/qqmusic --disable-gpu-sandbox` | Electron | 无 flags 机制 | **② wrapper** 注入 Electron flag |
| wemeet | `/usr/bin/wemeet` (sh)，自己 export `QT_AUTO_SCREEN_SCALE_FACTOR=1`、`QT_STYLE_OVERRIDE=fusion`、强制 `QT_QPA_PLATFORM=xcb` | Qt5（自带） | 已开 auto-screen-scale | **先测**：Qt5 auto 很可能已跟 `Xft.dpi`；已跟就**不动** |
| wechat | `/opt/wechat/wechat` (ELF，自带 libmmcronet/libowl/libandromeda，含 Qt5 字符串) | Qt5 私有运行时 | 仅靠 `QT_QPA_PLATFORMTHEME=gtk3` 继承 `Xft.dpi` | **先测**；窗口 1x 才加 `QT_SCALE_FACTOR` |
| dingtalk | 已受管 wrapper | Chromium 壳 | 已修（168 → 1.75） | ✅ 完成 |
| code / clash-verge / responsively | 系统 desktop → 裸二进制 | Electron / Tauri(WebKitGTK) | 未知 | 探针后决定，倾向不动 |

### 5.1 探针（每个应用 5 分钟，先跑再决定）
`scripts/tests/probe-app-scale.sh <binary> <window-class>`：
1. 起 `Xephyr :9 -screen 2560x1600`，在其中分别 `xrandr --dpi 96` / `--dpi 192`（不改分辨率，只改会话 DPI）；
2. 各启动应用，`xdotool search --class <cls>` 拿窗口，`import -window` 截图；
3. 量一个**已知元素**：菜单首行字高（bbox 高度）或工具栏图标边长；
4. 判定并输出：
   - 两档像素尺寸相同 → `IGNORES`（需要杠杆）
   - 比值 ≈ 1.75–2.0 且两者都涨 → `FOLLOWS`（**不动**）
   - 只涨字不涨图标 → `TEXT-ONLY`（同 GTK3 问题，用 Electron flag 或 GDK 那一套）

结果落表到 `docs/design/2026-12-08-hidpi-scale-system.md` 新增的“应用缩放矩阵”（一应用一行：工具链 / 杠杆 / 数值来源 / 探针日期 / 结论），以后新装应用照填。

### 5.2 任务（按探针结果执行，不是全部都要做）

- [x] **P5.1 bilibili（已落地，2026-12-08）**：`dot_config/bilibili-flags.conf` → `.tmpl`，顶部加
      `--force-device-scale-factor={{ (includeTemplate "scale" . | fromJson).env.ELECTRON_DSF }}`，
      保留现有 GPU 行。**实测结论（修正计划假设）**：启动器实际读的是
      `$XDG_CONFIG_HOME/bilibili/bilibili-flags.conf`（日志 `flagPath:`），本仓库原来管的
      `~/.config/bilibili-flags.conf` 是死配置 → 已迁到 `dot_config/bilibili/bilibili-flags.conf.tmpl` 并删除旧文件。
      验收（已通过）：启动器日志出现 `append flag: force-device-scale-factor=1.75`；
      渲染值随档变化（168→1.75、192→2.00）。几何不随 DPI 变的探针结果与 Chromium 的机制一致
      （Chromium 的 DSF 来自 GTK 的整数 window-scale，不读 `Xft.dpi`）。
- [ ] **P5.2 qqmusic**：`dot_local/bin/executable_qqmusic`（同 thunar 模式，source `scale.env` →
      `--force-device-scale-factor=$SCALE_ELECTRON_DSF`）+ `qqmusic.desktop.tmpl` 把 `Exec=` 指到 wrapper。
- [x] **P5.3a wemeet（已判定，不加杠杆，2026-12-08）**：Qt5（205 个 Qt 库）+ 自带 CEF，bwrap 沙箱
      （`~/.config` 被挂成空 tmpfs）。启动器已 `QT_AUTO_SCREEN_SCALE_FACTOR=1` ⇒ 机制上跟随 `Xft.dpi`，
      加 `QT_SCALE_FACTOR` 会双缩放。已登记进设计文档 §6 矩阵，**不动**。
- [ ] **P5.3b wechat**：探针为 `FOLLOWS` → 只在代码里加一行注释登记“已跟随，禁止加杠杆”（防止后人双缩放）；
      为 `IGNORES`/`TEXT-ONLY` → wrapper 注入 `QT_SCALE_FACTOR` + `QT_SCALE_FACTOR_ROUNDING_POLICY=PassThrough`，
      并 **unset `QT_AUTO_SCREEN_SCALE_FACTOR`**（wemeet 自己设了，两者叠加会双缩放）。
- [ ] **P5.4 code / clash-verge / responsively**：只跑探针并填矩阵；除非明确 `IGNORES`，不改。
- [ ] **P5.5 remmina 的单例陷阱**（本轮发现）：`remmina -i` applet 若先启动，它就持有
      `org.remmina.Remmina` 单例，后续 wrapper 启动只会转发 activate 并丢弃自己的环境 → 缩放永远不生效。
      当前`~/.config/autostart` 没有 remmina 条目（不必处理），但若以后加，必须让它也走 wrapper。

### 5.3 验收（每个应用独立 commit）
1. 168 下与改造前**同尺寸**（截图 `compare -metric AE` ≤ 1px 差异）；192 下按比例放大 ±1px。
2. `grep -rn 'force-device-scale-factor\|QT_SCALE_FACTOR' dot_config dot_local` 的值**全部**来自 `SCALE_*`，无字面量。
3. 探针判为 `FOLLOWS` 的应用**没有**被加杠杆（防双缩放），矩阵表里有它的行。
4. `chezmoi apply` 幂等；行为门新增 phase 5 断言（stub app 实测收到的 flag）。

---

## 3. 验证方案（G 门）

| 门 | 何时 | 命令/方法 | 通过标准 |
|----|------|-----------|----------|
| **G1** 矩阵 | Phase 0 | `scripts/tests/render-scale-matrix.sh` | 6 档 golden 全等；单调；`barHeight∈[28,80]` |
| **G2a** 168 语义 | Phase 0 | `CHEZMOI_SCALE=168 … includeTemplate "scale"` | `dpi=168 scale=1.75 rel=1.0 cursor=42` |
| **G2b** 168 零回归 | 每 Phase | `scripts/tests/verify-scale-render.sh --phase N`（`git show HEAD:<f>` vs 渲染） | 逐字节 `diff` 为空 |
| **G3** 幂等 | 每 Phase | `chezmoi apply && chezmoi diff` | 二次 apply/diff 无输出 |
| **G4** 跨档全树 | Phase 3 后 | `for d in 96 120 144 168 192; do CHEZMOI_SCALE=$d chezmoi --source . --destination /tmp/hidpi/$d apply --exclude scripts; done` | 5 份树都存在、无报错；`gz` 抽查数值符合公式 |
| **G5** 硬编码闸门 | 每 Phase | `grep -rn 'Xft\.dpi' .chezmoitemplates dot_config dot_local` | 只命中 `.chezmoitemplates/scale` |
| **G6** 无第二套档位表 | 每 Phase | `grep -rnE '\b(96|120|144|168|192|216)\b' dot_config --include='*.sh*' --include='*.rasi*' --include='*.conf'` | 只剩注释/`1.75` 基准说明；无 tier 分支 |
| **G7** 视觉回归 | Phase 1-3 后 | 168 下 `maim` 截图 + `compare -metric AE` 对改造前基线 | 差异仅在预期几何量（人工确认清单） |
| **G8** hook ↔ partial 一致性 | Phase 3 | 对 5 档：partial 输出 vs `15-scale-env` 写出的 `runtime.env` | 数值完全一致 |
| **G9** 热插拔 | Phase 3 后 | 拔插坞站；`DISPLAYCTL_DPI` 变化后 `runtime.env`/`/tmp/rofi-dpi.rasi` mtime 更新 | 300ms 内有更新；`pgrep chezmoi` 为空 |
| **G10** Go | Phase 4 | `go build/vet/test ./...` + 8 组 golden | 全绿；真机 `dpi=168` 不变 |
| **G11** 嵌套 X | 全部后 | `Xephyr :1 -screen 1920x1080` / `2560x1440` / `3840x2160`，各 `xrandr --dpi` + 起 eww/i3 | `xrdb` 与 `xdpyinfo` 一致；bar 高度符合 §5.1 表 |
| **G12** 无头 apply | 全部后 | tty 下 `env -u DISPLAY chezmoi apply --dry-run` | 不报错；取 168 而非 96 |

---

## 4. 验收标准（DoD）

1. `scale` 是唯一读 `Xft.dpi` 的地方（G5/`grep` 零例外）。
2. 档位常量只存在于 `.chezmoitemplates/`，`dot_config/**` 中无第二套 tier 分支（G6）。
3. **168 会话视觉零回归**：所有被改造文件在 `rel=1` 下渲染与 HEAD 逐字节相同（G2b）。
4. 1.25x / 1.5x / 2x 屏不再落错档：`barHeight` 在 96/120/144/168/192 = 32/37/44/51/59。
5. `~/.local/bin` 无任何非受管 scale 逻辑；`dingtalk` 在 168 下拿到 1.75。
6. displayctl 默认 `policy="min"`，8 组 golden 通过；本机（189.0+157.6）结果为 168；`value=168` pin 仍生效。
7. `chezmoi apply` 幂等（G3）；无 DISPLAY 时取 `config.toml` 的 168（G12）。
8. 热插拔不触发 chezmoi（G9）。

## 5. 风险与回滚

| 风险 | 概率 | 缓解 |
|------|-----|------|
| 34 个 eww 文件改动引入漂移 | 低 | Phase 0 改成委托，**不改消费方**；G2b 兜底 |
| `include`+`fromToml` 在 `config.toml` 结构变化后失效 | 中 | `fromToml` 失败即回落 96；G2a/G12 断言 168 |
| 168 零回归与"该缩放"冲突 | 中 | 基准取今日 168 值（`rel=scale/1.75`），数学上保证 `rel=1`；px 规则只放大 ≥4px 量 |
| `picom.conf`/`appearance.lua` 改名后 chezmoi 遗留旧文件 | 中 | 改名采用 `chezmoi add` 语义（先 `git mv`，apply 后检查 `chezmoi diff` 有 0 删除项） |
| Phase 3 与 Phase 4 都改 `dot_config/display/` | 中 | 按子目录分：Phase 3 只 `post-switch.d/`；Phase 4 只 `config.toml`+`profiles/` |
| 并行 subagent 同时 apply 破坏 live 树 | 高（若放任） | **禁止 subagent apply/commit**；父会话最后统一 apply 一次 |
| Go 侧测试按旧宽度语义断言 | 高 | Phase 4 Step ⑦ 明确要求改测试；不允许"改测试使之通过"以外的捷径 |

**回滚粒度**：一个 Phase = 一组文件 = 一次父会话 commit；`git revert <commit>` + 一次 `chezmoi apply`。
`.chezmoitemplates/scale` 为纯新增，删除即回退。

## 6. 明确不做

- 不放 `data:`；不在 hook 里调 chezmoi；不恢复"插拔即 apply"；不给会话 export `GDK_SCALE`；
- 不做 per-output `xrandr --scale`（`spread_limit` 只 warn；真要启用需补 displayctl 7 处）；
- 不动 `dot_config/wezterm/**`（用户决定）；
- 不追 lightdm-gtk-greeter 的 DPI（独立 X server，无杠杆，登记飞地）；
- 不改字体字号体系（pt 已由 `Xft.dpi` 免费换算）；不碰 `freeze-overlay.c` 的 `FRAME_T`。

## 7. Subagent 派发计划

| 批次 | 成员 | 模型 | 工具 | 独占范围 | 交付 |
|------|------|------|------|----------|------|
| A | `phase0-scale-core` | cliproxyapi/deepseek-flash | read,grep,find,ls,bash,edit,write | `.chezmoitemplates/**` + `scripts/tests/**` | 文件 + G1/G2a 输出 |
| B（并行 3） | `phase1-i3`, `phase2-desktop`, `phase3-env-rofi` | 同上 | 同上 | 见 §2 表 | 各自 G2b 输出 + 人工确认清单 |
| C（与 B 并行） | `phase4-displayctl` | 同上 | 同上 | Go 仓库 + `display/*.toml`/`profiles` | `go test` 输出 + 8 组 golden |
| D | `verify-auditor`（只读） | 同上 | read,grep,find,ls,bash | 无（只读） | G5/G6/G3/G4 报告 |
| E | `phase5-no-lever-apps`（可选） | 同上 | 同上 | `dot_local/bin/executable_{bilibili,wechat,wemeet,qqmusic}` + 对应 desktop | 截图对比 |

**派发规则**
1. A 必须先完成并由父会话跑过 G1/G2a，才派 B/C（partial 是唯一共享契约）。
2. B 的 3 个 member 文件集合**互不相交**（见表），且都不得触碰 `.chezmoitemplates/`。
3. C 与 B 可真正并行（不同仓库/不同子目录），但 C 的 `dot_config/display/{config.toml,profiles}` 与
   B 中 `phase3-env-rofi` 的 `post-switch.d/` 互不重叠。
4. 每个 member 的 brief 必须内联复制 §1 全局约束 + 本 Phase 的 Files/Steps/Verify/Acceptance，
   并要求回报：改动文件清单、`git diff --stat`、Verify 原始输出、未验证项。
5. 父会话在每批结束后：跑 G2b/G3、审 diff、`git commit`、再派下一批。
