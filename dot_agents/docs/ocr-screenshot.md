# Screenshot OCR (RapidOCR, non-resident preload)

Hotkey `$mod+Shift+2` → `screenshot.sh ocr` (bound in `dot_config/i3/config.tmpl`, unchanged).
Flow: freeze capture → self-drawn selector ready (`selection-overlay`,
falling back to freeze-overlay + slop if it cannot build/run) → precompile
`ocr-hud` if stale + start `ocr-preload.py` (background) → drag-select over the
frozen frame → launch OCR HUD and wait its `ready` handshake (HUD window maps
above the overlay when the fallback path is used) → crop from the frozen frame
and atomically write `$work/ocr.request` → inference overlaps save/clipboard
→ write text clipboard → terminal HUD icon (success/empty/failed/
cancelled) + on success the Eww preview card with an OCR excerpt → preload
process exits. **There is no daemon**; one short-lived preload + one short-lived
HUD per hotkey, zero resident memory between shots.
`select`/`full` modes keep their original behaviour (image clipboard immediately +
Eww preview popup, now with real fitted thumbnail size); only OCR mode has the HUD UX below.

During OCR the **selection stays frozen** (HUD paints the crop 1:1 inside the
selection) while **outside returns to the live desktop immediately** (no full-screen
freeze during OCR). The Viewfinder Lock HUD uses the same clean rounded-rectangle
frame as the selector (2px accent-bright over 4px dark keyline + soft glow,
radius `SD_RADIUS_SM`; no inset hairline and no corner brackets), an animated
scan line (motion on, selection ≥ 40px), and a round glass status badge
(aperture/spinner while recognizing, then icon-only terminal states). Terminal
UX: success and cancel are HUD-only (no dunst toast); text notifications are kept
only for empty / failure / copy failure. Progress toast is no longer shown in
the OCR main flow.
Selection/HUD border colours come from the Eww tokens (`$accent`,
`$accent-bright`, `$success`, `$error`, `$warn`, `$fg-primary`, `$fg-secondary`,
`$bg-base`, `$ink-text`; invalid/missing → built-in defaults). The self-drawn
selector reuses the same tokens via `_ocr_scss_color` (`$accent`,
`$accent-bright`, `$bg-base`, `$fg-primary`, invalid/missing → defaults).

## Files

| Path | Role |
|------|------|
| `~/.config/i3/scripts/screenshot.sh` | freeze/select/crop + OCR orchestration + HUD launch/signal/lifecycle (chezmoi source: `dot_config/i3/scripts/executable_screenshot.sh`) |
| `~/.config/i3/scripts/selection-overlay.c` | C11 + Xlib/Xinerama + Cairo self-drawn region selector over the frozen BMP (chezmoi source: `dot_config/i3/scripts/selection-overlay.c`); compiled by `ensure_selector_bin` to `~/.config/i3/scripts/selection-overlay` when missing or stale |
| `~/.config/i3/scripts/selection-draw.h` | shared Cairo stroke/corner helpers (`sd_round_rect_path` / `sd_draw_round_frame` / `sd_draw_arc_brackets` / `sd_fill_dim_aperture` + `SD_STROKE_*` / `SD_RADIUS_*` / `SD_ARC_BRACKET_RADIUS` tokens; chezmoi source: `dot_config/i3/scripts/selection-draw.h`) included by `selection-overlay.c` and `ocr-hud.c` |
| `~/.config/i3/scripts/ocr-preload.py` | per-hotkey worker: explicit det/cls/rec preload → `ocr.ready` → poll `ocr.request` → `ocr.out` + `ocr.meta.json` → exit |
| `~/.config/i3/scripts/ocr-hud.c` | C11 + X11/XShape/Xrender + Cairo native Viewfinder Lock HUD (source in repo: `dot_config/i3/scripts/ocr-hud.c`); compiled by `ensure_hud_bin` to `~/.config/i3/scripts/ocr-hud` when missing or stale |
| `~/.config/i3/scripts/ocr-hud` | compiled HUD binary (runtime build, not checked in) |
| `~/.config/i3/scripts/ocr-install.sh` | manual venv builder/repairer (CPU default, `--gpu` optional) |
| `~/.local/share/ocr/venv-cpu/bin/python` | persistent CPU venv (user-level, **not in repo**) |
| `~/.local/share/ocr/venv-gpu/bin/python` | optional GPU venv (not installed on this host) |
| `~/.local/state/ocr/gpu-failed.marker` | GPU-failure marker (24 h TTL default), written atomically |
| `~/.local/state/ocr/venv-missing.marker` | "RapidOCR not installed" warning throttle marker (7 d TTL default, `OCR_NO_VENV_WARN_TTL`), written atomically after the tail line is actually shown |
| `.chezmoiscripts/linux/run_after_warn-rapidocr-missing.sh.tmpl` | chezmoi `run_after_` script (chezmoi repo source only, not deployed to `~`): prints a one-line RapidOCR-missing warning to stderr after every `chezmoi apply` while neither venv interpreter is executable; always exits 0 |
| `scripts/tests/verify-ocr-sort.py`, `scripts/tests/verify-ocr-shell.sh`, `scripts/tests/verify-ocr-hud.sh` | repo-root tests (NOT deployed to `~/.config`; run from the chezmoi repo). `verify-ocr-hud.sh` compiles `ocr-hud.c` in a temp dir and runs isolated Xvfb functional/visual checks |

State files live in the per-run freeze work dir (`$work/ocr.{ready,request,out,meta.json,log}`,
plus HUD handshake/log `$work/hud.{ready,log}`), which `cleanup()` removes on
every exit path (for a terminal HUD only after the terminal signal has been
sent; the HUD already loaded the crop into memory before `ready`).

## Install

```bash
~/.config/i3/scripts/ocr-install.sh          # CPU venv (rapidocr==3.10.1 + onnxruntime==1.32.0)
~/.config/i3/scripts/ocr-install.sh --gpu    # optional GPU venv (~1.5 GB download; needs CUDA/cuDNN)
```

The install script is idempotent (repairs an existing venv; a relocated venv
whose `pyvenv.cfg` still references `/tmp` is refused with `die` — move it
aside and re-run to recreate cleanly), pins exact versions,
reuses `/tmp/ocr_proto2/wheels` + pip cache when present, and verifies offline
imports + actual inner-session providers. Default models are PP-OCRv6 small det/rec +
PP-OCRv4 mobile cls, bundled in the wheel (~31.7 MB, no network at runtime).
Python: mise 3.12.13 by default (`OCR_PYTHON` overrides).

**Portability**: venvs are not relocatable — `bin/*` shebangs and `pyvenv.cfg`
embed the creation path. If a venv was copied from another path (e.g. `/tmp`),
rebuild it in place (`ocr-install.sh`) instead of copying; verify with
`grep -r '/tmp' ~/.local/share/ocr/venv-cpu/bin ~/.local/share/ocr/venv-cpu/pyvenv.cfg` (expect no hits).

## Design notes

- **Session/env (freeze_select)**: `maim -u -f bmp $work/full.bmp` always runs
  first. The preferred selector is `selection-overlay FULL.bmp
  --accent … --accent-bright … --bg-base … --fg …` (colour tokens via
  `_ocr_scss_color`, built-in defaults on parse failure); `ensure_selector_bin`
  compiles it on demand (`gcc -O2 -Wall -Wextra`, `pkg-config cairo-xlib x11
  xext xinerama`, `-lm`) when source is newer than the binary, mirroring
  `ensure_hud_bin`. Exit-code contract: `0` + geometry on stdout → use it
  (still parsed by `_ocr_parse_geo`, `<8px` cancels), `1` → user cancelled
  (silent, **never** falls through to slop), `2` or compile failure → fall back
  to the original freeze-overlay + slop flow (`_slop_theme_args` kept).
  `overlays_hide` stays a safe no-op when the self-drawn selector was used.
  OCR mode still pre-compiles the HUD and starts the preload worker before the
  drag (compile cost hidden under the frozen frame), and after a successful
  selection still runs `ocr_hud_start → crop → ocr_send_request`.
- **Selection-overlay rendering**: fullscreen `override_redirect` window
  (`DisplayWidth × DisplayHeight` at 0,0, depth 24, `WM_CLASS =
  "selection-overlay"` for picom exclusion: no shadow/blur/corners, no open/
  close animation — see `.chezmoitemplates/picom-base` / `picom-anim-rules`).
  Pointer (`XC_crosshair`) and keyboard are grabbed; left-drag selects in any
  direction (normalized, clamped to the screen), right-click/`Escape` cancels
  (`exit 1`), release with width or height `< 8px` cancels (`exit 1`), valid
  release prints `WxH+X+Y` (root coords) to stdout and exits `0`; bad args /
  startup / X errors exit `2`; `SIGTERM`/`SIGINT` exit gracefully (`2`).
  `scale = Xft.dpi / 168` clamped `[0.75, 2.0]` (default `1.0`). Rendering is
  double-buffered server-side: the frozen BMP is uploaded once into a base
  `Pixmap` (`cairo_xlib_surface`), every frame is composed into a back pixmap
  and presented to the window with a single `XCopyArea` (no black flash or
  partial-paint flicker); pointer motion is coalesced through a short frame
  floor (~8 ms). Idle: frozen BMP 1:1 + full-screen scrim `bg-base@0.32` +
  top-center hint pill “拖动选区 · Esc 取消” (Source Han Sans CN `14.5*scale`,
  glass pill `bg-base@0.86` + `fg@0.16` 1px edge, full radius, sized from text
  extents). Dragging: clean standard rounded-rectangle frame — scrim
  `bg-base@0.38` outside a rounded aperture (`sd_fill_dim_aperture`, radius
  `SD_RADIUS_SM*scale`, hole = selection expanded by 3px so the exact crop
  rect is always fully bright), two soft celadon glow strokes (`accent@0.10`
  16px + `accent-bright@0.14` 8px), and a rounded frame (`sd_draw_round_frame`:
  radius `SD_RADIUS_SM`, 2px `accent-bright@0.96` main over 4px `bg-base@0.55`
  keyline; `hairline` off) whose inner edge aligns with the crop boundary. No
  arc corner brackets in the selector, and none in the OCR HUD either (the
  `sd_draw_arc_brackets` helper stays available in the header only). Live size
  pill (“W × H”, Inter `13*scale`, accent dot + glass pill) centered below the
  selection (flips above when no room), clamped inside the screen.
- **Preview card + OCR excerpt**: non-OCR shots compute the popup image's real
  display size (`magick identify -format '%wx%h'`, aspect-fitted into
  `455x292`, ≥1px) and publish `screenshot_thumb_w`/`screenshot_thumb_h` with
  `screenshot_text=""` / `screenshot_delete_armed=false`; the auto-close timer
  prefers `~/.config/eww/scripts/screenshot-popup-timer.sh 10` (pid filed in
  `/tmp/eww-screenshot-timer.pid`) and falls back to the inline `sleep 6`.
  On OCR success (text written to the clipboard), the same preview card is
  opened with `screenshot_kind=png`, the fitted size, and `screenshot_text`
  carrying a ≤3-line / ≤120-char excerpt of the recognized text (quotes and
  backslashes stripped for eww-variable safety), then the 10 s timer starts.
  Empty / failure / cancel paths keep their existing HUD/dunst behaviour
  unchanged.
- **Preload**: `RapidOCR()` in 3.10.1 is lazy — the worker calls
  `_load_det_model()` / `_load_cls_model()` / `_load_rec_model()` and asserts each
  session exists before writing `ocr.ready`, so slop-drag time hides the load.
- **Exit codes** (preload): `0` success (empty text OK), `42` GPU unavailable,
  `3` parent disappeared before any request (no `ocr.out` written),
  `2` bad request/args, `1` load/inference error. Stdout stays empty.
- **Line & column order**: boxes are split into column groups by a generic
  vertical-gutter projection (column-major reading order). Inside each column,
  boxes with strong vertical overlap (>=50% of the smaller box height) are
  merged into one visual line, sorted by x, with a conservative separator
  (usually one space; touching same-script fragments concatenate) so RapidOCR
  splitting one visual line into multiple boxes no longer creates false line
  breaks. No punctuation/spacing rewrite inside OCR fragments. True separate
  lines are preserved. Disable all geometry ordering/merging with
  `OCR_NO_COLUMN_SORT=1`.
- **GPU fallback**: with `OCR_GPU=auto|on` and a GPU venv present, a failed/timed-out
  GPU attempt writes the failure marker, then a **fresh CPU process** retries the
  same request; CPU failure falls back to the original tesseract path
  (`Gray + 200%`, `--psm 6`). While the marker is fresh (24 h), `auto` goes straight
  to CPU on later hotkeys. First-ever GPU failure therefore costs one extra attempt
  (~one extra preload+inference) before the marker suppresses retries.
- **Timeout (total budget)**: `OCR_TIMEOUT` (default 15 s) is the **total** wait
  budget starting when `ocr.request` is first written (preload time before the crop
  is not counted; the deadline is set once and GPU→CPU retries reuse it, never reset).
  A GPU attempt additionally caps at `OCR_GPU_TIMEOUT` (default 8 s); the CPU retry
  only gets the remaining budget — worst-case RapidOCR wait stays ≈ `OCR_TIMEOUT`
  (+ ~1 s kill grace), never 2×. On expiry the whole process group is killed
  (`setsid` group, TERM then KILL). If RapidOCR then falls back to tesseract, add
  up to `OCR_TESSERACT_TIMEOUT` (default 8 s, `timeout --kill-after=2`; the `magick`
  Gray+200% step caps at 10 s), so actionable total OCR wait ≈ `OCR_TIMEOUT` +
  tesseract cap. Parent-death is also watched by the worker (exit 3 if
  `screenshot.sh` disappears). Numeric env vars are regex-validated and clamped
  before any arithmetic; invalid values fall back to defaults with a warning.
- **Delayed image clipboard (OCR mode)**: the image is written to the clipboard
  only as a fallback — empty OCR, total failure, or text-clipboard failure.
  Successful non-empty text writes **text only** (no image history pollution);
  a cancelled run touches no clipboard at all. `select`/`full` still write the
  image immediately. If the fallback image write itself fails, the notification
  says the screenshot was saved instead of falsely claiming the image is copied.
- **Text clipboard target**: OCR text is written with bare
  `xclip -selection clipboard` (default `UTF8_STRING` target), not
  `-t text/plain`. `-t text/plain` advertises only `TARGETS=text/plain`, so
  greenclip captures it but apps whose direct paste asks for `UTF8_STRING` see
  nothing until the entry is re-copied from the picker (`greenclip print` uses
  `UTF8_STRING`).
- **OCR HUD (Viewfinder Lock)**: `ocr-hud.c` is a native C11 + Xlib/XShape/
  Xrender + Cairo HUD compiled by `ensure_hud_bin` to
  `~/.config/i3/scripts/ocr-hud` when missing or source is newer
  (`gcc -O2 -Wall -Wextra`, `pkg-config --cflags --libs cairo-xlib x11 xext
  xrender`, `-lm`). Compile happens once in OCR mode before the selector drag
  (hidden under the frozen frame); compile failure falls back silently to no HUD
  and never aborts the screenshot. `ocr_hud_start` runs after the selector
  returns, requires
  `$work`, launches the binary detached via `setsid` with `9>&-` (never
  inherits the single-instance lock), `--x/--y/--w/--h` from `_ocr_parse_geo`
  (root pixels, negative allowed), `--crop-bmp $work/full.bmp`,
  `--ready-fifo $work/hud.ready`, `--parent-pid $$`, colour tokens from
  `_ocr_scss_color` (reading `OCR_COLORS_SCSS` / Eww `colors.scss`, invalid or
  missing → built-in defaults), and `--motion` from
  `_ocr_motion_mode` (`$XDG_STATE_HOME/desktop-motion/mode` first line `off` →
  `off`, else `on`). `ocr_hud_start` waits ≤0.5 s for the `ready` handshake;
  on timeout it kills/reaps the HUD and resets state. Only after the HUD is
  ready (or failed) does `freeze_select` hide the full-screen overlay, then crop
  and send the OCR request — so the HUD window maps above the overlay.
  The HUD window is 32-bit ARGB TrueColor depth 32, `override_redirect`, 1px
  border 0, own colormap, empty input shape (click-through, no pointer/keyboard
  grab), geometry = selection expanded by `48 * scale` on each side clamped to
  root `(0,0,DisplayWidth,DisplayHeight)` (empty intersection → HUD exits 1;
  script silently continues without HUD). `scale` = `Xft.dpi / 168.0` clamped
  `[0.75, 2.0]`, default `1.0`. It paints the cropped full-desktop BMP 1:1 inside
  the selection (frozen selection; missing crop skipped/transparent) and leaves
  outside live desktop visible; no full-screen freeze during OCR.
  **Rendering**: persistent clean rounded-rectangle frame shared with the
  selector — radius `SD_RADIUS_SM`, 2px `accent-bright@0.96` (terminal states
  shift to success/error/fg-secondary) over 4px `bg-base@0.55` keyline, plus a
  soft two-stroke glow (16px@0.10 + 8px@0.15 scaled by border alpha); frame
  inner edge aligns with the crop boundary. No inset hairline and no corner
  brackets. Active scan line only when motion on and `min(sw,sh) >= 40*scale`:
  wide (`sw >= sh*1.35`) or near-square selects top→bottom, tall selects
  left→right; 900 ms linear loop, 2px bright head + 120px fading tail, clipped
  to selection, alpha ×0.65 for huge selections (`sw>1200` or `sh>1200` or area
  >40% root); hidden/faded on terminal. Status badge circle diameter 32 px,
  placed outside selection with 8 px gap preferring top-left, trying top-right/
  bottom-left/bottom-right (≥4px root margin), falling back inside selection
  top-left with 8 px inset; never outside root/window. Active badge = dark glass
  (`bg-base` 0.88) + 1.5px accent ring + 270° rotating arc spinner (2.2px,
  round caps, radius 6px, 360°/900 ms) + center dot. Terminal icons are vector
  only (no font): SUCCESS solid `success` badge + check draw-on 160 ms (scale
  0.92→1), border shifts success; EMPTY dark badge + muted ring/icon
  `fg-secondary` (document with slash); FAILED dark badge + `error` ring/triangle
  + exclamation; CANCELLED dark badge + muted X. Terminal transition ~120 ms
  spinner/scan fade + ~160 ms icon/border colour (motion off: no animation).
  Hold defaults: success/empty 1200 ms, failed 1600 ms, cancelled 300 ms;
  `--hold-ms` overrides success/empty/cancel, `--error-hold-ms` overrides failed;
  then global fade 160 ms (0 ms and instant exit after hold when motion off).
  Motion off also hides scan line/rotation/slide/scale/check draw-on and draws a
  static frame; two frames in the same state are pixel-identical. No frame 0
  flash: crop+border+glow+badge present in first frame.
  **Signals / lifecycle**: `ocr_hud_signal STATE` maps success→SIGUSR1,
  empty→SIGUSR2, failed→SIGHUP, cancelled→SIGQUIT; it is a no-op if the HUD was
  never started/already gone, first terminal state wins (`hud_terminal=1` blocks
  later sends), and it never fails the script. HUD installs `sigaction` handlers
  before writing `ready`; `SIGTERM` exits immediately (code 0). `--parent-pid`
  is polled every ~100 ms while active; parent death before any terminal signal
  enters CANCELLED with hold 0 (quick fade/exit), but once a terminal signal was
  received parent exit does not abort the hold/fade. Normal terminal exit code
  0; bad args/startup failure code 1; bad args print usage on stderr. HUD stdout
  stays silent; diagnostics go to stderr (script redirects to `$work/hud.log`).
  `cleanup()` sends `SIGTERM` only to an active HUD (`hud_terminal != 1`); a
  terminal HUD is left running so its terminal hold/fade completes; `$work`
  removal happens after the terminal signal (crop already loaded at `ready`).
  Cancel via TERM/INT trap calls `ocr_hud_signal cancelled`, kills the worker
  group, writes no dunst toast, and exits 130. Signal helpers stay no-ops when
  the HUD was never started (e.g. compile failure / small/cancelled selection).
  There are **no new user-facing env vars** for the HUD; it uses existing
  `colors.scss`/desktop-motion state sources.
- **HUD terminal states + Chinese notifications**: progress toast is **not**
  called in the OCR main flow (`ocr_notify_start`/`ocr_notify_cancelled` remain
  defined for compatibility/tests, `ocr_notify_id` stays empty normally).
  Success is HUD-only (`ocr_hud_signal success`, no `notify-send` / no
  `文字已复制到剪贴板` toast); cancelled is HUD-only (`ocr_hud_signal cancelled`,
  no toast). Text notifications via `ocr_notify_terminal` remain only for empty
  (`未识别到文字`), failure (`文字识别失败`) and text-copy failure
  (`文字复制失败`, with `已识别文字但写入剪贴板失败` body). Copy-failure / empty /
  failure notifications still use delayed image fallback and append the
  not-installed tail line when applicable. All dynamic OCR text is
  dunst-markup-escaped (`&` first). Empty-vs-failed is tracked by engine state,
  not by text emptiness alone.
- **Not installed (both venvs missing)**: if neither the GPU nor the CPU venv
  interpreter is executable (`! -x $OCR_GPU_PYTHON && ! -x $OCR_CPU_PYTHON`;
  `OCR_GPU=off` counts only when both are missing too), RapidOCR is skipped
  silently at engine level but notices carry one tail line:
  `RapidOCR 未安装，本次由 Tesseract 代替。安装：<script_dir>/ocr-install.sh`
  (path markup-escaped). It is appended to the empty/total-failure terminal
  notification body, and to the failed-text-copy notification body after the
  copy-failure text. A successful text copy is HUD-only with no notification,
  so there is no carrier for the tail line there (and no marker is written).
  Shown at most once per `OCR_NO_VENV_WARN_TTL` (default 604800 s = 7 days):
  after the line is actually sent, `venv-missing.marker` is written
  atomically under `$OCR_STATE_DIR` and suppresses repeats while fresh
  (`OCR_NO_VENV_WARN_TTL=0` warns every time). A present-but-failing GPU venv
  (e.g. suppressed by the GPU-failure marker) never triggers this line.
  Tesseract fallback and clipboard behaviour are unchanged. Once a venv is
  installed the dual `-x` check goes false and the warning disappears by
  itself — no marker cleanup needed. (Apply-time warning is separate: see
  [Apply-time warning](#apply-time-warning-chezmoi-apply).)
- **Single instance / cancel (OCR mode)**: a `flock` (fixed fd 9) + atomic
  state file (`$OCR_LOCK_DIR/instance.{lock,state}`, pipe-delimited so work
  paths may contain spaces) records pid/work/phase/notify_id. Every child that
  can outlive the script (`xclip` clipboard owner, preload worker, `ocr-hud`,
  `freeze-overlay`) closes fd 9 (`9>&-`) so a surviving clipboard owner/HUD
  cannot keep the lock and silently block the next hotkey.
  A second hotkey during the **selection** phase is silently ignored; during the
  **OCR wait** phase it writes `$old_work/ocr.cancelled` + TERMs the old pid —
  the old instance's TERM trap first signals the HUD cancelled state
  (`ocr_hud_signal cancelled`, no toast; killing its worker group), then exits
  without tesseract fallback or any clipboard write. TERM/INT traps are
  idempotent (no recursion); normal completion releases the lock/state. The
  image-clipboard fallback runs in the parent shell (never `$(...)`), so its
  success flag and compressed temp file are visible to the notification logic
  and to `cleanup()`.

## Apply-time warning (chezmoi apply)

- **Trigger**: `.chezmoiscripts/linux/run_after_warn-rapidocr-missing.sh.tmpl`
  (template-guarded by `{{ if and .isLinux .useI3 }}`), a plain
  `run_after_*` script — deliberately **not** `run_onchange_*`/`run_once_*`,
  so it runs **after every `chezmoi apply`** (no content-change gating).
- **Condition (same as `screenshot.sh`)**: both venv interpreters must be
  non-executable to count as "not installed":
  `! -x "${OCR_GPU_PYTHON:-$HOME/.local/share/ocr/venv-gpu/bin/python}" &&
  ! -x "${OCR_CPU_PYTHON:-$HOME/.local/share/ocr/venv-cpu/bin/python}"`
  (existing `OCR_GPU_PYTHON`/`OCR_CPU_PYTHON` env overrides are honoured,
  mirroring `executable_screenshot.sh` lines 57–58 and its dual `-x` check).
  If either interpreter is executable, the script prints **nothing** — the
  warning silences itself once RapidOCR is installed; no marker cleanup.
- **Output (stderr, one line, no throttle)**: print on **every** apply while
  uninstalled (apply is not a high-frequency operation, unlike the
  screenshot tail line's 7-day throttle):
  `⚠ RapidOCR 未安装：截屏 OCR 将回退到 Tesseract。运行 ~/.config/i3/scripts/ocr-install.sh 安装`
  (path built from `$HOME`). Installed → completely silent.
- **Never fails apply**: the script only tests paths and prints; it ends
  with an explicit `exit 0` on every path (missing commands/abnormal paths
  included), so it can never make `chezmoi apply` fail.
- **Install boundary unchanged**: apply-time only warns; it never runs
  `ocr-install.sh`. Installation stays a manual step
  (`~/.config/i3/scripts/ocr-install.sh`).

## Environment variables

| Var | Default | Meaning |
|-----|---------|---------|
| `OCR_GPU` | `auto` | `auto`/`on` try GPU venv if present, `off` forces CPU |
| `OCR_CPU_PYTHON` | `~/.local/share/ocr/venv-cpu/bin/python` | CPU venv interpreter |
| `OCR_GPU_PYTHON` | `~/.local/share/ocr/venv-gpu/bin/python` | GPU venv interpreter |
| `OCR_TIMEOUT` | `15` | **total** post-request wait budget, seconds (1–120; invalid → default) |
| `OCR_GPU_TIMEOUT` | `8` | single GPU attempt cap within the total budget (1–60) |
| `OCR_FALLBACK_TESSERACT` | `1` | `0` disables tesseract fallback |
| `OCR_TESSERACT_TIMEOUT` | `8` | tesseract fallback cap in seconds (1–60; wrapped with `timeout --kill-after=2`) |
| `OCR_GPU_FAIL_TTL` | `86400` | GPU-failure marker TTL seconds, 0–604800 (`0` = always retry) |
| `OCR_NO_VENV_WARN_TTL` | `604800` | not-installed tail-line throttle seconds, 0–604800 (`0` = warn every time; invalid → default) |
| `OCR_NO_COLUMN_SORT` | unset | `1` disables column reordering |
| `OCR_CACHE_DIR` / `OCR_STATE_DIR` | `~/.cache/ocr` / `~/.local/state/ocr` | marker/state locations |
| `OCR_VENV_BASE` / `OCR_PYTHON` / `OCR_WHEELS_DIR` | install-time only | see `ocr-install.sh --help` |

No OCR HUD-specific env var was added: the HUD colour tokens come from
`${OCR_COLORS_SCSS:-~/.config/eww/styles/colors.scss}` (invalid/missing →
built-in defaults) and motion preference from
`${XDG_STATE_HOME:-~/.local/state}/desktop-motion/mode` (`off` → reduced motion,
otherwise `on`).

## GPU status

**Not installed/tested on this host.** System has no CUDA/cuDNN libraries;
`ocr-install.sh --gpu` really downloads ~1.5 GB of nvidia wheels
(`onnxruntime-gpu[cuda,cudnn]==1.32.0`) and installs them — do not run it
casually. The GPU path is implemented (provider/device gate → exit 42, `preload_dlls()` best-effort,
`cudnn_conv_algo_search=HEURISTIC`, session-provider assertion, marker + CPU
retry) and syntax-checked, but no GPU timing is claimed. To enable later:
`ocr-install.sh --gpu`, then optionally `OCR_GPU=on` for one hotkey to force it.

## Troubleshooting

- Per-run diagnostics: `$work/ocr.log` + `$work/ocr.meta.json`
  (`preload_secs`, `wait_secs`, `infer_secs`, `providers`, `mode`, `error`, `exit_code`),
  plus `$work/hud.log` (HUD stderr; usage handshake/no X errors) and
  `$work/hud.ready` (ready FIFO). The work dir is deleted by `cleanup()`; to
  inspect a failure, temporarily copy `$work` aside or re-run
  `ocr-preload.py` manually against a test image:

  ```bash
  mkdir -p /tmp/ocrtest && PY=~/.local/share/ocr/venv-cpu/bin/python
  $PY ~/.config/i3/scripts/ocr-preload.py --work-dir /tmp/ocrtest --mode cpu &
  # wait for /tmp/ocrtest/ocr.ready, then:
  printf '%s\n' /path/to/crop.png > /tmp/ocrtest/.req && mv /tmp/ocrtest/.req /tmp/ocrtest/ocr.request
  cat /tmp/ocrtest/ocr.out /tmp/ocrtest/ocr.meta.json
  ```

- venv missing/broken → run `ocr-install.sh` again (or set `OCR_CPU_PYTHON=0`-style
  off-paths don't exist: a missing CPU venv skips RapidOCR and uses tesseract;
  when **both** venvs are missing the terminal notification also carries the
  throttled `RapidOCR 未安装…` tail line — see Design notes).
- Column order wrong → try `OCR_NO_COLUMN_SORT=1`, check `meta.providers`/timings.
- HUD missing or window not showing: `ensure_hud_bin` falls back silently when
  `ocr-hud.c` is missing/compile fails (screenshot still works; check
  `pkg-config --libs cairo-xlib x11 xext xrender` and compile manually). Check
  `$work/hud.log` for HUD startup/display errors; HUD requires a depth-32 ARGB
  X visual (otherwise exits 1 silently as designed). Motion preference is read
  from `~/.local/state/desktop-motion/mode` (`off` disables scan/animation).
- No processes should remain after a hotkey: `pgrep -af 'ocr-preload|ocr-hud'`
  (a terminal HUD exits after its short hold+fade; ~1.2–1.6 s + 160 ms max).

## Verification

```bash
# Run from the chezmoi repo root (~/.local/share/chezmoi):
bash -n ~/.config/i3/scripts/screenshot.sh ~/.config/i3/scripts/ocr-install.sh
python3 -m py_compile ~/.config/i3/scripts/ocr-preload.py
python3 scripts/tests/verify-ocr-sort.py
bash scripts/tests/verify-ocr-shell.sh
bash scripts/tests/verify-ocr-hud.sh   # isolated Xvfb; artifacts in /tmp/ocr-hud-artifacts
                                      # (override OCR_HUD_ARTIFACT_DIR=...)
~/.config/i3/scripts/ocr-install.sh --help
```

`verify-ocr-hud.sh` compiles `dot_config/i3/scripts/ocr-hud.c` into a temp dir
with `-Wall -Wextra`, starts its own Xvfb (`:90`–`:99`, depth-32 ARGB) and checks
CLI (`--help`, bad args), window geometry (selection+PAD clamped),
override-redirect/depth32/empty input shape (click-through), frozen-crop pixels,
active animation vs `--motion off` pixel-identical frames, terminal
success/empty/failed/cancelled visual difference + hold/fade exit timing, small
selection and edge clamping, parent-death exit, and SIGTERM immediate exit. It
prints saved artifact PNG paths (default `/tmp/ocr-hud-artifacts`) and cleans all
Xvfb/picom/HUD processes. All paths are isolated in `/tmp` and do not use the
real desktop/clipboard.

Measured on this host (CPU, default threads): preload+first inference ≈ 3–4 s
total per cold process (import ~0.5–1 s, preloaded sessions, infer ~2–3 s),
peak RSS ≈ 450–500 MiB, exiting immediately after. See the implementation report
for the c1–c3/CER numbers from the /tmp prototypes.
