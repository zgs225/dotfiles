# voice-dictate（ASR 语音听写）

> 模型/引擎在仓库外：`~/.local/share/voice-dictate/`（chezmoi 只管入口脚本）。
> 安装/修复：`~/.local/bin/voice-dictate-install.sh`（手动执行，chezmoiscripts 永不自动跑）。

## 架构链路

```
$mod+Shift+u → ~/.local/bin/voice-dictate（toggle）
  → voice-dictate-session.py（后台 helper：ffmpeg pulse 16k mono wav 录音、
    Silero VAD 停顿分块、逐块 finalize 裁静音、写 preview.json 草稿；
    独立电平线程写 levels.json）
  → ewwstate dictate collector（0.05s 轮询 preview.json + levels.json，
    发布 dictate/dictate_bars 双 topic，按状态驱动 pill/卡片双窗口）
  → finish 时 bash 消费 .final-raw/.final-llm，否则整段回退 transcribe-cli
  → transcribe-cli（transcribe.cpp，纯 CPU）−m <MODEL> −l zh --style clean
  → L1 后处理（热词/口语规范化）→ xclip + xdotool 粘贴（焦点校验）
```

- 入口：`dot_local/bin/executable_voice-dictate` + `executable_voice-dictate-session.py`
  （+ 可选 LLM helper `executable_voice-dictate-llm`）。
- 引擎：`~/.local/share/voice-dictate/transcribe.cpp/build/bin/transcribe-cli`，无 GPU 参数纯 CPU。
- VAD：`silero-vad-v6.2-F32.gguf`，缺失时 helper/静音门控自动降级（不阻断转写）。
- HUD：eww `dictation.yuck` 双窗口 + `dictate` collector（见「HUD 双态/实时声波」）。

## HUD 双态/实时声波（方案 C）

底部居中 HUD 分两个窗口，位置都由 collector 按目标窗口所在显示器摆放
（焦点窗口 → 指针 → 主显示器兜底），纯展示、不抢焦点：

| preview.json 状态 | 窗口 | 内容 |
|---|---|---|
| `starting`/`recording` | `dictation-pill` 胶囊（560×68@168） | 12 根实时声波 + 状态标签 + 计时 + 单行 `live_tail` |
| `processing` | 同一胶囊 | 声波槽换成三点 spinner（同尺寸槽位，胶囊不跳动）+ 状态标签 + 计时 + live_tail |
| `done`/`error`/`empty`（`now < visible_until` 可见期内） | `dictation` 卡片（760×224@168） | 原卡片布局（终稿/报错/未检出语音） |
| `cancelled`/`idle`、终态过期 | 都关 | — |

- collector `dictate` 每 0.05s 轮询 `preview.json`，发布两个 topic：
  `dictate`（派生 JSON，含新增 `live_tail`：committed+tentative 空白折叠后
  取末 16 字，截断时前加省略号）与 `dictate_bars`（12 个 px 高度 JSON 数组，
  默认频谱模式为低→高频 12 带、history 模式为旧→新时间环；yuck 用
  `defpoll 50ms` + `:style min-height` 渲染，底部对齐）。
- 胶囊内声波槽固定尺寸（12 根 bar 宽 + 间隙、高 = `dictateWaveH`），
  processing 的 spinner 复用同槽位，故 pill↔spinner 切换胶囊不缩放。
- DPI token 全部来自 `.chezmoitemplates/eww-sizes` 的 `dictate*` 键：
  168 为权威帧（胶囊 560×68、圆角 34、内边距 18/12、声波高 28/地板 3、
  bar 宽 4/间隙 3、live_tail 字号 16、spinner 点 7），其它档位按 dpi/168 缩放
  （`radiusFull` 除外）；yuck 几何与 collector 的摆放共用同一组 token，
  golden 由 `scripts/tests/render-scale-matrix.sh` 冻结（94 键）。

### levels.json 契约

与 `preview.json` 同目录（`$STATE_DIR`，默认 `~/.local/state/voice-dictate/`），
helper 独立线程以 20Hz 原子写（临时文件 + `os.replace`，无 fsync，失败不影响录音）：

```json
{"schema":1,"session":"<与 preview.session 一致>","ts":<epoch 秒>,"level":0.0,"peak":0.0,"bars":[0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0],"speech":false}
```

- `bars` 恰 12 个 0..1 归一化值（helper 默认 `VD_LEVEL_BARS` 决定条数）：
  默认频谱模式为 12 个对数频段低→高（`VD_LEVEL_BAND_MINHZ`..`MAXHZ` 对数等分
  edges，默认 100…6000Hz）；`history` 模式才为旧→新 RMS 时间环（末位当前帧）。
  `level` 为平滑后标量电平，与 bars 模式无关；
  `peak` 按 0.95**(20/fps) 慢衰减。电平口径：最新 32ms 窗口 RMS → dBFS →
  `clamp((dbfs+60)/40, 0, 1)`；attack 即时跟随，release 按 decay 指数靠拢。
- `speech`（bool，门控后新增）：该帧是否被混合门控判为语音；非语音时
  `level`/`peak`/`bars` 全 0（声波贴地板），见下节。collector 目前不读此字段，
  只消费 `bars`。
- collector 仅在 `starting`/`recording` 消费它，线性映射到
  `dictateWaveFloor..dictateWaveH` px 发布 `dictate_bars`。

### 降级语义

levels 缺失 / 损坏（非 JSON、非对象）/ `schema≠1` / session 不符 /
`|now-ts| > 0.5s`（过期或超前）/ `bars` 为空或超过 64 时，一律降级全地板
（12 根 `dictateWaveFloor`），绝不抛异常、不关 HUD。长度归一化：1..12 左填 0、
>12 只留末 12（最新）。`bars` 内单个非数值/非有限项（字符串、bool、NaN/Inf、
null、对象）只降级该项为 0，其余照常钳制 0..1。processing/终态/idle 本就不消费声波，恒为地板。
门控关时（`VD_LEVEL_GATE=0`）的 `speech` 恒 false 不影响声波；门控开时非语音帧
helper 已写 0 前端无需再判。

### 语音门控（默认开，防底噪波动）

安静时底噪/风扇声也会让裸电平波动，故 `levels.json` 默认先过混合门控：
只有判为语音的帧才输出非零 `level`/`peak`/`bars`，非语音恒 0、声波贴地不抖。
转写本身不受门控影响（门控只管 HUD 电平）。

- 校准：启动后只统计有效音频帧（raw 非空、样本足够、`db > -100`；ffmpeg
  启动空读帧忽略不计），攒满 `VD_LEVEL_CALIB_MS` 对应帧数（默认 200ms、
  钳制 100..2000ms）后冻结：`floor` = 有效帧 dB 的 q25 −1.0dB，钳制
  下限 −75 dBFS、上限随模式：VAD 生效时 −45 dBFS、纯能量模式 −35 dBFS
  （VAD 在场可容忍开机即说话污染校准、防句中闪断；无 VAD 时保留 −35
  上限护噪声，熔断瞬间动态切换并钳回已追踪 floor）；等不到足够有效帧时最长等 2s，超时用已有有效帧估算、
  一帧都没有用默认 −55 dBFS。校准期输出恒 0；之后 floor 自适应：低于
  floor 快跟、低于开门线慢升，环境变吵会慢慢抬高基线。
- 能量双阈值（hysteresis）：当前帧须同时 ≥ `floor + VD_LEVEL_OPEN_DB` 且
  ≥ `VD_LEVEL_ABS_DBFS`，连续 2 帧才开门；开门后帧 ≥ `floor + VD_LEVEL_CLOSE_DB`
  （且 ≥ ABS）续杯 hangover，低于关门线且 hangover 用完才关门。
- Silero VAD 确认（模型+`transcribe-cli` 可用且 `VD_LEVEL_VAD=1` 时）：
  开门瞬间起慢线程对近窗音频跑 VAD，命中给 `VD_LEVEL_VAD_LATCH_MS` 锁存保持
  开门；起声宽限 `VD_LEVEL_ONSET_GRACE_MS`（上限 1200ms）内未被确认则强制
  关门并进入 0.5s cooldown，压住“大嗓门噪声误开”。纯音/噪声会被 VAD 判非语音，
  不驱动声波。
- VAD 失败熔断：只有 `rc≠0`/超时/spawn 异常算失败（`rc==0` 无 segment 是正常
  负结果、清零连败）；连续失败 ≥3 次（spawn `FileNotFoundError` 立即）置
  `vad_broken`、helper stderr 只记一行 `level vad broken ...` 后停止调用 VAD，
  后续自动回退纯能量门控（不强制关门），真人声声波照常工作。

降级：`VD_LEVEL_VAD=0`、VAD 模型/`VD_BIN` 缺失或已熔断 → 纯能量门控（上面双阈值）
照常生效，只是没有 VAD 二次确认/强制关门；`VD_LEVEL_GATE=0` → 完全旧裸电平
（底噪会重新让声波波动，`speech` 恒 false）。

### 频谱模式（默认）与 per-band AGC

- 仅门控开且 `speech=True` 时计算：取现有 512 点（32ms）窗加 Hann，
  做 radix-2 FFT 后对每个对数频段取带内 bin 平均功率（edges 对数等分
  `100…6000`，空带至少 1 bin 兜底），标定 `cal=-20log10(sum(hann)/2)` 使各等幅
  纯音峰值 band 增益一致（±6dB 内）；值 = `(band_dB − floor)/VD_LEVEL_BAND_SPAN_DB`
  （默认 35dB 满量程）钳 0..1，再经 release 平滑（attack 即时、release
  系数 `VD_LEVEL_BAND_REL` 默认 0.85 按 50ms 标定、按 `rel**(20/fps)` 换算）。
- 每带独立底噪 floor：初值 −65 dBFS，只在 speech 帧更新（向下快
  0.05/向上慢 0.002、按 FPS 换算），钳制 [`VD_LEVEL_BAND_FLOOR_LO`,
  `VD_LEVEL_BAND_FLOOR_HI`]（默认 −75..−40），跨语句保留；非 speech 帧
  bars 全 0 且频谱 state 重置（floor 不重置）。
- `level`/`peak` 仍为标量 RMS 平滑（语义不变）；`VD_LEVEL_GATE=0` 时频谱
  不算、bars 回旧历史环；`VD_LEVEL_BARS_MODE=history` 完全回退旧环。

### VD_LEVEL_* 环境变量（helper）

| 变量 | 默认 | 钳制/语义 |
|---|---|---|
| `VD_LEVELS` | `1` 开 | `0/false/no/off` 为关：不起电平线程、不生成 `levels.json`（HUD 声波恒地板） |
| `VD_LEVEL_FPS` | `20` | 写盘帧率，钳制 5..60 |
| `VD_LEVEL_BARS` | `12` | bars 条数（频谱带数/历史环长度），钳制 4..32；collector 会把 1..64 长度归一化到 12（短左填、长留末 12），超过 64 才整段降级全地板，改此值非 12 仍能显示（频段时间窗/带宽变） |
| `VD_LEVEL_BARS_MODE` | `spectral` | `spectral`=12 段对数频谱（默认），`history`=旧 RMS 时间环，未知值回退 spectral；`GATE=0` 时恒 history 语义 |
| `VD_LEVEL_BAND_MINHZ` | `100` | 最低频段边沿（Hz）；坏带宽（MIN≥MAX/≤0/MIN>4000/MAX>8000）整体回退默认 100/6000，调高会丢低频能量 |
| `VD_LEVEL_BAND_MAXHZ` | `6000` | 最高频段边沿（Hz）；与 MINHZ 一起判定坏带宽回退默认，调低会压高频带宽 |
| `VD_LEVEL_BAND_SPAN_DB` | `35` | 频谱满量程（dB，floor→满格），钳 10..80；调小更灵敏易饱和、调大更平缓 |
| `VD_LEVEL_BAND_FLOOR_LO` / `HI` | `-75` / `-40` | per-band floor 钳制下/上限，LO/HI 各钳 −100..−10 且强制 HI≥LO+5；逆序会被拉平 |
| `VD_LEVEL_BAND_REL` | `0.85` | 频谱 release 系数（0<v≤1，按 50ms 标定换算），非法回退 0.85；调大衰减慢、闪烁少但拖尾长 |
| `VD_LEVEL_DECAY` | `0.8` | release 保留系数，须 `0 < v ≤ 1`（非法回退 0.8）；按 50ms 帧标定，实际每帧用 `decay ** (20/fps)` 换算保时间常数一致；target=0 时即 `level *= decay_eff` |
| `VD_LEVEL_GATE` | `1` 开 | `0` 关门控恢复旧裸电平（`speech` 恒 false；非语音帧保留旧衰减语义） |
| `VD_LEVEL_OPEN_DB` | `12` | 开门 SNR 阈值（dB，相对自适应 floor），钳制 3..40；调小更灵敏、调大更抗噪 |
| `VD_LEVEL_CLOSE_DB` | `7` | 关门滞回阈值（dB），钳制 0..OPEN−1；与 OPEN 拉开防临界抖动 |
| `VD_LEVEL_HANGOVER_MS` | `350` | 开门后掉到关门线下仍保持开门的时长（按 fps 换帧），尾音不被切断 |
| `VD_LEVEL_ABS_DBFS` | `-50` | 绝对电平下限（dBFS），钳制 −90..−20；低于此绝不开门，防极安静房间底噪误开 |
| `VD_LEVEL_CALIB_MS` | `200` | 校准时长（有效帧口径，忽略 ffmpeg 启动空读帧），钳制 100..2000；等有效帧上限 2s，超时用已有帧估算/默认 floor −55。落盘 floor=q25−1.0dB，钳制下限 −75、上限 VAD 生效 −45/纯能量 −35；开头即大声仍可能抬高 floor，VAD 模式下影响较小、纯能量可调大至 2000 留够底噪样本 |
| `VD_LEVEL_VAD` | `1` 开 | Silero 确认开关；`0` 或模型缺失 → 纯能量门控 |
| `VD_LEVEL_VAD_THRESHOLD` | `0.5` | VAD 概率阈值，钳制 0..1（空/非法回退 `VD_VAD_THRESHOLD`）；调小易确认人声、也易误确认 |
| `VD_LEVEL_VAD_WINDOW_MS` | `500` | VAD 取窗时长，下限 1600 样本（100ms） |
| `VD_LEVEL_VAD_HOP_MS` | `250` | VAD 复跑间隔，下限 50ms；调小确认更快、CPU 更高 |
| `VD_LEVEL_VAD_LATCH_MS` | `750` | VAD 命中锁存时长，下限 100ms；拉长可容忍句中停顿 |
| `VD_LEVEL_ONSET_GRACE_MS` | `1000` | 未被 VAD 确认的强制关门宽限，钳制 200..1200ms；调大起声更宽容、误开停留更久 |


## 安装

```bash
~/.local/bin/voice-dictate-install.sh            # 默认：pinned clone+构建 + Q5_K_M + VAD
~/.local/bin/voice-dictate-install.sh --model Q4_K_M   # 额外下载该档（也可 Q8_0）
~/.local/bin/voice-dictate-install.sh --check    # 只读诊断（不改任何文件）
~/.local/bin/voice-dictate-install.sh --force    # 强制重建引擎
```

- 幂等：sha256 匹配跳过下载；clone 已在 pin commit 且 bin 存在跳过构建。
- 下载落临时文件、校验 sha256 通过才 `mv`；`VD_MODELS_DIR=<dir>` 可离线复用已有 GGUF（sha 须匹配 pin）。
- 系统依赖（git/cmake/gcc 或 c++/curl/sha256sum，ninja 可选）**不由脚本安装**（脚本不 sudo）：
  归 eos-bootstrap / `pacman -S git cmake gcc curl coreutils ninja`。缺哪个脚本会明确报错列出。

### 迁移到新机（快速办法）

整目录拷过去即可（模型+源码+构建产物都在里面）：

```bash
rsync -a ~/.local/share/voice-dictate/ <newhost>:~/.local/share/voice-dictate/
ssh <newhost> '~/.local/bin/voice-dictate-install.sh --check'   # 核对
```

ABI/glibc 不同的机器请在新机重跑安装脚本（构建产物不保证可移植）。

## 模型出处表（pin，集中在安装脚本顶部变量）

| 项 | 值 |
|---|---|
| transcribe.cpp repo | https://github.com/handy-computer/transcribe.cpp.git |
| pin commit | fcdf11ce393741db1bf7a84c9d3b6d74c6684866（main，2026-12-07 "Add Cohere Transcribe 2 (cohere_v2), release 0.6.0 (#318)"；工作区 clean） |
| 构建方式 | `cmake -B build -DCMAKE_BUILD_TYPE=Release -G Ninja` + `cmake --build build`（本机 CMakeCache：Ninja/Release，`build/build.ninja` 存在，bin/transcribe-cli 在位；README 构建命令同上，无 GPU 选项即纯 CPU） |
| HF 发布方 | handy-computer（GGUF 预构建）；上游检查点 CohereLabs/cohere-transcribe-2.0-nano @ f99c59783033a47d6258fc658ed64b6e5be9c2de |
| Q5_K_M（默认） | https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/main/cohere-transcribe-2.0-nano-Q5_K_M.gguf · 385788960 B · sha256 b4777c482d026ef4f9b9df26692e41abf0a214cf4324ebbee86756e97c16286f |
| Q4_K_M（可选） | …/cohere-transcribe-2.0-nano-Q4_K_M.gguf · 334728224 B · sha256 96685bb54510d43e6cd7c729d02931a232466721cc4de3cec5d5d4f3438bcf81 |
| Q8_0（可选） | …/cohere-transcribe-2.0-nano-Q8_0.gguf · 527797280 B · sha256 2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89 |
| silero-vad-v6.2-F32 | https://huggingface.co/handy-computer/silero-vad-v6.2-gguf/resolve/main/silero-vad-v6.2-F32.gguf · 1241056 B · sha256 0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6（上游 snakers4/silero-vad @ 5cd7945） |

> 出处来源：transcribe.cpp 内 `docs/models/cohere-v2.md`、`docs/models/cohere-transcribe-2.0-nano.md`、
> `docs/models/silero-vad-v6.2.md` 的下载表与 pin 段；sha256/大小为 2026-12-29 本机实测。
> pin 升级须先更新本机实测值再改脚本，禁止猜 URL/commit。

## 环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `VD_BASE` | `~/.local/share/voice-dictate` | 安装脚本的基目录；voice-dictate 内部 BASE 固定同路径（BIN/MODEL 可单独覆盖） |
| `VD_BIN` | `$BASE/transcribe.cpp/build/bin/transcribe-cli` | transcribe-cli 路径 |
| `VD_MODEL` | `$BASE/models/cohere-transcribe-2.0-nano-Q5_K_M.gguf` | 默认模型（Q4_K_M/Q8_0 需自设） |
| `VD_VAD_MODEL` | `$BASE/models/silero-vad-v6.2-F32.gguf` | VAD 模型；缺失自动降级，不阻断 |
| `VD_MODELS_DIR` | （空） | 安装脚本离线复用目录（仿 OCR_WHEELS_DIR） |
| `VD_MISSING_WARN_TTL` | `604800` | 运行时缺失桌面通知节流秒数（0=每次；非法值回退默认并告警 stderr） |
| `VD_STATE_DIR` | `~/.local/state/voice-dictate` | 状态/preview/marker 目录 |

其余运行变量（VD_LANG/VD_STYLE/VD_THREADS/VD_CHUNKED_FINAL/VD_LLM 等）见脚本头注释。

## 两层告警

1. **apply 后告警**：`.chezmoiscripts/linux/run_after_warn-voice-dictate-missing.sh.tmpl`
   —— 每次 `chezmoi apply` 检查 VD_BIN 可执行 + VD_MODEL 存在，任一缺失向 stderr 打一行
   含安装命令的告警，恒 exit 0；齐全静默。VAD 不参与判定。
2. **运行时预检**：`voice-dictate` 在开始录音前（拉起 ffmpeg/helper 之前）及
   `file`/`dry` 转写前检查 BIN/MODEL。缺失时不启动录音/转写：
   写 `preview.json` error 浮层（复用既有 preview_py 通道）并经节流的桌面通知
   （`$VD_STATE_DIR/asr-missing.marker`，原子 tmp+mv + mtime 判定，TTL 见
   `VD_MISSING_WARN_TTL`，仿 screenshot.sh 的 `_mark_no_venv_warned`）；
   同时 stdout/stderr 说明缺什么、预期路径与安装命令。已装时行为与改造前完全一致。

## 故障排查

| 症状 | 查 |
|---|---|
| 按 `Shift+u` 浮层报 ASR 未安装 | `voice-dictate-install.sh --check` 看缺 bin 还是缺模型；跑安装脚本 |
| 录完才报「转写失败」 | `~/.local/state/voice-dictate/log.txt`、`--check` 核 sha 是否被改；重跑安装（mismatch 不覆盖、报错中止） |
| sha256 mismatch | 文件损坏/被替换；删该 GGUF 后重跑安装脚本（脚本拒装 mismatch 文件） |
| VAD 不可用但能转写 | 正常降级；`--check` 确认 vad 行，缺失跑安装脚本补齐 |
| 换了 VD_MODEL 仍报旧路径 | 预检用当前环境 VD_BIN/VD_MODEL；apply 告警同理（勿混 HOME 的默认） |
| 构建失败 | 缺工具链提示看安装脚本报错；系统包走 eos-bootstrap/pacman，本脚本不 sudo |
| 胶囊不显示（只有终态卡片或都无） | 看 `$VD_STATE_DIR/preview.json` 的 `state`：`starting`/`recording`/`processing` 才开 `dictation-pill`，终态须 `now < visible_until`；再查 ewwstate daemon 是否在跑、collector 是否报错（`journalctl --user -u ewwstate` 或对应日志），以及目标窗口几何是否迟迟解析不到（collector 会延迟开窗而非开错屏） |
| 波形不动 / 全是地板 | 录音中看 `$VD_STATE_DIR/levels.json` 是否存在且 `ts` 在持续刷新、`bars` 是否 >0：不存在先查helper 是否带 `VD_LEVELS=0`（关则恒地板，属预期）；`ts` 停滞/过期多为 helper 电平线程写失败，看 helper stderr 是否只记过一次 `levels write failed`；`session` 与 `preview.json` 不一致、`levels.json` 已过期（>0.5s）、或 `bars` 为空/超 64 都会被 collector 降级全地板（`VD_LEVEL_BARS` 改到 4..32 仍在归一化范围内，不会整段降级） |
| levels.json 缺失或过期（>0.5s） | 确认录音确实在进行（电平线程随 helper 起停，结束后文件会停在旧 `ts`，属正常）：录音中仍缺失/停滞则查 `$VD_STATE_DIR` 可写性与 helper 日志；本机时钟跳变会让 `ts` 与 collector 的 `now` 差 >0.5s 而整段降级，校时后重启一次听写 |
| `VD_LEVELS=0` 排查 | 关电平只影响声波（不起线程、不写 `levels.json`），转写/卡片不受影响；临时关时静态检查/离线测试可用 `VD_LEVELS=0`，要恢复声波去掉该变量或设 `1` 后重新开始一次听写（运行中改环境变量不生效） |
| 安静时声波仍波动 | 先确认门控开（`VD_LEVEL_GATE` 未设 0）：查 `levels.json` 的 `speech` 是否恒 false 却 bars>0（门控关闭的旧裸电平）；门控开仍波动多为底噪刚好顶穿 `floor+OPEN_DB`/`ABS_DBFS`：抬 `VD_LEVEL_OPEN_DB` 或 `VD_LEVEL_ABS_DBFS`、拉长 `VD_LEVEL_CALIB_MS`（上限 2000，攒够稳态底噪样本）；风扇等稳态噪声若在校准期就在场，floor 会学到它则不波动 |
| 说话没声波 / 声波迟迟不出 | 多为门控关太紧：降 `VD_LEVEL_OPEN_DB`/`VD_LEVEL_ABS_DBFS`、缩短 `VD_LEVEL_CALIB_MS`；VAD 开时再降 `VD_LEVEL_VAD_THRESHOLD` 或拉长 `VD_LEVEL_ONSET_GRACE_MS`（上限 1200），先用 `VD_LEVEL_VAD=0` 分流是能量门控还是 VAD 确认在拦；纯音/大嗓门噪声不出波属预期（VAD 判非语音）。若只有句中闪断（短暂不出波又恢复），多为校准 floor 被污染顶高：VAD 生效时上限已降至 −45 缓解，再不行先延 `VD_LEVEL_CALIB_MS` |
| 声波正常但疑似 VAD 出问题 | 看 helper stderr 是否有 `level vad broken`：假模型/损坏 bin 会连败熔断后回退纯能量门控（声波照常、不关门），`rc==0` 无语音不算失败；熔断后想恢复 VAD 须修好模型/bin 并重启听写（运行中不重连） |
| processing 没有声波只有三点 | 正常：`processing` 不消费 levels，声波槽换三点 spinner；若一直停在 processing 不转终态，查转写本身（`log.txt`/final 回退），与波形无关 |
| 频谱柱都差不多高（像旧历史波） | 先确认模式：`VD_LEVEL_BARS_MODE` 未设 history 且 `VD_LEVEL_GATE` 未设 0（gate 关时 bars 为旧环）；频谱下稳态音各柱接近多为 per-band floor 已追平或 SPAN 太大：减小 `VD_LEVEL_BAND_SPAN_DB`、确认输入不是宽带白噪 |
| 某频段全空 / 高频段不出 | per-band floor 只在 speech 帧更新且初值 −65：该带能量低于 floor 时恒 0；降 `VD_LEVEL_BAND_FLOOR_HI` 或抬 `VD_LEVEL_BAND_SPAN_DB` 无效于此（先降 floor 上限/下限），或放宽 `VD_LEVEL_BAND_MAXHZ` 让目标频段落入带内；坏带宽（MIN≥MAX/超范围）会整体回退默认 100/6000 而非沿用坏值；实在异常可回退 `VD_LEVEL_BARS_MODE=history` 对照 |
| 频谱闪烁 | 抬大 `VD_LEVEL_BAND_REL`（衰减慢）减小 `VD_LEVEL_BAND_SPAN_DB` 反而更闪先别动；调低 `VD_LEVEL_BAND_FLOOR_HI` 稳住底噪；仍闪可回退 history 模式（旧环纯 RMS 天然平滑） |
