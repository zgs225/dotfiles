# voice-dictate（ASR 语音听写）

> 模型/引擎在仓库外：`~/.local/share/voice-dictate/`（chezmoi 只管入口脚本）。
> 安装/修复：`~/.local/bin/voice-dictate-install.sh`（手动执行，chezmoiscripts 永不自动跑）。

## 架构链路

```
$mod+Shift+u → ~/.local/bin/voice-dictate（toggle）
  → voice-dictate-session.py（后台 helper：ffmpeg pulse 16k mono wav 录音、
    Silero VAD 停顿分块、逐块 finalize 裁静音、写 preview.json 草稿）
  → finish 时 bash 消费 .final-raw/.final-llm，否则整段回退 transcribe-cli
  → transcribe-cli（transcribe.cpp，纯 CPU）−m <MODEL> −l zh --style clean
  → L1 后处理（热词/口语规范化）→ xclip + xdotool 粘贴（焦点校验）
```

- 入口：`dot_local/bin/executable_voice-dictate` + `executable_voice-dictate-session.py`
  （+ 可选 LLM helper `executable_voice-dictate-llm`）。
- 引擎：`~/.local/share/voice-dictate/transcribe.cpp/build/bin/transcribe-cli`，无 GPU 参数纯 CPU。
- VAD：`silero-vad-v6.2-F32.gguf`，缺失时 helper/静音门控自动降级（不阻断转写）。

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
