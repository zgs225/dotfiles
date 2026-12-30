#!/usr/bin/env python3
"""voice-dictate-session — 实时语音听写预览 + Cohere 复刻分块 finalize 的后台 helper（python3 stdlib only）。

职责：
- 以 ffmpeg 输出 raw s16le 16k mono 到 stdout 为标准输入（真实麦克风用 pulse
  @DEFAULT_SOURCE@；测试钩子 VD_INPUT_FILE 用 `ffmpeg -nostdin -re -i FILE ...`）。
- 持续把 PCM 攒进内存缓冲，并由独立电平线程（默认 VD_LEVELS=1）以
  VD_LEVEL_FPS（默认 20Hz）对最新 32ms 窗口算 RMS 电平、平滑后原子写
  `$STATE_DIR/levels.json`（供 eww HUD 波形渲染；不 fsync，失败不影响录音）。
  电平默认经混合门控（VD_LEVEL_GATE=1）：启动校准估自适应底噪 floor，
  仅当电平超 floor+VD_LEVEL_OPEN_DB 且超 VD_LEVEL_ABS_DBFS 时开门，活跃期
  由独立预处理 worker VAD 慢线程确认（VD_LEVEL_VAD=1 且 VAD 可用时，latch 保持
  开门；未确认超 VD_LEVEL_ONSET_GRACE_MS 强制关门压误开），非语音恒 0；
  VD_LEVEL_GATE=0 恢复旧裸电平。
  默认 VD_CHUNK_MODE=cohere：按 transcribe.cpp
  Cohere v2 longform 的固定能量切块（35s/5s context/100ms 窗、严格 < 取最早
  最小、切点为窗起点）切块——边界与整段解码内部切分逐字一致，逐片单独解码
  拼接即与整段输出一致（实测 149.6s 完全一致）。活跃块可用音频 >35s 即可
  确定切点入队（切点只取决于 [start+30s,start+35s]）；≤35s 为尾片整体。
  已切块由单个后台 worker 顺序异步解码并 finalize；已 finalize 块文本顺序
  累计为 committed，当前活跃块最近窗口预览为 tentative，原子写 preview.json。
  worker 忙时跳过预览（不积压）；预览只在 worker 空闲时跑。
  VD_CHUNK_MODE=vad 可选回退旧 VAD 停顿切块（实验用，默认不用）。
  静音裁剪 VD_SPEECH_TRIM 默认 0 关（实测会改输出）；开启时才需要 VAD，
  且仅裁块首尾、块内 gap 默认不压缩（VD_KEEP_GAP_MS=1e9）。cohere 模式不依赖
  VAD 即可 finalize。
  会话预处理 worker（VD_PREPROCESS 默认 1）：若同目录/部署位存在
  voice-dictate-preprocess.py（仓库内 executable_voice-dictate-preprocess.py），
  经 importlib 加载其 PreprocessClient；ffmpeg 启动后每会话异步 spawn 一个
  worker 子进程（helper 本进程不加载 sherpa/onnxruntime 库），VAD 与每块
  解码前 chunk 等长过滤、预览前 preview 等长过滤、关闭时 finalize 校验
  （ok=False 或 enabled 且 matches_chunks=False 则整轮 chunked 终稿作废，
  bash 整段回退）全部经该 worker RPC。worker 不可用/崩溃/超时则本会话熔断
  降级（纯能量电平门控、跳过裁剪与预处理、原始音频转写），不中途重启。
  模块缺失/导入失败/VD_PREPROCESS=0 时完全按原始音频转写（VD_PREPROCESS=0
  时 worker 仍可服务 VAD）。预处理参数经环境变量透传给 worker：
  VD_PREPROCESS_DENOISE(auto/0/1)、VD_SHARPA_LIB_DIR（别名 VD_SHERPA_LIB_DIR）、
  VD_EMBED_MODEL、VD_DENOISE_MODEL、VD_EMBED_THREADS、VD_WORK_DIR、
  VD_VAD_MODEL、VD_VAD_THRESHOLD、VD_PREPROCESS_BUDGET_S、
  VD_PREPROCESS_HELPER（显式指定模块路径），超时见 VD_VAD_TIMEOUT_S、
  VD_LEVEL_VAD_TIMEOUT_S、VD_PREPROCESS_FINALIZE_TIMEOUT_S。VD_BIN 仅用于 ASR 解码。
- 收到 SIGTERM（正常停止）时：停 ffmpeg、读完 PCM、用同一函数对剩余 PCM
  切尾并入队，等队列排空（此时不再接预览），拼出完整 raw 原子写
  `$STATE_DIR/.final-raw.txt` + `.final-raw.meta`（schema=1, ready=true…）
  后退出；bash 见 meta 就直接用终稿，不再整段重解码。SIGTERM 不杀正在进行的
  chunk finalize（信号处理只置 STOP）。
- 取消（cancel.flag 出现）时：终止当前解码子进程、丢弃音频与 final raw/meta、
  写 state=cancelled 后退出。
- 安全回退：VD_CHUNKED_FINAL=0、任一块解码失败、或整段无任何非空文本时
  不写 ready meta（不写文件），bash 回退旧整段解码，绝不静默吞字。
- 绝不写剪贴板、绝不模拟粘贴；终态 done/error/empty 仍由 bash 写。

状态契约（冻结，UI collector 依赖）：preview.json 字段/schema 不变，
helper 只写 recording/processing/cancelled（starting 由 bash 写）。

可调环境变量（默认值见 main）：
  VD_CHUNKED_FINAL=1 VD_CHUNK_MODE=cohere（cohere|vad）
  VD_CHUNK_MIN_S=8 VD_CHUNK_TARGET_S=25 VD_CHUNK_MAX_S=35（仅 vad 模式）
  VD_PAUSE_MIN_MS=300 VD_CHUNK_CHECK_S=1 VD_SPEECH_TRIM=0（默认关） VD_KEEP_GAP_MS=1e9（不压缩）
  VD_VAD_THRESHOLD=0.5（或 worker 配置值） VD_VAD_MODEL=<worker 配置路径> VD_VAD_PAD_MS=500
  VD_VAD_TIMEOUT_S=30 VD_LEVEL_VAD_TIMEOUT_S=1.5 VD_PREPROCESS_FINALIZE_TIMEOUT_S=30
  VD_FINAL_THREADS（默认 VD_THREADS 或 8）VD_PREVIEW_THREADS=4
  VD_CHUNK_TIMEOUT_S=60 VD_FINAL_TIMEOUT_S=90 VD_PREVIEW_HOP/WINDOW 同旧版。
  VD_LEVELS=1 VD_LEVEL_FPS=20（钳制 5..60） VD_LEVEL_BARS=12（钳制 4..32）
  VD_LEVEL_DECAY=0.8（0<v<=1）：每帧向 target 指数靠拢的保留系数，按
  50ms 帧标定、按实际 FPS 换算为 decay**(20/fps)；peak 按 0.95**(20/fps) 慢衰减。
  VD_LEVEL_GATE=1 VD_LEVEL_OPEN_DB=12 VD_LEVEL_CLOSE_DB=7（<OPEN） VD_LEVEL_HANGOVER_MS=350
  VD_LEVEL_ABS_DBFS=-50 VD_LEVEL_CALIB_MS=200（钳 100..2000，仅统计有效帧） VD_LEVEL_VAD=1 VD_LEVEL_VAD_THRESHOLD=0.5
  VD_LEVEL_VAD_WINDOW_MS=500 VD_LEVEL_VAD_HOP_MS=250 VD_LEVEL_VAD_LATCH_MS=750
  VD_LEVEL_ONSET_GRACE_MS=1000（上限 1200）。底噪 floor 钳 [-75,上限]，上限随模式：
  VAD 有效时 -45dBFS、纯能量降级时 -35dBFS（保护噪声安全）。
  VD_LEVEL_BARS_MODE=spectral（或 history 回退旧 RMS 历史，未知回退 spectral）
  VD_LEVEL_BAND_MINHZ=100 VD_LEVEL_BAND_MAXHZ=6000（对数等分频段；原始值无效回退默认） VD_LEVEL_BAND_SPAN_DB=35（钳 10..80）；频谱为 512 点 Hann FFT 带内 bin 平均功率（非单点 Goertzel）
  VD_LEVEL_BAND_FLOOR_LO=-75 VD_LEVEL_BAND_FLOOR_HI=-40 VD_LEVEL_BAND_REL=0.85（50ms 标定）。
"""
import argparse
import array
import atexit
import importlib.util
import inspect
import json
import math
import os
import queue
import re
import signal
import struct
import subprocess
import sys
import threading
import time
import traceback
import wave

SR = 16000  # 采样率（mono s16le）
CH = 1
SW = 2
BYTES_PER_SEC = SR * CH * SW

STOP = threading.Event()     # 收到 SIGTERM/SIGINT（正常停止；不杀 chunk finalize）
CANCEL = threading.Event()   # 取消（cancel.flag）：才终止解码孩子
EOF = threading.Event()      # ffmpeg stdout 读尽（输入文件播完 / 麦克风断开）
CURRENT_DECODE = {"proc": None}  # 当前解码子进程，仅取消时终止它


def log(msg: str) -> None:
    print(f"[voice-dictate-session] {msg}", file=sys.stderr, flush=True)


def _env_float(name: str, default: float) -> float:
    try:
        v = float(os.environ.get(name, "") or default)
        return v if v > 0 else default
    except ValueError:
        return default


def _env_int(name: str, default: int) -> int:
    try:
        v = int(os.environ.get(name, "") or default)
        return v if v > 0 else default
    except ValueError:
        return default


def _env_flag(name: str, default: bool = True) -> bool:
    """布尔环境开关：未设置用 default；"0"/"false"/"no"/"off" 为关，其余为开。"""
    raw = os.environ.get(name, None)
    if raw is None or raw == "":
        return default
    return raw.strip().lower() not in ("0", "false", "no", "off", "")


def _env_threshold(default: float = 0.5) -> float:
    try:
        v = float(os.environ.get("VD_VAD_THRESHOLD", "") or default)
    except ValueError:
        return default
    return min(1.0, max(0.0, v))


def visible_for(state: str, now: float) -> float:
    # 终态时长（与 bash preview_py/preview_transition 同步）：成功静默一闪。
    if state == "done":
        return now + 1.0
    if state == "copied":
        return now + 4.0
    if state == "error":
        return now + 5.0
    if state == "empty":
        return now + 1.5
    if state in ("cancelled", "idle"):
        return now
    return 0.0  # starting/recording/processing 持续显示


def write_preview(state_dir, *, state, committed="", tentative="", final="",
                  elapsed=0.0, error="", detail="", target_win="",
                  target_cls="", session="", visible_until=None):
    """原子写 preview.json（临时文件 + os.replace），字段齐全、字符串不为 null。

    LLM 线程与 ASR worker/主线程并发 emit 时共用同一 tmp 名（按 pid），故
    写盘段用模块级锁串行化，避免两个线程同时写同一 tmp 互相踩。
    """
    with _PREVIEW_WRITE_LOCK:
        _write_preview_unlocked(state_dir, state=state, committed=committed,
                                tentative=tentative, final=final, elapsed=elapsed,
                                error=error, detail=detail, target_win=target_win,
                                target_cls=target_cls, session=session,
                                visible_until=visible_until)


_PREVIEW_WRITE_LOCK = threading.Lock()


def _write_preview_unlocked(state_dir, *, state, committed="", tentative="", final="",
                  elapsed=0.0, error="", detail="", target_win="",
                  target_cls="", session="", visible_until=None):
    now = time.time()
    payload = {
        "schema": 1,
        "state": state or "idle",
        "committed": committed or "",
        "tentative": tentative or "",
        "final": final or "",
        "elapsed": float(elapsed or 0.0),
        "error": error or "",
        "detail": detail or "",
        "target_win": target_win or "",
        "target_cls": cls_fix(target_cls),
        "session": session or "",
        "visible_until": float(visible_until) if visible_until is not None
        else visible_for(state or "idle", now),
        "updated_at": now,
    }
    os.makedirs(state_dir, exist_ok=True)
    tmp = os.path.join(state_dir, f".preview.json.tmp.{os.getpid()}")
    target = os.path.join(state_dir, "preview.json")
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(payload, fh, ensure_ascii=False)
        fh.write("\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, target)


def cls_fix(v):
    return v or ""


def write_wav(path: str, pcm: bytes) -> None:
    """把 s16le PCM 写成 wav（临时文件 + os.replace，避免半截文件被误读）。"""
    aligned = pcm[: (len(pcm) // SW) * SW]
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    with wave.open(tmp, "wb") as wf:
        wf.setnchannels(CH)
        wf.setsampwidth(SW)
        wf.setframerate(SR)
        wf.writeframes(aligned)
    os.replace(tmp, path)


def write_text_atomic(path: str, text: str) -> None:
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(text)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)


def write_json_atomic(path: str, payload: dict) -> None:
    write_text_atomic(path, json.dumps(payload, ensure_ascii=False) + "\n")


def _write_levels_json(state_dir, session: str, level: float, peak: float,
                       bars, logged_once, speech: bool = False) -> None:
    """原子写 levels.json（紧凑 JSON + 尾随换行，无 fsync）。失败只 log 一次。

    高频（默认 20Hz）写盘：临时文件 `.levels.json.tmp.<pid>` + os.replace；
    不 fsync、不 makedirs（state_dir 已在 main 建好），任何异常吞掉。
    logged_once 为单元素 list 哨兵，线程内共享以保证只记一次。
    """
    try:
        payload = {
            "schema": 1,
            "session": session or "",
            "ts": time.time(),
            "level": round(float(level), 3),
            "peak": round(float(peak), 3),
            "bars": [round(float(b), 3) for b in bars],
            "speech": bool(speech),
        }
        tmp = os.path.join(state_dir, f".levels.json.tmp.{os.getpid()}")
        target = os.path.join(state_dir, "levels.json")
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(payload, ensure_ascii=False,
                                    separators=(",", ":")))
            fh.write("\n")
        os.replace(tmp, target)
    except Exception:
        if not logged_once[0]:
            logged_once[0] = True
            log("levels write failed (further suppressed):\n"
                + traceback.format_exc())


def _pcm_dbfs(pcm: bytes) -> float:
    """s16le PCM → RMS dBFS（无样本/静音 → -120 地板）。"""
    n = len(pcm) // SW
    if n <= 0:
        return -120.0
    a = array.array("h")
    a.frombytes(pcm[: n * SW])
    if sys.byteorder == "big":
        a.byteswap()
    acc = 0.0
    for v in a:
        x = v / 32768.0
        acc += x * x
    rms = math.sqrt(acc / n) if n else 0.0
    return 20.0 * math.log10(max(rms, 1e-6))


def _level_target_from_pcm(pcm: bytes) -> float:
    """s16le PCM → 归一化目标电平：RMS → dBFS → clamp((dbfs+60)/40, 0, 1)。

    样本不足 / 静音时 target=0（-60dBFS 地板以下钳到 0）。
    """
    n = len(pcm) // SW
    if n <= 0:
        return 0.0
    dbfs = _pcm_dbfs(pcm)
    t = (dbfs + 60.0) / 40.0
    return 0.0 if t < 0.0 else (1.0 if t > 1.0 else t)


def _band_dbfs_list(pcm: bytes, fft_plan, band_bins, cal_db: float):
    """512 点 s16le 窗 → Hann + radix-2 FFT → 每带 bin 平均功率 dB。

    fft_plan = (rev, stages, hann)：主程序预计算一次、每帧复用。
    band_bins[i] = 落在该对数频段 [edge_i, edge_{i+1}) 内的 FFT bin 列表
    （至少 1 个，由预计算兜底）；dB = 10log10(mean power) + cal_db，
    其中 cal_db = -20log10(SUM(hann)/2) 归一（纯音峰值带增益 ~+-6dB 内一致，
    见自测报告）。不足 512 样本尾部零填充；异常由调用方接管。
    """
    rev, stages, hann = fft_plan
    n = len(pcm) // SW
    a = array.array("h")
    a.frombytes(pcm[: min(n, len(hann)) * SW])
    if sys.byteorder == "big":
        a.byteswap()
    x = [0j] * len(hann)
    for i in range(min(len(a), len(hann))):
        x[i] = complex((a[i] / 32768.0) * hann[i], 0.0)
    x = [x[rev[i]] for i in range(len(hann))]
    size = 2
    for half, tw in stages:
        step = size
        for base in range(0, len(hann), step):
            for k in range(half):
                u = x[base + k]
                v = x[base + k + half] * tw[k]
                x[base + k] = u + v
                x[base + k + half] = u - v
        size *= 2
    out = []
    for bins in band_bins:
        acc = 0.0
        for k in bins:
            z = x[k]
            acc += z.real * z.real + z.imag * z.imag
        avg = acc / len(bins) if bins else 0.0
        out.append(10.0 * math.log10(max(avg, 1e-12)) + cal_db)
    return out


def longest_overlap(a: str, b: str) -> int:
    """a 的最长后缀 == b 的最长前缀 的长度（中文连续文本，无空格锚点可用）。"""
    maxk = min(len(a), len(b))
    for k in range(maxk, 0, -1):
        if a.endswith(b[:k]):
            return k
    return 0


def merge_texts(prev_full: str, window_text: str) -> str:
    """把窗口解码文本合并进已累积全文：最长后缀/前缀重叠去重后拼接（预览用）。"""
    if not window_text:
        return prev_full
    if not prev_full:
        return window_text
    if prev_full.endswith(window_text):
        return prev_full
    k = longest_overlap(prev_full, window_text)
    return prev_full + window_text[k:]


# ---------------- Cohere v2 longform 能量切块（复刻 longform.cpp，默认模式） ----------------
#
# 与 transcribe.cpp src/arch/cohere_v2/longform.cpp 严格一致：
#   chunk_size = round(35.0 * 16000) = 560000（Python round half-to-even）
#   context    = round(5.0 * 16000)  = 80000
#   window     = 1600（100ms）
#   total <= chunk_size → 单片 {0,total}
#   否则循环 idx：idx+chunk_size>=total → 尾片 {idx,total}；
#     search_start=idx+chunk_size-context（=idx+30s），search_end=min(idx+chunk_size,total)；
#     search_end<=search_start → split=idx+chunk_size；否则 split=find_split_point_energy；
#     split 钳制 [idx+1,total]；push {idx,split}；idx=split。
#   find_split_point_energy：seg_len<=window → (start+end)//2；否则 i 从 0 步长 window、
#     i < seg_len-window（严格、最后不足整窗不参与），每窗 energy=sqrt(f32(mean(f32 sq)))
#     （acc 在 double 累加、mean 转 f32、sqrt 在 f32），严格 < 取最早最小窗起点。
#   样本语义：C++ 用 float32 PCM；本地 s16 读入后按 v/32768.0 转 double 计算，
#     与 f32(v/32768 *?) 的相对序在实测 149.6s 上给出完全相同边界（见单测）。

COHERE_CHUNK_SIZE = 560000  # round(35 * 16000)
COHERE_CONTEXT = 80000      # round(5 * 16000)
COHERE_WINDOW = 1600        # 100ms @16k


def _f32(x: float) -> float:
    """把 double 舍入为 float32 再还原（复刻 C++ float mean/sqrt 语义）。"""
    return struct.unpack("<f", struct.pack("<f", x))[0]


def _pcm_f32(pcm: bytes) -> array.array:
    """s16le PCM → float 样本数组（v/32768.0，与 C++ float PCM 同序等价）。"""
    n = len(pcm) // SW
    a = array.array("h")
    a.frombytes(pcm[: n * SW])
    if sys.byteorder == "big":
        a.byteswap()
    return array.array("d", (v / 32768.0 for v in a))


def _find_split_point_energy(samples, start_idx: int, end_idx: int,
                             window: int = COHERE_WINDOW) -> int:
    """复刻 find_split_point_energy：返回最安静 100ms 窗的起始样本。"""
    seg_len = end_idx - start_idx
    if seg_len <= window:
        return (start_idx + end_idx) // 2
    min_energy = math.inf
    quietest_idx = start_idx
    upper = seg_len - window  # C++: for (i=0; i<upper; i+=window)，严格 <
    i = 0
    while i < upper:
        acc = 0.0
        base = start_idx + i
        for j in range(base, base + window):
            v = samples[j]
            acc += v * v  # f32 product 近似为 double（单测验证同序）
        energy = math.sqrt(_f32(acc / window))
        if energy < min_energy:  # 严格 <：平局保留最早窗
            min_energy = energy
            quietest_idx = base
        i += window
    return quietest_idx


def cohere_split_chunks(pcm: bytes, total_samples: int = None):
    """整段 PCM → [(start,end), ...]，逐行对齐 split_audio_chunks_energy。纯函数。"""
    total = (len(pcm) // SW) if total_samples is None else total_samples
    if total <= 0:
        return []
    if total <= COHERE_CHUNK_SIZE:
        return [(0, total)]
    samples = _pcm_f32(pcm[: total * SW])
    out = []
    idx = 0
    while idx < total:
        if idx + COHERE_CHUNK_SIZE >= total:
            out.append((idx, total))
            break
        search_start = idx + COHERE_CHUNK_SIZE - COHERE_CONTEXT
        search_end = min(idx + COHERE_CHUNK_SIZE, total)
        if search_end <= search_start:
            split = idx + COHERE_CHUNK_SIZE
        else:
            split = _find_split_point_energy(samples, search_start, search_end)
        split = max(idx + 1, min(split, total))
        out.append((idx, split))
        idx = split
    return [(s, e) for (s, e) in out if e > s]


# 别名：需求中的两种命名都可用
cohere_energy_chunks = cohere_split_chunks


def cohere_next_split(pcm: bytes, start_sample: int, avail_end: int):
    """录音中：{start_sample 起的可用音频 > chunk_size} 时确定该片切点（窗起点）。

    切点只取决于 [start+30s, start+35s]，avail 超过 start+35s 后与后续音频无关；
    可用 ≤ chunk_size 返回 None（必须是尾片整体，等 stop/EOF 收尾）。
    """
    if avail_end - start_sample <= COHERE_CHUNK_SIZE:
        return None
    samples = _pcm_f32(pcm[start_sample * SW:(start_sample + COHERE_CHUNK_SIZE) * SW])
    # samples 相对 start；搜索窗相对 [chunk_size-context, chunk_size)
    split_rel = _find_split_point_energy(samples, COHERE_CHUNK_SIZE - COHERE_CONTEXT,
                                         COHERE_CHUNK_SIZE)
    split = start_sample + split_rel
    return max(start_sample + 1, min(split, avail_end))


def join_chunk_texts(texts, lang: str = "zh") -> str:
    """各块 raw 文本按顺序拼终稿，对齐 Cohere longform 拼接语义。

    longform 原实现：语言为 zh/ja（或 auto 且 CJK 为主）时无空格直接拼，
    其余语言用空格拼（块文本先 strip 边缘空白）。其他语言当且仅当前尾与
    后首均为字母数字词字符时补一个空格（避免标点后多余空格）。与整段
    is_zh 判定保持一致（默认 zh 行为不变）。
    """
    out = ""
    _l = (lang or "zh").lower().replace("_", "-")
    is_cjk = (_l == "auto") or _l.startswith("zh") or _l.startswith("ja")
    for t in texts:
        t = (t or "").strip()
        if not t:
            continue
        if not out:
            out = t
            continue
        if not is_cjk and out[-1].isalnum() and t[0].isalnum():
            out += " " + t
        else:
            out += t
    return out


# ---------------- LLM 文本优化（渐进式，冻结契约见任务说明） ----------------
# voice-dictate-llm serve 子进程：stdin/stdout 逐行 JSON，单请求串行。
# 本节纯函数负责段构建与逐段校验；LlmClient 负责进程/队列/超时/回退，
# 不阻塞 ASR worker：worker 只把段入队，LLM 线程顺序处理并回写共享状态。

_SENT_END = "。！？!?；;\n"
_SEGMENT_MAX_CHARS = 160
_FINAL_SEGMENT_MAX_CHARS = 300
_FINAL_SEGMENT_MAX_COUNT = 2


def split_llm_segments(text: str, *, final: bool = False) -> list:
    """把一段 chunk 文本切成 LLM 请求段（纯函数，可单测）。

    优先按句末标点（。！？!?；;\n，保留标点）切；单句过长再按
    逗号/约 160 字符切（尾块 final 模式上限 300、最多 2 段）。
    strip 后非空才保留；拼接各段（strip 后按 join 语义由调用方重组）
    与原文本在语义上一致：切分只丢弃标点后的空白/换行边界空白。
    """
    t = (text or "").strip()
    if not t:
        return []
    # 尾块单请求：≤300 字整个尾块只发 1 次 improve（尾延迟优先，不拆句串行）。
    if final and len(t) <= _FINAL_SEGMENT_MAX_CHARS:
        return [t]
    max_chars = _FINAL_SEGMENT_MAX_CHARS if final else _SEGMENT_MAX_CHARS
    max_count = _FINAL_SEGMENT_MAX_COUNT if final else None
    # 第一遍：按句末标点粗切（标点留在前段尾部）。
    rough = []
    buf = ""
    for ch in t:
        buf += ch
        if ch in _SENT_END:
            rough.append(buf)
            buf = ""
    if buf.strip():
        rough.append(buf)
    elif buf:
        # 仅空白残余并入上一段尾巴（保持顺序，后续 strip 清掉）。
        if rough:
            rough[-1] += buf
        else:
            rough.append(buf)
    # 第二遍：过长段按逗号再切，仍过长按长度硬切。
    out = []
    for seg in rough:
        s = seg.strip()
        if not s:
            continue
        if len(s) <= max_chars:
            out.append(s)
            continue
        # 逗号（含全角/半角）优先切分
        parts = re.split(r"(?<=[，,、])", s)
        cur = ""
        for p in parts:
            p = p.strip()
            if not p:
                continue
            if cur and len(cur) + len(p) > max_chars:
                out.append(cur)
                cur = p
            else:
                cur = (cur + p) if cur else p
            while len(cur) > max_chars:
                out.append(cur[:max_chars])
                cur = cur[max_chars:].strip()
        if cur:
            out.append(cur)
    out = [s.strip() for s in out if s and s.strip()]
    if max_count is not None and len(out) > max_count:
        # 尾块极长（>300）：合并为最多 2 段且尽量均衡（每段约总长一半，
        # 优先在句末/标点边界处切，不硬拆句子内部）。
        total_len = sum(len(s) for s in out)
        target = (total_len + 1) // 2
        # 在段边界找最接近半程的切点。
        acc = 0
        best_i = 1
        best_diff = None
        for i in range(len(out) - 1):
            acc += len(out[i])
            diff = abs(acc - target)
            if best_diff is None or diff < best_diff:
                best_diff = diff
                best_i = i + 1
        head = "".join(out[:best_i])
        tail = "".join(out[best_i:])
        out = [s for s in (head, tail) if s]
    return out


def validate_llm_output(raw_segment: str, candidate, *, final: bool = False) -> str:
    """校验 LLM 单段返回：合法返回清洗后文本，否则返回 ""（调用方回退 raw）。

    拒绝：非字符串/空白、超长（> 原文 3 倍 + 200 且 > 500）。
    模型原样回显 raw 是合法“无需修改”：返回 txt（计 segments_ok，不降级）。
    """
    if not isinstance(candidate, str):
        return ""
    txt = candidate.strip()
    if not txt:
        return ""
    raw = (raw_segment or "").strip()
    limit = max(len(raw) * 3 + 200, 500)
    if len(txt) > limit:
        return ""
    # 回显原文 = 无需修改，合法返回（调用方计 ok，不标 degraded）。
    return txt


class LlmClient:
    """voice-dictate-llm serve 的 helper 侧客户端（单线程顺序发请求）。

    - start(): spawn 子进程（start_new_session）+ _reader 线程读 stdout
      + 发 warmup（异步排队，记录耗时）；spawn 失败静默降级（available=False）。
    - 队列任务由调用方（main 内）入队，LLM 线程顺序处理；同一时刻只发
      一个 improve，等响应（带 wall deadline）再发下一个。
    - server 卡住/坏行/中途退出：标记 unavailable，pending 全回退 raw。
    - stop(): 发 shutdown（best-effort）→ 关 stdin → 等 → SIGTERM/SIGKILL
      整个进程组，禁止残留。
    """

    def __init__(self, helper_path: str, *, session: str,
                 call_timeout_ms: int):
        self.helper_path = helper_path
        self.session = session
        self.call_timeout_ms = max(100, int(call_timeout_ms))
        self.proc = None
        self.available = False
        self.backend = ""
        self.model = ""
        self.degraded = False
        self._seq = 0
        self._lock = threading.Lock()
        self._cond = threading.Condition()
        self._pending_ids = {}   # id -> {event, result, req}
        self._stopped = False
        self._writer_lock = threading.Lock()
        self._warmup_done = threading.Event()
        self.warmup_ms = None
        self.warmup_ok = False

    # -- 进程生命周期 --------------------------------------------------
    def start(self) -> bool:
        try:
            self.proc = subprocess.Popen(
                [self.helper_path, "serve"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=None, cwd=os.getcwd(), env=os.environ.copy(),
                start_new_session=True, text=True, bufsize=1,
            )
        except (FileNotFoundError, OSError, PermissionError) as exc:
            log(f"llm spawn failed helper={self.helper_path} err={type(exc).__name__}: {exc}")
            try:
                log("llm degraded reason=spawn-failed")
            except Exception:
                pass
            self.degraded = True
            return False
        self.available = True
        log(f"llm spawn ok pid={self.proc.pid} helper={self.helper_path}")
        t = threading.Thread(target=self._reader, daemon=True, name="vd-llm-reader")
        t.start()
        return True

    def _reader(self):
        try:
            assert self.proc is not None and self.proc.stdout is not None
            for line in self.proc.stdout:
                line = line.strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except Exception:
                    self._mark_unavailable("bad-line")
                    log("llm degraded reason=bad-line")
                    continue
                if not isinstance(msg, dict):
                    self._mark_unavailable("bad-line")
                    continue
                rid = msg.get("id")
                with self._cond:
                    entry = self._pending_ids.pop(rid, None)
                    if entry is not None:
                        entry["result"] = msg
                        entry["event"].set()
                    self._cond.notify_all()
        except Exception:
            pass
        finally:
            self._mark_unavailable("eof")

    def _mark_unavailable(self, reason: str):
        with self._cond:
            if not self.available and self._stopped:
                return
            was = self.available
            self.available = False
            if was or self._pending_ids:
                self.degraded = True
                log(f"llm degraded reason={reason} pending={len(self._pending_ids)}")
            for entry in list(self._pending_ids.values()):
                entry["event"].set()
            self._cond.notify_all()

    def _send(self, payload: dict) -> bool:
        if self.proc is None or self.proc.stdin is None or self._stopped:
            return False
        line = json.dumps(payload, ensure_ascii=False)
        with self._writer_lock:
            if self._stopped or self.proc.poll() is not None:
                return False
            try:
                self.proc.stdin.write(line + "\n")
                self.proc.stdin.flush()
                return True
            except (BrokenPipeError, OSError, ValueError):
                self._mark_unavailable("write-failed")
                return False

    def request(self, payload: dict, timeout_s: float):
        """发一个请求并等响应；返回 (msg_or_None, elapsed_ms, timed_out)。

        timeout_s 为 helper 侧 wall deadline（<=0 用 call_timeout_ms）。
        单请求串行由调用线程保证（LLM worker 顺序调用本方法）。
        """
        if not self.available:
            return None, 0, False
        t0 = time.monotonic()
        with self._lock:
            self._seq += 1
            seq = self._seq
        rid = payload.get("id") or f"r{seq}"
        payload = dict(payload)
        payload["id"] = rid
        ev = threading.Event()
        entry = {"event": ev, "result": None, "req": payload}
        with self._cond:
            self._pending_ids[rid] = entry
        sent = self._send(payload)
        if not sent:
            with self._cond:
                self._pending_ids.pop(rid, None)
            return None, int((time.monotonic() - t0) * 1000), False
        wait_s = timeout_s if timeout_s and timeout_s > 0 else self.call_timeout_ms / 1000.0
        got = ev.wait(timeout=wait_s)
        elapsed = int((time.monotonic() - t0) * 1000)
        if not got:
            # 超时：摘掉 pending 并标记降级（server 此后回的迟到响应会被丢弃，id 不冲突因 seq 单调递增）。
            with self._cond:
                self._pending_ids.pop(rid, None)
            with self._cond:
                self.degraded = True
            log(f"llm timeout id={rid} wait_ms={elapsed}")
            if self.proc is not None and self.proc.poll() is None:
                # 卡住的 server 不可信：标记不可用并回收，后续段直接 raw。
                self._mark_unavailable("timeout")
                self._kill_group()
            return None, elapsed, True
        with self._cond:
            result = entry.get("result")
        return result, elapsed, False

    def warmup_async(self):
        """异步 warmup：独立线程发请求记录耗时，不阻塞主循环；失败只降级。"""
        def _run():
            t0 = time.monotonic()
            try:
                msg, elapsed, timed_out = self.request(
                    {"op": "warmup"},
                    timeout_s=self.call_timeout_ms / 1000.0 + 2.0)
                self.warmup_ms = elapsed
                if msg and msg.get("ok"):
                    self.warmup_ok = True
                    self.backend = str(msg.get("backend") or "")
                    self.model = str(msg.get("model") or "")
                    log(f"llm warmup ok ms={elapsed} backend={self.backend} model={self.model}")
                else:
                    err = (msg or {}).get("error") or "timeout" if timed_out else ((msg or {}).get("error") or "no-response")
                    log(f"llm warmup degraded ms={elapsed} timeout={timed_out} err={err}")
                    with self._cond:
                        self.degraded = True
            except Exception:
                log("llm warmup degraded err=exception:\n" + traceback.format_exc())
                with self._cond:
                    self.degraded = True
            finally:
                self._warmup_done.set()
        threading.Thread(target=_run, daemon=True, name="vd-llm-warmup").start()

    def _kill_group(self):
        proc = self.proc
        if proc is None:
            return
        try:
            pgid = os.getpgid(proc.pid)
        except Exception:
            pgid = None
        def _sig(sig):
            try:
                if pgid is not None:
                    os.killpg(pgid, sig)
                else:
                    proc.send_signal(sig)
            except (ProcessLookupError, PermissionError, OSError):
                pass
        try:
            if proc.poll() is None:
                _sig(signal.SIGTERM)
                try:
                    proc.wait(timeout=1.0)
                except subprocess.TimeoutExpired:
                    _sig(signal.SIGKILL)
                    try:
                        proc.wait(timeout=1.0)
                    except Exception:
                        pass
        except Exception:
            pass

    def stop(self):
        """优雅关闭：shutdown → 关 stdin → 等 → SIGTERM/SIGKILL 进程组。"""
        if self._stopped:
            return
        self._stopped = True
        proc = self.proc
        if proc is None:
            return
        # 先发 shutdown（best-effort），再关 stdin。
        try:
            if proc.poll() is None and proc.stdin is not None:
                with self._writer_lock:
                    try:
                        proc.stdin.write(json.dumps({"op": "shutdown"}, ensure_ascii=False) + "\n")
                        proc.stdin.flush()
                    except Exception:
                        pass
        except Exception:
            pass
        try:
            if proc.stdin is not None:
                proc.stdin.close()
        except Exception:
            pass
        try:
            proc.wait(timeout=1.5)
        except subprocess.TimeoutExpired:
            self._kill_group()
        except Exception:
            self._kill_group()
        with self._cond:
            for entry in list(self._pending_ids.values()):
                entry["event"].set()
            self._pending_ids.clear()
            self.available = False
            self._cond.notify_all()


# ---------------- 预处理 worker 客户端封装（纯函数 + RPC 熔断） ----------------

# ---- 会话预处理 worker 模块定位/加载（缺失即 None，完全降级原始转写） ----
# 注意：本 helper 只 import 模块取 PreprocessClient 并在子进程里跑 worker；
# 模块 import 不得在本进程加载 sherpa/onnxruntime 库（契约保证惰性加载）。
PP_PREPROCESS = None  # 缓存的预处理模块对象（None 表示未加载/加载失败）
PP_PREPROCESS_PATH = None
_PP_LOAD_TRIED = []


def _resolve_preprocess_module_path():
    """按候选路径定位预处理模块文件：$VD_PREPROCESS_HELPER（若设）→ 本文件
    同目录 voice-dictate-preprocess.py → 同目录
    executable_voice-dictate-preprocess.py（仓库内 chezmoi 源）→
    ~/.local/bin/voice-dictate-preprocess.py。找不到返回 None。"""
    cands = []
    env_helper = os.environ.get("VD_PREPROCESS_HELPER") or ""
    if env_helper:
        cands.append(env_helper)
    here = os.path.dirname(os.path.abspath(__file__))
    cands.append(os.path.join(here, "voice-dictate-preprocess.py"))
    cands.append(os.path.join(here, "executable_voice-dictate-preprocess.py"))
    cands.append(os.path.expanduser("~/.local/bin/voice-dictate-preprocess.py"))
    for c in cands:
        try:
            if c and os.path.isfile(c):
                return c
        except Exception:
            continue
    return None


def _load_preprocess_module():
    """按候选路径 importlib 加载预处理模块；失败返回 None（只试一次）。

    入口为 PreprocessClient（冻结契约）；
    缺失该类时由调用方按“无 worker”降级（模块仍视为已加载以便取类判断）。
    """
    global PP_PREPROCESS, PP_PREPROCESS_PATH
    if _PP_LOAD_TRIED:
        return PP_PREPROCESS
    _PP_LOAD_TRIED.append(True)
    path = _resolve_preprocess_module_path()
    if not path:
        return None
    PP_PREPROCESS_PATH = path
    try:
        spec = importlib.util.spec_from_file_location(
            "voice_dictate_preprocess", path)
        if spec is None or spec.loader is None:
            return None
        mod = importlib.util.module_from_spec(spec)
        sys.modules["voice_dictate_preprocess"] = mod
        spec.loader.exec_module(mod)
        PP_PREPROCESS = mod
        return mod
    except Exception:
        return None


def _pp_applied(info, out, expected_len):
    """预处理结果可用判定：info.applied 真、out 为 bytes、非空且等长。"""
    try:
        return (isinstance(info, dict) and bool(info.get("applied"))
                and isinstance(out, (bytes, bytearray)) and len(out) > 0
                and len(out) == expected_len)
    except Exception:
        return False


def segments_speech_seconds(segments) -> float:
    return sum(e - s for s, e in segments) / SR


def build_trimmed_pcm(pcm: bytes, segments, keep_gap_ms: float = 1e9,
                      pad_ms: float = 500.0) -> bytes:
    """按 VAD segments 裁剪/压缩静音，返回紧凑 PCM（纯函数，可单测）。

    - 去掉首段 pad 之前与尾段 pad 之后的全部静音；首段前另垫一段真实
      静音/底噪垫（源首段静音搬运，pad_ms；实测短招呼贴着音频开头时
      无前导声极易被模型误读/吞字）；
    - 相邻段之间 gap 超过 keep_gap_ms（默认 1e9=不压缩，保守保准确率——
      实测即便 1500ms 压缩也伤长段对齐/标点 CER~0.18，长停顿已由分块
      切成块边界，块内无需压缩）时才保留紧贴后段的 keep_gap_ms；
    - 每段边缘 pad_ms 向外垫（不越界、重叠段自然合并）。
    segments 为空 → 返回 b""（纯静音，调用方应跳过解码）。
    """
    total = len(pcm) // SW
    if total <= 0 or not segments:
        return b""
    keep = int(SR * keep_gap_ms / 1000.0)
    pad = int(SR * pad_ms / 1000.0)
    out = bytearray()
    last_end = None  # 已输出到的源样本位置（当前段 pad 后的 end）
    for (s, e) in segments:
        s2 = max(0, s - pad)
        e2 = min(total, e + pad)
        if e2 <= s2:
            continue
        if last_end is None:
            out += pcm[s2 * SW:e2 * SW]
        elif s2 <= last_end:
            if e2 > last_end:
                out += pcm[last_end * SW:e2 * SW]
        else:
            gap = s2 - last_end
            if gap > keep:
                out += pcm[(s2 - keep) * SW:s2 * SW]
            else:
                out += pcm[last_end * SW:s2 * SW]
            out += pcm[s2 * SW:e2 * SW]
        last_end = e2 if last_end is None else max(last_end, e2)
    # 首段紧贴音频开头（招呼贴着开头）真实底噪垫 2×pad：实测无前导声时
    # 短招呼易被模型误读/吞字，源首段真实静音搬到头部作垫（非合成零垫）。
    if segments and segments[0][0] <= 2 * pad:
        head = pcm[: min(total, 2 * pad) * SW]
        if len(head) == 2 * pad * SW:
            out = bytearray(head) + out
        else:
            return _fallback_untrimmed(pcm, segments, pad)
    return bytes(out)


def _fallback_untrimmed(pcm: bytes, segments, pad: int) -> bytes:
    """垫不可用时退回原样（绝不丢音频）。"""
    return pcm[: (len(pcm) // SW) * SW] if segments else b""


def energy_valley_cut(pcm: bytes, lo_sample: int, hi_sample: int,
                      win_ms: float = 100.0) -> int:
    """在 [lo,hi) 样本区间内找能量最低的 100ms 窗口中心样本（无合适 pause 时硬切）。

    参考 Cohere longform 长音频边界回溯找静音能量谷的做法；区间为空/过短
    时直接返回 hi。纯函数（pcm 为整段 PCM，样本下标按 SR 计）。
    """
    total = len(pcm) // SW
    lo = max(0, min(lo_sample, total))
    hi = max(lo, min(hi_sample, total))
    if hi - lo < int(SR * win_ms / 1000.0):
        return hi_sample
    win = max(1, int(SR * win_ms / 1000.0))
    best_pos, best_e = hi - win, None
    pos = lo
    while pos + win <= hi:
        seg = pcm[pos * SW:(pos + win) * SW]
        vals = struct.unpack("<%dh" % (len(seg) // SW), seg)
        e = sum(v * v for v in vals)
        if best_e is None or e < best_e:
            best_e, best_pos = e, pos
        pos += win
    return best_pos + win // 2


def choose_chunk_end(pcm: bytes, chunk_start: int, segments_abs,
                     avail_end: int, *, min_s: float, target_s: float,
                     max_s: float, pause_min_ms: float, final: bool = False):
    """决定当前块的切点（绝对样本位置），无合适切点返回 None（继续攒音/等待）。

    segments_abs：VAD 段，样本下标为从整段 PCM 起算的绝对位置（升序）。
    - 优先取达到 target 后首个 ≥pause_min 的完整静音 gap 中点；
    - 已攒满 max 仍无 target 后 pause 时，取 [min,max] 内最后一个合格 gap 中点；
    - finalize 且剩余 ≤max → avail_end（整段收尾）；
    - 攒满 max 且窗口内无合格 gap → 能量谷硬切（见 energy_valley_cut）；
    - 录音中：尾部开口静音达到 target 且已持续 ≥pause_min 时在静音前段切
      （切点仍在静音内，下一段语音留在下一块，不切词）。
    """
    min_samp = int(min_s * SR)
    tgt_samp = int(target_s * SR)
    max_samp = int(max_s * SR)
    pause = int(pause_min_ms * SR / 1000.0)
    lo = chunk_start + min_samp
    hi = chunk_start + max_samp
    tgt = chunk_start + tgt_samp
    if final and avail_end - chunk_start <= max_samp:
        return avail_end
    gaps = []  # (gap_start, gap_end, mid)
    for i in range(len(segments_abs) - 1):
        gs, ge = segments_abs[i][1], segments_abs[i + 1][0]
        if ge - gs >= pause:
            gaps.append((gs, ge, (gs + ge) // 2))
    for (_, _, mid) in gaps:
        if tgt <= mid <= hi:
            return mid
    if avail_end >= hi:
        cands = [mid for (_, _, mid) in gaps if lo <= mid <= hi]
        if cands:
            return cands[-1]
        return energy_valley_cut(pcm, max(lo, hi - 2 * SR), hi)
    if not final and segments_abs and avail_end >= tgt:
        last_end = segments_abs[-1][1]
        if last_end >= lo and avail_end - last_end >= pause:
            return min(last_end + max(pause // 2, 1), avail_end)
    return None


def _signal_handler(signum, frame):  # noqa: ARG001
    # 正常停止只置位 STOP，不杀正在进行的 chunk finalize（取消才杀，见 CANCEL）。
    STOP.set()


def main() -> int:
    ap = argparse.ArgumentParser(description="voice-dictate preview session helper")
    ap.add_argument("--session", default="")
    ap.add_argument("--wav", required=True)
    ap.add_argument("--target-win", default="")
    ap.add_argument("--target-cls", default="")
    args = ap.parse_args()

    home = os.path.expanduser("~")
    base = os.path.join(home, ".local", "share", "voice-dictate")
    state_dir = os.environ.get("VD_STATE_DIR") or os.path.join(
        home, ".local", "state", "voice-dictate")
    work_dir = os.environ.get("VD_WORK_DIR") or os.path.join(base, "work")
    bin_path = os.environ.get("VD_BIN") or os.path.join(
        base, "transcribe.cpp", "build", "bin", "transcribe-cli")
    model = os.environ.get("VD_MODEL") or os.path.join(
        base, "models", "cohere-transcribe-2.0-nano-Q5_K_M.gguf")
    # VAD 模型路径默认取预处理 worker 配置（cfg.vad_model）；仅当显式设 env 时覆盖。
    vad_model_env = os.environ.get("VD_VAD_MODEL") or ""
    vad_model = vad_model_env
    lang = os.environ.get("VD_LANG") or "zh"
    style = os.environ.get("VD_STYLE") or "clean"
    hop = _env_float("VD_PREVIEW_HOP", 2.0)
    window_sec = _env_float("VD_PREVIEW_WINDOW", 3.0)
    preview_threads = _env_int("VD_PREVIEW_THREADS", 4)
    final_threads = _env_int("VD_FINAL_THREADS", 0) or _env_int("VD_THREADS", 0) or 8
    input_file = os.environ.get("VD_INPUT_FILE") or ""
    debug = os.environ.get("VD_DEBUG", "") == "1"

    # 分块参数：默认 cohere 复刻模式（不依赖 VAD）；vad 为可选实验模式。
    chunked = _env_flag("VD_CHUNKED_FINAL", True)
    chunk_mode = (os.environ.get("VD_CHUNK_MODE") or "cohere").strip().lower()
    if chunk_mode not in ("cohere", "vad"):
        chunk_mode = "cohere"
    chunk_min = _env_float("VD_CHUNK_MIN_S", 8.0)
    chunk_max = _env_float("VD_CHUNK_MAX_S", 35.0)
    chunk_target = _env_float("VD_CHUNK_TARGET_S", 25.0)
    chunk_target = min(max(chunk_target, chunk_min), chunk_max)
    pause_min_ms = _env_float("VD_PAUSE_MIN_MS", 300.0)
    chunk_check_s = _env_float("VD_CHUNK_CHECK_S", 1.0)
    speech_trim = _env_flag("VD_SPEECH_TRIM", False)
    keep_gap_ms = _env_float("VD_KEEP_GAP_MS", 1e9)
    vad_pad_ms = _env_float("VD_VAD_PAD_MS", 500.0)
    vad_threshold = _env_threshold(0.5)
    chunk_timeout = _env_float("VD_CHUNK_TIMEOUT_S", 60.0)
    final_timeout = _env_float("VD_FINAL_TIMEOUT_S", 90.0)
    vad_timeout = _env_float("VD_VAD_TIMEOUT_S", 30.0)
    level_vad_timeout_s = _env_float("VD_LEVEL_VAD_TIMEOUT_S", 1.5)
    pp_finalize_timeout_s = _env_float("VD_PREPROCESS_FINALIZE_TIMEOUT_S", 30.0)
    pp_enabled = _env_flag("VD_PREPROCESS", True)
    # ---- 预处理 worker 探针（仅建 client 对象读 cfg，不 spawn；spawn 在 ffmpeg 后）----
    pp_mod = None
    pp_client_cls = None
    pp_cfg = None
    pp_client_holder = [None]
    pp_rpc_lock = threading.Lock()
    pp_broken = threading.Event()
    pp_ready = threading.Event()
    pp_broken_logged = [False]
    pp_started = [False]
    pp_shutdown_lock = threading.Lock()
    pp_shutdown_done = [False]
    pp_ready_was_set = [False]  # 曾 ready（区分从未就绪 vs 就绪后死亡）
    pp_readiness_thread = [None]

    def _pp_new_client():
        if pp_client_cls is None:
            return None
        try:
            return pp_client_cls(env=os.environ, log=(log if debug else None))
        except TypeError:
            try:
                return pp_client_cls()
            except Exception:
                return None
        except Exception:
            return None

    try:
        pp_mod = _load_preprocess_module()
    except Exception:
        pp_mod = None
    if pp_mod is not None:
        _cls = getattr(pp_mod, "PreprocessClient", None)
        pp_client_cls = _cls if callable(_cls) else None
    if pp_client_cls is not None:
        _probe = _pp_new_client()
        if _probe is not None:
            pp_client_holder[0] = _probe
            pp_cfg = getattr(_probe, "cfg", None)
    if pp_cfg is None and pp_mod is not None:
        _cfg_cls = getattr(pp_mod, "_Config", None)
        if callable(_cfg_cls):
            try:
                pp_cfg = _cfg_cls(os.environ)
            except Exception:
                pp_cfg = None
    def _cfg_get(_obj, _name, _default=None):
        if _obj is None:
            return _default
        if isinstance(_obj, dict):
            return _obj.get(_name, _default)
        return getattr(_obj, _name, _default)

    _cfg_vad_model = _cfg_get(pp_cfg, "vad_model", None)
    if _cfg_vad_model:
        vad_model = str(_cfg_vad_model)
    sherpa_lib_dir = ""
    if pp_cfg is not None:
        sherpa_lib_dir = str(_cfg_get(pp_cfg, "sherpa_lib_dir", "") or "")
    if not sherpa_lib_dir:
        sherpa_lib_dir = (os.environ.get("VD_SHARPA_LIB_DIR")
                          or os.environ.get("VD_SHERPA_LIB_DIR") or "")
        sherpa_lib_dir = (os.path.expanduser(sherpa_lib_dir) if sherpa_lib_dir
                          else os.path.join(base, "sherpa", "lib"))
    if not os.environ.get("VD_VAD_THRESHOLD") and pp_cfg is not None:
        _ct = _cfg_get(pp_cfg, "vad_threshold", None)
        if _ct is not None:
            try:
                vad_threshold = min(1.0, max(0.0, float(_ct)))
            except Exception:
                pass
    if not os.environ.get("VD_VAD_TIMEOUT_S") and pp_cfg is not None:
        _cto = _cfg_get(pp_cfg, "vad_timeout_s", None)
        if _cto is not None:
            try:
                _v = float(_cto)
                if _v > 0:
                    vad_timeout = _v
            except Exception:
                pass
    _cfg_timeouts = _cfg_get(pp_cfg, "timeouts", None)
    if isinstance(_cfg_timeouts, dict):
        if not os.environ.get("VD_PREPROCESS_FINALIZE_TIMEOUT_S"):
            for _k in ("finalize", "finalize_s", "pp_finalize"):
                if _cfg_timeouts.get(_k):
                    try:
                        pp_finalize_timeout_s = float(_cfg_timeouts[_k])
                    except Exception:
                        pass
                    break
    vad_available = bool(
        pp_cfg is not None and pp_client_cls is not None and vad_model
        and os.path.isfile(vad_model) and sherpa_lib_dir
        and os.path.isfile(os.path.join(sherpa_lib_dir, "libonnxruntime.so"))
        and os.path.isfile(os.path.join(sherpa_lib_dir,
                                        "libsherpa-onnx-c-api.so")))

    def _pp_exc_tuple():
        out = []
        if pp_mod is not None:
            for _n in ("RpcError", "RpcTimeout", "WorkerDied"):
                _t = getattr(pp_mod, _n, None)
                if isinstance(_t, type) and issubclass(_t, Exception):
                    out.append(_t)
        return tuple(out)

    def _pp_mark_broken(reason):
        if not pp_broken.is_set():
            pp_broken.set()
            if not pp_broken_logged[0]:
                pp_broken_logged[0] = True
                log("preprocess worker broken (%s), session degraded to "
                    "raw/energy-only (no mid-session restart)" % reason)

    def _pp_is_fatal_exc(exc):
        if isinstance(exc, _pp_exc_tuple()):
            return True
        if isinstance(exc, (TimeoutError, ConnectionError, BrokenPipeError)):
            return True
        _name = type(exc).__name__.lower()
        return any(k in _name for k in ("rpc", "timeout", "workerdied", "died"))

    def _pp_invoke(client, method, args, kw, timeout):
        fn = getattr(client, method, None)
        if not callable(fn):
            raise RuntimeError("preprocess client missing %s" % method)
        callkw = dict(kw)
        if timeout is not None:
            try:
                _params = inspect.signature(fn).parameters
            except Exception:
                _params = {}
            if ("timeout" in _params or any(
                    p.kind == inspect.Parameter.VAR_KEYWORD
                    for p in _params.values())):
                callkw.setdefault("timeout", timeout)
        return fn(*args, **callkw)

    def _pp_call(method, args=(), kw=None, timeout=None):
        """串行 RPC（状态机 worker 单进程，请求必须串行）；致命异常熔断后抛出。"""
        client = pp_client_holder[0]
        if client is None or pp_client_cls is None:
            raise RuntimeError("preprocess worker unavailable")
        if pp_broken.is_set():
            raise RuntimeError("preprocess worker broken")
        with pp_rpc_lock:
            client = pp_client_holder[0]
            if client is None or pp_broken.is_set():
                raise RuntimeError("preprocess worker unavailable")
            try:
                return _pp_invoke(client, method, args, kw or {}, timeout)
            except Exception as exc:
                if _pp_is_fatal_exc(exc):
                    _pp_mark_broken("%s:%s" % (method, type(exc).__name__))
                raise

    def _pp_vad_ex(pcm_bytes, timeout=None, threshold=None, ready_wait_s=2.0):
        """返回 (segments|None, kind)；kind ∈ ok/not_ready/dead/missing/error/broken。"""
        if not pcm_bytes:
            return None, "error"
        if pp_client_cls is None or pp_client_holder[0] is None:
            return None, "missing"
        if pp_broken.is_set():
            return None, "broken"
        if not pp_ready.is_set():
            if pp_ready.wait(max(0.0, ready_wait_s)):
                pass
            elif pp_broken.is_set():
                return None, "broken"
            else:
                return None, "not_ready"
        if pp_broken.is_set():
            return None, "broken"
        kw = {}
        if threshold is not None:
            kw["threshold"] = threshold
        try:
            segs = _pp_call("vad", (bytes(pcm_bytes),), kw, timeout=timeout)
        except Exception as exc:
            if _pp_is_fatal_exc(exc):
                _msg = str(exc).lower()
                if "died" in type(exc).__name__.lower() or "dead" in _msg:
                    return None, "dead"
                if "missing" in _msg or "not found" in _msg or "no such" in _msg:
                    return None, "missing"
                return None, "error"
            return None, "error"
        if segs is None:
            return None, "error"
        try:
            out = []
            for _s, _e in segs:
                _s, _e = int(_s), int(_e)
                if _e > _s >= 0:
                    out.append((_s, _e))
            out.sort()
            return out, "ok"
        except Exception:
            return None, "error"

    def _pp_stateful(method, pcm_bytes, ready_wait_s):
        """chunk/preview RPC；不可用/未就绪/失败返回 None（调用方降级原 PCM）。"""
        if not pp_enabled:
            return None
        if pp_client_cls is None or pp_client_holder[0] is None or pp_broken.is_set():
            return None
        if not pp_ready.is_set():
            if not pp_ready.wait(max(0.0, ready_wait_s)):
                return None
        if pp_broken.is_set():
            return None
        try:
            return _pp_call(method, (bytes(pcm_bytes),), {}, timeout=None)
        except Exception:
            if debug:
                log("preprocess %s failed, raw:" % method)
                log(traceback.format_exc())
            return None

    def _pp_ping_client(client, timeout):
        with pp_rpc_lock:
            return _pp_invoke(client, "ping", (), {}, timeout)

    def _pp_readiness_loop():
        ready_timeout = _env_float("VD_PREPROCESS_READY_TIMEOUT_S", 15.0)
        backoffs = [0.25, 0.5]
        for attempt in range(3):
            if pp_shutdown_done[0]:
                return
            if attempt > 0:
                if pp_ready.wait(backoffs[attempt - 1]):
                    return
                if pp_shutdown_done[0]:
                    return
                _old = pp_client_holder[0]
                pp_client_holder[0] = _pp_new_client()
                if _old is not None and pp_started[0]:
                    try:
                        _old.shutdown()
                    except Exception:
                        pass
                pp_started[0] = False
            client = pp_client_holder[0]
            if client is None:
                break
            try:
                if not pp_started[0]:
                    client.start()
                    pp_started[0] = True
            except Exception:
                if debug:
                    log("preprocess worker start failed attempt=%d:" % attempt)
                    log(traceback.format_exc())
                pp_started[0] = False
                continue
            try:
                _pp_ping_client(client, ready_timeout)
            except Exception:
                if debug:
                    log("preprocess worker ping failed attempt=%d:" % attempt)
                    log(traceback.format_exc())
                try:
                    client.shutdown()
                except Exception:
                    pass
                pp_started[0] = False
                if pp_client_holder[0] is client:
                    pp_client_holder[0] = None
                continue
            pp_ready.set()
            pp_ready_was_set[0] = True
            if debug:
                log("preprocess worker ready attempt=%d" % attempt)
            return
        _pp_mark_broken("worker-start-failed")

    def _pp_shutdown_client():
        with pp_shutdown_lock:
            if pp_shutdown_done[0]:
                return
            pp_shutdown_done[0] = True
        client = pp_client_holder[0]
        pp_client_holder[0] = None
        if client is not None and pp_started[0]:
            # shutdown 不抢 rpc 锁：worker 为单进程状态机，客户端 shutdown 自行
            # 处理 RPC→SIGTERM→SIGKILL 时序；当前可能有线程在等 RPC 返回，
            # 抢锁会与之死锁。已 start 才 shutdown（未 start 则靠回收）。
            try:
                client.shutdown()
            except Exception:
                if debug:
                    try:
                        log("preprocess worker shutdown failed tail=%r"
                            % (client.stderr_tail()
                               if callable(getattr(client, "stderr_tail", None))
                               else None))
                    except Exception:
                        pass
        pp_started[0] = False

    def _pp_start_worker_async():
        if pp_client_cls is None or pp_client_holder[0] is None:
            if pp_mod is not None or pp_client_cls is not None:
                _pp_mark_broken("worker-unavailable")
            else:
                pp_broken.set()
            return
        try:
            atexit.register(_pp_shutdown_client)
        except Exception:
            pass
        th = threading.Thread(target=_pp_readiness_loop, daemon=True,
                              name="vd-pp-readiness")
        pp_readiness_thread[0] = th
        th.start()

    trim_needs_vad = bool(speech_trim and vad_available)
    # ---- 实时电平（levels.json，供 eww HUD 波形；独立线程，见 reader 附近）----
    levels_on = _env_flag("VD_LEVELS", True)
    level_fps = max(5, min(60, _env_int("VD_LEVEL_FPS", 20)))
    level_bars_n = max(4, min(32, _env_int("VD_LEVEL_BARS", 12)))
    _decay_env = None
    try:
        _decay_env = float(os.environ.get("VD_LEVEL_DECAY", "") or 0.8)
    except ValueError:
        _decay_env = 0.8
    level_decay_cfg = _decay_env if (0 < _decay_env <= 1) else 0.8
    # VD_LEVEL_DECAY 按 50ms（20fps）帧标定；其他 FPS 下每帧系数等价换算：
    # decay_eff = decay ** (20/fps)，使任意帧率下时间常数一致（20fps 时原样）。
    level_decay = level_decay_cfg ** (20.0 / level_fps) if level_decay_cfg > 0 else 0.8
    level_peak_decay = 0.95 ** (20.0 / level_fps)
    # ---- 电平混合门控参数（VD_LEVEL_GATE=0 完全恢复旧裸电平）----
    _fr = float(level_fps)
    level_gate_on = _env_flag("VD_LEVEL_GATE", True)
    level_open_db = _env_float("VD_LEVEL_OPEN_DB", 12.0)
    level_open_db = max(3.0, min(40.0, level_open_db))
    level_close_db = _env_float("VD_LEVEL_CLOSE_DB", 7.0)
    level_close_db = max(0.0, min(level_open_db - 1.0, level_close_db))
    level_hangover_frames = max(1, int(round(_env_float("VD_LEVEL_HANGOVER_MS", 350.0) / 1000.0 * _fr)))
    level_abs_dbfs = max(-90.0, min(-20.0, _env_float("VD_LEVEL_ABS_DBFS", -50.0)))
    _calib_ms = _env_float("VD_LEVEL_CALIB_MS", 200.0)
    _calib_ms = max(100.0, min(2000.0, _calib_ms))
    level_calib_frames = max(2, int(round(_calib_ms / 1000.0 * _fr)))
    level_calib_max_s = 2.0  # 校准等有效帧上限时长，超时用已有/默认 floor
    level_vad_cfg = _env_flag("VD_LEVEL_VAD", True)
    try:
        level_vad_thr = float(os.environ.get("VD_LEVEL_VAD_THRESHOLD", "") or vad_threshold)
    except ValueError:
        level_vad_thr = vad_threshold
    level_vad_thr = min(1.0, max(0.0, level_vad_thr))
    level_vad_win_samps = max(1600, int(_env_float("VD_LEVEL_VAD_WINDOW_MS", 500.0) / 1000.0 * SR))
    level_vad_hop_s = max(0.05, _env_float("VD_LEVEL_VAD_HOP_MS", 250.0) / 1000.0)
    level_vad_latch_s = max(0.1, _env_float("VD_LEVEL_VAD_LATCH_MS", 750.0) / 1000.0)
    level_onset_grace_s = max(0.2, min(1.2, _env_float("VD_LEVEL_ONSET_GRACE_MS", 1000.0) / 1000.0))
    level_vad_effective = bool(level_gate_on and levels_on and level_vad_cfg and vad_available)
    # floor 上限随模式：VAD 可用时 -45（容忍 t=0 语音污染校准、避免 close 过高闪断）；
    # 纯能量降级（VAD 关/不可用）保持 -35 护噪声安全。熔断瞬间由 level_meter
    # 按 vad_eff 动态切换上限并钳回已追踪 floor。
    level_floor_hi_vad = -45.0
    level_floor_hi_energy = -35.0
    # floor 追踪速率（按 20fps 标定后按帧率换算：近似保持时间常数）
    _fs = _fr / 20.0
    level_floor_fast = 1.0 - (1.0 - 0.2) ** _fs   # db<floor 向下快
    level_floor_slow = 1.0 - (1.0 - 0.005) ** _fs  # db>floor 向上慢
    # ---- bars 模式：spectral（对数频段频谱，默认）/ history（旧 RMS 历史回退）----
    _bars_mode_raw = (os.environ.get("VD_LEVEL_BARS_MODE") or "spectral").strip().lower()
    level_bars_mode = _bars_mode_raw if _bars_mode_raw in ("spectral", "history") else "spectral"
    # 原始 min/max 无效（<=0 或 min>=max 或超合理范围）直接回退默认 100/6000，
    # 不钳成极端组合（如 8000/10 挤成单点带导致 bars 恒 0）；正常值再钳制。
    def _band_edge(name, default):
        try:
            return float(os.environ.get(name, "") or default)
        except ValueError:
            return default
    _band_lo_raw = _band_edge("VD_LEVEL_BAND_MINHZ", 100.0)
    _band_hi_raw = _band_edge("VD_LEVEL_BAND_MAXHZ", 6000.0)
    if (_band_lo_raw <= 0 or _band_hi_raw <= 0 or _band_lo_raw >= _band_hi_raw
            or _band_lo_raw > 4000.0 or _band_hi_raw > 8000.0):
        _band_lo_raw, _band_hi_raw = 100.0, 6000.0
    _band_lo = max(20.0, min(4000.0, _band_lo_raw))
    _band_hi = max(_band_lo * 1.5, min(8000.0, _band_hi_raw))
    level_band_span_db = max(10.0, min(80.0, _env_float("VD_LEVEL_BAND_SPAN_DB", 35.0)))
    _bf_lo = _env_float("VD_LEVEL_BAND_FLOOR_LO", -75.0)
    _bf_hi = _env_float("VD_LEVEL_BAND_FLOOR_HI", -40.0)
    _bf_lo = max(-100.0, min(-10.0, _bf_lo))
    _bf_hi = max(_bf_lo + 5.0, min(_bf_lo + 80.0, _bf_hi))
    level_band_floor_lo, level_band_floor_hi = _bf_lo, _bf_hi
    try:
        _rel = float(os.environ.get("VD_LEVEL_BAND_REL", "") or 0.85)
    except ValueError:
        _rel = 0.85
    if not (0 < _rel <= 1):
        _rel = 0.85
    level_band_rel = _rel ** (20.0 / _fr)
    level_band_floor_fast = 1.0 - (1.0 - 0.05) ** _fs   # 向下快（20fps 标定 0.05）
    level_band_floor_slow = 1.0 - (1.0 - 0.002) ** _fs  # 向上慢（20fps 标定 0.002）
    # 预计算（一次，每帧复用）：512 点 Hann + radix-2 FFT plan + 每带 FFT bin 列表。
    # 频段边界对数等分 edges[i]=lo*(hi/lo)^(i/N)；bin 中心频率 k*SR/512 落入
    # [edge_i, edge_{i+1}) 即归属该带（空带兜底到几何中心最近 bin，至少 1 个）。
    # dB 标定：cal = -20log10(sum(hann)/2)，使等幅纯音各带峰值增益一致（+-6dB）。
    level_hann = [0.5 - 0.5 * math.cos(2.0 * math.pi * i / (512 - 1)) for i in range(512)]
    _fft_rev = [0] * 512
    for _i in range(512):
        _r = 0
        _x = _i
        for _ in range(9):
            _r = (_r << 1) | (_x & 1)
            _x >>= 1
        _fft_rev[_i] = _r
    _fft_stages = []
    _sz = 2
    while _sz <= 512:
        _half = _sz // 2
        _fft_stages.append((_half, [complex(math.cos(-2.0 * math.pi * k / _sz),
                                            math.sin(-2.0 * math.pi * k / _sz))
                                    for k in range(_half)]))
        _sz *= 2
    level_fft_plan = (_fft_rev, _fft_stages, level_hann)
    _bw = SR / 512.0
    _edges = [_band_lo * ((_band_hi / _band_lo) ** (i / level_bars_n))
              for i in range(level_bars_n + 1)]
    level_band_bins = []
    for _bi in range(level_bars_n):
        _bins = [k for k in range(1, 257) if _edges[_bi] <= k * _bw < _edges[_bi + 1]]
        if not _bins:
            _fc = math.sqrt(_edges[_bi] * _edges[_bi + 1])
            _bins = [max(1, min(256, int(round(_fc / _bw))))]
        level_band_bins.append(_bins)
    level_band_cal = -20.0 * math.log10(max(1e-9, sum(level_hann) / 2.0))
    # cohere 模式不依赖 VAD 模型；vad 模式依赖 VAD。bin 缺失则整体回退。
    chunking_on = chunked and os.path.isfile(bin_path) and (chunk_mode == "cohere" or vad_available)

    session = args.session or f"{int(time.time())}-{os.getpid()}"
    wav_path = args.wav
    cancel_flag = os.path.join(state_dir, "cancel.flag")
    ff_pid_path = os.path.join(state_dir, "ffmpeg.pid")
    final_raw_path = os.path.join(state_dir, ".final-raw.txt")
    final_meta_path = os.path.join(state_dir, ".final-raw.meta")
    final_llm_path = os.path.join(state_dir, ".final-llm.txt")
    final_llm_meta_path = os.path.join(state_dir, ".final-llm.meta")

    # ---- LLM 开关与超时预算（VD_LLM=0 完全回归旧路径：不 spawn、不入队） ----
    llm_enabled = _env_flag("VD_LLM", True)
    llm_final_wait_ms = max(0, _env_int("VD_LLM_FINAL_WAIT_MS", 2000))
    llm_call_timeout_ms = max(100, _env_int("VD_LLM_CALL_TIMEOUT_MS", 3000))
    llm_helper_override = os.environ.get("VD_LLM_HELPER") or ""
    if llm_helper_override:
        llm_helper_path = llm_helper_override
    else:
        llm_helper_path = os.path.join(
            os.path.dirname(os.path.abspath(__file__)), "voice-dictate-llm")

    os.makedirs(state_dir, exist_ok=True)
    os.makedirs(work_dir, exist_ok=True)
    # 防御：清掉上一轮残留 final（bash start 也清）→ 本轮不写 ready 就绝无误用。
    for p in (final_raw_path, final_meta_path, final_llm_path, final_llm_meta_path):
        try:
            os.unlink(p)
        except OSError:
            pass

    signal.signal(signal.SIGTERM, _signal_handler)
    signal.signal(signal.SIGINT, _signal_handler)

    if debug:
        log(f"start session={session} wav={wav_path} hop={hop} window={window_sec} "
            f"preview_threads={preview_threads} final_threads={final_threads} "
            f"chunked={chunking_on} mode={chunk_mode} "
            f"vad={vad_model if vad_available else 'MISSING'} "
            f"trim={speech_trim and vad_available} keep_gap_ms={keep_gap_ms} input_file={input_file or '-'}")

    preview_wav = os.path.join(work_dir, f".preview-{session}.wav")
    preview_txt = os.path.join(work_dir, f".preview-{session}.txt")
    preview_err = os.path.join(work_dir, f".preview-{session}.err")

    # ---- 共享状态（worker 写、主线程读，均经 lock；emit 每次取快照）----
    lock = threading.Lock()
    shared = {
        "committed": "",      # 已 finalize 块文本（顺序 join；开 LLM 时为渐进优化展示）
        "tentative": "",      # 当前活跃块预览文本
        "chunk_start": 0,     # 当前活跃块在整段 PCM 中的起始样本
        "results": {},        # idx -> dict(text, speech_s, orig_s, trim_s, ok, ms)
        "jobs": {},           # idx -> dict(start, end)（样本）
        "failed": False,      # 任一块解码失败 → finalize 整体不可信（不写 ready）
        "speech_any": False,  # 至少一块产出非空 speech（VAD 判有语音）
        "worker_kind": None,  # 当前 worker 正在做的任务类型（chunk/preview）
        "llm_segments": {},   # global_seg_idx -> dict(chunk_idx, seg_idx, raw, opt_or_None, final)
        "llm_by_chunk": {},   # chunk_idx -> [global_seg_idx, ...]（顺序）
        "llm_seq": 0,         # 下一个全局段序号
        "llm_tail_enqueue_mono": None,  # 尾块入队时刻（final 等待预算起点）
        "llm_stopped": False,           # 预算耗尽/取消后不再接受优化结果（写终稿前冻结）
        "tail_chunk_idx": -1,           # shutdown 入队的最后一个 chunk idx（尾块单请求判定）
    }

    # ---- LLM 客户端与队列（VD_LLM=0 时两者均为 None，旧路径零影响） ----
    llm_client = LlmClient(llm_helper_path, session=session,
                           call_timeout_ms=llm_call_timeout_ms) if llm_enabled else None
    llm_thread = None
    llm_spawned = False
    if llm_enabled and llm_client is not None:
        # 与 ffmpeg 同步 spawn：spawn 失败只降级 raw，听写照常（旧行为不变）。
        # 注意：llm_worker 线程必须在 llm_worker 函数定义后启动（见 emit 附近），
        # 此处只 spawn+warmup，避免 UnboundLocalError。
        llm_spawned = llm_client.start()
        if llm_spawned:
            llm_client.warmup_async()
        else:
            log("llm unavailable, degrade to raw")
    llm_q = queue.Queue() if llm_enabled else None
    llm_cond = threading.Condition()
    llm_pending = [0]  # 队列中+in-flight 的段数（与 ASR pending 独立）
    llm_stats = {"ok": 0, "total": 0, "degraded": False,
                 "backend": "", "model": "", "elapsed_ms": 0}

    def llm_display_text_locked():
        """按 chunk 顺序组装展示 committed：每段有 opt 用 opt，否则用 raw。

        未优化（无段）时必须与旧 join_chunk_texts(raw) 完全一致：段按 chunk
        顺序、段内顺序拼；chunk 边界的非 CJK 空格规则与 join_chunk_texts
        一致（先拼 chunk 内文本，再逐 chunk join）。
        """
        chunk_texts = []
        for idx in sorted(shared["results"]):
            seg_ids = shared["llm_by_chunk"].get(idx, [])
            if seg_ids:
                parts = []
                for sid in seg_ids:
                    seg = shared["llm_segments"].get(sid)
                    if seg is None:
                        parts.append("")
                    else:
                        parts.append(seg.get("opt") or seg.get("raw") or "")
                # 段内拼接：与 join 语义一致（中文无空格、英文词间空格由 join_chunk_texts 处理单 chunk 时无空格逻辑……这里对段用与目标语言相同的 join_chunk_texts）。
                chunk_texts.append(join_chunk_texts(parts, lang))
            else:
                chunk_texts.append(shared["results"][idx].get("text", ""))
        return join_chunk_texts(chunk_texts, lang)

    def llm_previous_context_locked(exclude_sid=None, max_chars=160):
        """取前面最后约 max_chars 已展示文本（旧入队快照口径，兼容保留）。"""
        if not llm_enabled:
            return ""
        try:
            full = llm_display_text_locked()
        except Exception:
            return ""
        return full[-max_chars:] if full else ""

    def llm_previous_for_sid_locked(sid, max_chars=160):
        """动态衔接上下文：目标段之前全部已展示文本的最后 max_chars。

        必须在 shared lock 内调用（LLM worker 发请求前）。顺序与
        llm_display_text_locked 一致（chunk 升序、段序；每段 opt 优先否则
        raw；无段 chunk 用 results 原文），但只取 sid 之前的内容：
        不含当前段 raw/opt、不含后续段。前面段已由串行队列处理完时
        其 opt 在此可见（同 chunk 后续段也能拿到上段输出尾巴）。
        join 规则与 llm_display_text_locked 相同（先 chunk 内 join、再
        chunk 间 join），避免非 CJK 语言边界空格差异。
        """
        if not llm_enabled:
            return ""
        target = shared["llm_segments"].get(sid)
        if target is None:
            return ""
        t_chunk, t_seg = target.get("chunk_idx"), target.get("seg_idx", 0)
        prior_chunk_texts = []
        for idx in sorted(shared["results"]):
            if idx > t_chunk:
                break
            seg_ids = shared["llm_by_chunk"].get(idx, [])
            if idx == t_chunk:
                parts = []
                for s_id in seg_ids:
                    seg = shared["llm_segments"].get(s_id)
                    if seg is None:
                        continue
                    if seg.get("seg_idx", 0) >= t_seg:
                        break
                    parts.append(seg.get("opt") or seg.get("raw") or "")
                if parts:
                    prior_chunk_texts.append(join_chunk_texts(parts, lang))
            else:
                if seg_ids:
                    parts = []
                    for s_id in seg_ids:
                        seg = shared["llm_segments"].get(s_id)
                        parts.append((seg.get("opt") or seg.get("raw") or "") if seg else "")
                    prior_chunk_texts.append(join_chunk_texts(parts, lang))
                else:
                    prior_chunk_texts.append(shared["results"][idx].get("text", ""))
        full = join_chunk_texts(prior_chunk_texts, lang)
        if not full:
            return ""
        return full[-max_chars:] if max_chars and len(full) > max_chars else full

    def llm_enqueue_chunk(idx: int, text: str, *, final: bool = False):
        """（保留接口）把 chunk 切段入 LLM 队列。

        worker 主路径在 shared lock 内直接登记段表（见 worker chunk 分支）；
        本函数供外部/测试复用同一登记+入队逻辑。always final 尾块走单请求。
        """
        if not llm_enabled or llm_client is None:
            return
        segs = split_llm_segments(text or "", final=final)
        if not segs:
            return
        with lock:
            if shared.get("llm_stopped"):
                return
            ids = []
            for si, s in enumerate(segs):
                sid = shared["llm_seq"]
                shared["llm_seq"] += 1
                shared["llm_segments"][sid] = {
                    "chunk_idx": idx, "seg_idx": si, "raw": s,
                    "opt": None, "final": bool(final),
                }
                ids.append(sid)
            shared["llm_by_chunk"][idx] = ids
            if final and shared.get("llm_tail_enqueue_mono") is None:
                shared["llm_tail_enqueue_mono"] = time.monotonic()
            prev = llm_previous_context_locked(max_chars=160)
        with llm_cond:
            llm_stats["total"] += len(segs)
            llm_pending[0] += len(segs)
        for pos, sid in enumerate(ids):
            llm_q.put({"sid": sid, "chunk_idx": idx, "seg_idx": pos,
                       "raw": segs[pos],
                       "previous": (prev if pos == 0 else ""),
                       "final": bool(final)})
        log(f"llm enqueue chunk={idx} segs={len(segs)} final={int(final)} chars={len(text or '')}")

    def llm_worker():
        """顺序处理 LLM 队列：每段一个 improve（串行等响应再发下一段）。"""
        while True:
            try:
                job = llm_q.get(timeout=0.2)
            except queue.Empty:
                if llm_client is not None and llm_client._stopped:
                    return
                if CANCEL.is_set():
                    return
                continue
            try:
                if job is None:
                    return
                sid = job["sid"]
                raw_seg = job["raw"]
                if CANCEL.is_set():
                    continue
                with lock:
                    stopped = bool(shared.get("llm_stopped"))
                if stopped:
                    continue
                if llm_client is None or not llm_client.available:
                    continue
                # 每段 wall 超时：call_timeout 与（final 时）剩余预算取小。
                timeout_ms = llm_call_timeout_ms
                if job.get("final"):
                    with llm_cond:
                        _ = llm_cond  # 占位避免未用变量告警语义混淆
                    with lock:
                        tail_t0 = shared.get("llm_tail_enqueue_mono")
                    if tail_t0 is not None:
                        remain = llm_final_wait_ms - int((time.monotonic() - tail_t0) * 1000)
                        if remain <= 0:
                            continue
                        timeout_ms = min(timeout_ms, remain)
                # 动态 previous：发出请求时在锁内按 sid 计算（前文 opt/raw 尾 160），
                # 不依赖入队快照；job["previous"] 仅作 sid 缺失时 fallback。
                with lock:
                    try:
                        _prev_dyn = llm_previous_for_sid_locked(sid, max_chars=160)
                    except Exception:
                        _prev_dyn = job.get("previous", "") or ""
                payload = {"op": "improve", "text": raw_seg,
                           "previous": _prev_dyn,
                           "timeout_ms": int(timeout_ms),
                           "final": bool(job.get("final")),
                           "session": session}
                t0 = time.monotonic()
                msg, elapsed, timed_out = llm_client.request(
                    payload, timeout_s=max(0.05, timeout_ms / 1000.0))
                opt = ""
                degraded = False
                if timed_out:
                    degraded = True
                    log(f"llm request timeout sid={sid} ms={elapsed} final={int(bool(job.get('final')))}")
                elif msg is None:
                    degraded = True
                    log(f"llm request degraded sid={sid} ms={elapsed} reason=no-response")
                elif not msg.get("ok"):
                    degraded = True
                    log(f"llm request degraded sid={sid} ms={elapsed} err={msg.get('error') or 'not-ok'}")
                else:
                    opt = validate_llm_output(raw_seg, msg.get("text"), final=bool(job.get("final")))
                    if not opt:
                        degraded = True
                        log(f"llm request degraded sid={sid} ms={elapsed} reason=invalid-output")
                    else:
                        log(f"llm response sid={sid} ms={elapsed} backend={msg.get('backend') or ''} "
                            f"model={msg.get('model') or ''} raw_chars={msg.get('raw_chars', len(raw_seg))} "
                            f"out_chars={msg.get('out_chars', len(opt))} degraded={bool(msg.get('degraded'))}")
                        if msg.get("backend"):
                            llm_stats["backend"] = str(msg.get("backend"))
                        if msg.get("model"):
                            llm_stats["model"] = str(msg.get("model"))
                        if msg.get("degraded"):
                            degraded = True
                with llm_cond:
                    if msg and msg.get("backend"):
                        llm_stats["backend"] = str(msg.get("backend"))
                    if msg and msg.get("model"):
                        llm_stats["model"] = str(msg.get("model"))
                if opt:
                    with lock:
                        if not shared.get("llm_stopped") and not CANCEL.is_set():
                            seg = shared["llm_segments"].get(sid)
                            if seg is not None:
                                seg["opt"] = opt
                            shared["committed"] = llm_display_text_locked()
                    with llm_cond:
                        llm_stats["ok"] += 1
                    if not STOP.is_set() and not CANCEL.is_set():
                        try:
                            emit("recording", elapsed=audio_seconds(pcm_len()))
                        except Exception:
                            pass
                if degraded:
                    with llm_cond:
                        llm_stats["degraded"] = True
                llm_stats["elapsed_ms"] += int((time.monotonic() - t0) * 1000)
            except Exception:
                log("llm worker job failed:\n" + traceback.format_exc())
                with llm_cond:
                    llm_stats["degraded"] = True
            finally:
                with llm_cond:
                    llm_pending[0] = max(0, llm_pending[0] - 1)
                    llm_cond.notify_all()
                try:
                    llm_q.task_done()
                except Exception:
                    pass

    def llm_wait_drained(deadline_mono: float) -> bool:
        with llm_cond:
            while llm_pending[0] > 0:
                remain = deadline_mono - time.monotonic()
                if remain <= 0:
                    return False
                llm_cond.wait(timeout=min(remain, 0.05))
            return True

    def llm_freeze_and_collect():
        """冻结优化结果并收集终稿文本与统计（shutdown 尾预算到期后调用）。"""
        with lock:
            shared["llm_stopped"] = True
            text = llm_display_text_locked() if llm_enabled else ""
            segs_total = len(shared["llm_segments"])
            segs_ok = sum(1 for s in shared["llm_segments"].values() if s.get("opt"))
            if llm_client is not None:
                backend = llm_client.backend or llm_stats.get("backend", "")
                model = llm_client.model or llm_stats.get("model", "")
                degraded = bool(llm_client.degraded or llm_stats.get("degraded"))
                warmup_ms = llm_client.warmup_ms
            else:
                backend = llm_stats.get("backend", "")
                model = llm_stats.get("model", "")
                degraded = bool(llm_stats.get("degraded"))
                warmup_ms = None
            total = llm_stats.get("total", segs_total)
            ok = llm_stats.get("ok", segs_ok)
            elapsed = llm_stats.get("elapsed_ms", 0)
        return {"text": text, "segments_total": total, "segments_ok": ok,
                "backend": backend, "model": model, "degraded": degraded,
                "elapsed_ms": elapsed, "warmup_ms": warmup_ms}

    def llm_shutdown_client():
        if llm_client is not None:
            try:
                llm_client.stop()
            except Exception:
                pass

    def emit(state, elapsed=0.0, **kw):
        with lock:
            com, ten = shared["committed"], shared["tentative"]
        write_preview(state_dir, state=state, committed=com, tentative=ten,
                      elapsed=elapsed, target_win=args.target_win,
                      target_cls=args.target_cls, session=session, **kw)

    # llm_worker 已定义：现在启动 LLM 工作线程（spawn/warmup 已在上方完成）。
    if llm_enabled and llm_spawned:
        llm_thread = threading.Thread(target=llm_worker, daemon=True,
                                      name="vd-llm-worker")
        llm_thread.start()

    try:
        emit("recording", elapsed=0.0)
    except Exception:
        log("initial preview write failed:\n" + traceback.format_exc())

    # ---- 启动 ffmpeg：stdout = raw s16le 16k mono ----
    if input_file:
        ff_cmd = ["ffmpeg", "-nostdin", "-re", "-i", input_file,
                  "-ar", "16000", "-ac", "1", "-f", "s16le", "-"]
    else:
        ff_cmd = ["ffmpeg", "-nostdin", "-f", "pulse", "-i", "@DEFAULT_SOURCE@",
                  "-ar", "16000", "-ac", "1", "-f", "s16le", "-"]
    ff_log_path = os.path.join(work_dir, f".ffmpeg-{session}.log")
    ff_log = open(ff_log_path, "ab")
    try:
        ff = subprocess.Popen(ff_cmd, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=ff_log)
    except FileNotFoundError:
        log("ffmpeg not found")
        try:
            write_wav(wav_path, b"")
        except Exception:
            pass
        try:
            write_preview(state_dir, state="error", error="ffmpeg 不可用",
                          target_win=args.target_win, target_cls=args.target_cls,
                          session=session)
        except Exception:
            pass
        try:
            _pp_shutdown_client()
        except Exception:
            pass
        return 1

    _pp_start_worker_async()
    if debug:
        log(f"preprocess enabled={pp_enabled} vad_available={vad_available} "
            f"client={'yes' if pp_client_cls is not None else 'no'} "
            f"vad_model={vad_model or '-'} sherpa_lib_dir={sherpa_lib_dir or '-'}")

    try:
        with open(ff_pid_path, "w", encoding="utf-8") as fh:
            fh.write(str(ff.pid))
    except OSError:
        pass

    pcm = bytearray()
    pcm_lock = threading.Lock()

    def reader():
        try:
            fd = ff.stdout.fileno()
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                with pcm_lock:
                    pcm.extend(chunk)
        except (OSError, ValueError):
            pass
        finally:
            EOF.set()

    reader_thread = threading.Thread(target=reader, daemon=True)
    reader_thread.start()

    def pcm_len() -> int:
        with pcm_lock:
            return len(pcm)

    def pcm_snapshot() -> bytes:
        with pcm_lock:
            return bytes(pcm)

    def pcm_slice(start_samp: int, end_samp: int) -> bytes:
        with pcm_lock:
            return bytes(pcm[start_samp * SW:end_samp * SW])

    # ---- 实时电平线程（独立于 reader；只取最新 32ms 窗口，不整段拷贝）----
    LEVEL_WIN_SAMPS = 512  # 32ms @16k
    level_stop = threading.Event()
    level_thread = None
    level_vad_thread = None
    level_logged_once = [False]
    level_gate_lock = threading.Lock()
    level_gate_shared = {"latch_until": 0.0, "active_gen": 0,
                         "vad_calls": 0, "vad_hits": 0, "vad_fails": 0,
                         "vad_broken": False,
                         "active": False, "active_since": 0.0, "proc": None}
    level_vad_wake = threading.Event()

    def level_vad_confirm_loop():
        logged_broken = [False]

        def _trip_level_broken(reason):
            with level_gate_lock:
                level_gate_shared["vad_broken"] = True
            if not logged_broken[0]:
                logged_broken[0] = True
                log("level vad broken (%s), fall back to energy gate only" % reason)

        while not level_stop.is_set():
            with level_gate_lock:
                is_active = level_gate_shared["active"]
                gen = level_gate_shared["active_gen"]
                broken = level_gate_shared.get("vad_broken", False)
            if broken or pp_broken.is_set():
                if pp_broken.is_set() and not broken:
                    _trip_level_broken("worker-broken")
                level_vad_wake.wait(timeout=0.05)
                level_vad_wake.clear()
                continue
            if not is_active:
                level_vad_wake.wait(timeout=0.05)
                level_vad_wake.clear()
                continue
            t0 = time.monotonic()
            try:
                total = pcm_len() // SW
                if total >= 1600:
                    start_s = max(0, total - level_vad_win_samps)
                    seg_pcm = pcm_slice(start_s, total)
                    if seg_pcm:
                        with level_gate_lock:
                            level_gate_shared["vad_calls"] += 1
                        segs, kind = _pp_vad_ex(
                            seg_pcm, timeout=level_vad_timeout_s,
                            threshold=level_vad_thr, ready_wait_s=0.0)
                        if kind == "ok":
                            with level_gate_lock:
                                level_gate_shared["vad_fails"] = 0
                                if segs and level_gate_shared["active"] and level_gate_shared["active_gen"] == gen:
                                    level_gate_shared["latch_until"] = time.monotonic() + level_vad_latch_s
                                    level_gate_shared["vad_hits"] += 1
                        elif kind == "not_ready":
                            pass  # worker still loading; readiness retry handles it
                        elif kind in ("dead", "missing", "broken"):
                            with level_gate_lock:
                                level_gate_shared["vad_fails"] += 1
                            if not level_stop.is_set():
                                _trip_level_broken(kind)
                        else:
                            with level_gate_lock:
                                level_gate_shared["vad_fails"] += 1
                                _f = level_gate_shared["vad_fails"]
                            if _f >= 3 and not level_stop.is_set():
                                _trip_level_broken("3+ failures")
            except Exception:
                with level_gate_lock:
                    level_gate_shared["vad_fails"] += 1
                    _f = level_gate_shared["vad_fails"]
                if _f >= 3 and not level_stop.is_set():
                    _trip_level_broken("exception")
                if not logged_broken[0] and debug:
                    log("level vad confirm failed:\n" + traceback.format_exc())
            wait_s = max(0.01, level_vad_hop_s - (time.monotonic() - t0))
            level_vad_wake.wait(timeout=wait_s)
            level_vad_wake.clear()

    def level_meter():
        interval = 1.0 / level_fps
        bars = [0.0] * level_bars_n
        level = 0.0
        peak = 0.0
        calib_dbs = []
        calib_start_mono = time.monotonic()
        # spectral bars 状态：state 随非 speech 重置，floor 跨语句保留
        band_state = [0.0] * level_bars_n
        band_floor = [-65.0] * level_bars_n
        floor_db = None
        active = False
        active_gen = 0
        active_since = 0.0
        hold_left = 0
        open_streak = 0
        cooldown_until = 0.0
        next_tick = time.monotonic()
        while not level_stop.is_set():
            speech = False
            try:
                total = pcm_len() // SW
                raw = pcm_slice(total - LEVEL_WIN_SAMPS, total) if total > 0 else b""
                db = _pcm_dbfs(raw) if raw else -120.0
                raw_target = _level_target_from_pcm(raw) if raw else 0.0
                # 动态 VAD 有效性：熔断后回退纯能量（不 force close）
                with level_gate_lock:
                    vad_broken_now = bool(level_gate_shared.get("vad_broken", False) or pp_broken.is_set())
                    latch_until = level_gate_shared["latch_until"]
                vad_eff = bool(level_vad_effective and not vad_broken_now)
                floor_hi = level_floor_hi_vad if vad_eff else level_floor_hi_energy

                def _clamp_floor(x):
                    return max(-75.0, min(floor_hi, x))
                if not level_gate_on:
                    target = raw_target
                elif floor_db is None:
                    # 校准：只统计真实有效帧（样本足够且 db>-100），无效帧不计
                    valid = bool(raw) and total >= LEVEL_WIN_SAMPS // 2 and db > -100.0
                    if valid:
                        calib_dbs.append(db)
                    now_mono_c = time.monotonic()
                    enough = len(calib_dbs) >= level_calib_frames
                    timed_out = (now_mono_c - calib_start_mono) >= level_calib_max_s
                    if enough or timed_out:
                        if calib_dbs:
                            srt = sorted(calib_dbs)
                            q25 = srt[max(0, int(0.25 * (len(srt) - 1)))]
                            floor_db = _clamp_floor(q25 - 1.0)
                        else:
                            floor_db = -55.0
                    target = 0.0
                else:
                    # 熔断切换等情形下把已追踪 floor 钳回当前模式上限
                    floor_db = _clamp_floor(floor_db)
                    now_mono = time.monotonic()
                    latch_valid = now_mono < latch_until
                    if active:
                        if (vad_eff and not latch_valid
                                and (now_mono - active_since) > level_onset_grace_s):
                            active = False
                            hold_left = 0
                            open_streak = 0
                            cooldown_until = now_mono + 0.5
                            with level_gate_lock:
                                level_gate_shared["active"] = False
                                level_gate_shared["latch_until"] = 0.0
                            if db < floor_db:
                                floor_db = _clamp_floor(floor_db + (db - floor_db) * level_floor_fast)
                        else:
                            if db < floor_db:
                                floor_db = _clamp_floor(floor_db + (db - floor_db) * level_floor_fast)
                            if db >= floor_db + level_close_db and db >= level_abs_dbfs:
                                hold_left = level_hangover_frames
                            elif hold_left > 0:
                                hold_left -= 1
                            if hold_left <= 0 and db < floor_db + level_close_db:
                                active = False
                                open_streak = 0
                                with level_gate_lock:
                                    level_gate_shared["active"] = False
                                    level_gate_shared["latch_until"] = 0.0
                    else:
                        if db < floor_db:
                            floor_db = _clamp_floor(floor_db + (db - floor_db) * level_floor_fast)
                        elif db < floor_db + level_open_db:
                            floor_db = _clamp_floor(floor_db + (db - floor_db) * level_floor_slow)
                        if now_mono < cooldown_until:
                            open_streak = 0
                        elif db >= floor_db + level_open_db and db >= level_abs_dbfs:
                            open_streak += 1
                            if open_streak >= 2:
                                active = True
                                active_gen += 1
                                active_since = now_mono
                                hold_left = level_hangover_frames
                                open_streak = 0
                                with level_gate_lock:
                                    level_gate_shared["active"] = True
                                    level_gate_shared["active_gen"] = active_gen
                                    level_gate_shared["active_since"] = now_mono
                                if not vad_broken_now:
                                    level_vad_wake.set()
                        else:
                            open_streak = 0
                    if active and (not vad_eff or latch_valid):
                        target = raw_target
                        speech = True
                    else:
                        target = 0.0
                        speech = False
                if target >= level:
                    level = target
                else:
                    level = target + (level - target) * level_decay
                level = min(1.0, max(0.0, level))
                if not level_gate_on:
                    peak = max(level, peak * level_peak_decay)
                elif speech:
                    peak = max(level, peak * level_peak_decay)
                else:
                    peak = 0.0
                    level = 0.0
                    bars = [0.0] * level_bars_n
                peak = min(1.0, max(0.0, peak))
                # bars 输出：GATE 关或 history 模式走旧 RMS 历史；spectral 仅 speech 帧算频谱
                if level_gate_on and level_bars_mode == "spectral":
                    if speech:
                        try:
                            bdbs = _band_dbfs_list(raw, level_fft_plan,
                                                   level_band_bins, level_band_cal)
                            vals = []
                            for bi in range(level_bars_n):
                                bdb = bdbs[bi]
                                fl = band_floor[bi]
                                if bdb < fl:
                                    fl = fl + (bdb - fl) * level_band_floor_fast
                                else:
                                    fl = fl + (bdb - fl) * level_band_floor_slow
                                fl = max(level_band_floor_lo,
                                         min(level_band_floor_hi, fl))
                                band_floor[bi] = fl
                                v = (bdb - fl) / level_band_span_db
                                v = 0.0 if v < 0.0 else (1.0 if v > 1.0 else v)
                                st = band_state[bi]
                                st = v if v >= st else v + (st - v) * level_band_rel
                                band_state[bi] = st
                                vals.append(st)
                            bars = vals
                        except Exception:
                            if not level_logged_once[0]:
                                level_logged_once[0] = True
                                log("spectral bars failed:\n" + traceback.format_exc())
                            band_state = [0.0] * level_bars_n
                            bars = [0.0] * level_bars_n
                    else:
                        band_state = [0.0] * level_bars_n
                        bars = [0.0] * level_bars_n
                else:
                    bars.append(level)
                    if len(bars) > level_bars_n:
                        del bars[0]
                _write_levels_json(state_dir, session, level, peak, bars,
                                   level_logged_once, speech=bool(speech))
            except Exception:
                if not level_logged_once[0]:
                    level_logged_once[0] = True
                    log("level meter frame failed:\n" + traceback.format_exc())
            next_tick += interval
            wait_s = next_tick - time.monotonic()
            if wait_s <= 0:
                if wait_s < -interval:
                    next_tick = time.monotonic()
                wait_s = 0.0
            if level_stop.wait(wait_s):
                break

    if levels_on:
        level_thread = threading.Thread(target=level_meter, daemon=True,
                                        name="vd-level-meter")
        level_thread.start()
        if level_vad_effective:
            level_vad_thread = threading.Thread(target=level_vad_confirm_loop,
                                                daemon=True, name="vd-level-vad")
            level_vad_thread.start()

    def stop_level_meter():
        level_stop.set()
        level_vad_wake.set()
        for th in (level_thread, level_vad_thread):
            if th is not None:
                try:
                    th.join(timeout=0.5)
                except Exception:
                    pass

    def audio_seconds(nbytes: int) -> float:
        return (nbytes // SW) / SR

    # ---- 子进程解码 / VAD（worker 线程内调用；取消时终止当前孩子）----
    tmp_seq = [0]

    def next_tmp(tag: str) -> str:
        tmp_seq[0] += 1
        return os.path.join(work_dir, f".{tag}-{session}-{tmp_seq[0]}")

    def run_transcribe(wav_path_in: str, txt_path: str, threads: int,
                       timeout_s: float, abort_on_stop: bool):
        """跑一次 transcribe-cli 解码到 txt_path；返回 (ok, text)。"""
        for p in (txt_path,):
            try:
                os.unlink(p)
            except OSError:
                pass
        cmd = [bin_path, "-q", "-m", model, "-l", lang, "--style", style,
               "--timestamps", "none", "--threads", str(threads),
               "-o", txt_path, wav_path_in]
        err_path = txt_path + ".err"
        err_fh = open(err_path, "ab")
        try:
            proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=err_fh)
        except (FileNotFoundError, OSError) as exc:
            err_fh.close()
            log(f"transcribe-cli spawn failed: {exc}")
            return False, ""
        CURRENT_DECODE["proc"] = proc
        deadline = time.monotonic() + timeout_s
        timed_out = False
        try:
            while proc.poll() is None:
                if CANCEL.is_set() or (abort_on_stop and STOP.is_set()):
                    break
                if time.monotonic() > deadline:
                    timed_out = True
                    break
                time.sleep(0.05)
            if proc.poll() is None:
                try:
                    proc.terminate()
                except Exception:
                    pass
                try:
                    proc.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    try:
                        proc.kill()
                    except Exception:
                        pass
                    proc.wait()
            rc = proc.wait()
        finally:
            if CURRENT_DECODE.get("proc") is proc:
                CURRENT_DECODE["proc"] = None
            err_fh.close()
        if timed_out:
            log(f"decode timeout after {timeout_s}s wav={wav_path_in}")
            return False, ""
        if rc != 0 or CANCEL.is_set() or (abort_on_stop and STOP.is_set()):
            return False, ""
        try:
            with open(txt_path, encoding="utf-8", errors="replace") as fh:
                return True, fh.read().strip()
        except OSError:
            return False, ""

    def run_vad(pcm_bytes: bytes, timeout=None):
        """经预处理 worker 对一段 PCM 跑 VAD → segments（样本，相对该段起点）。

        返回 None = worker 不可用/模型缺失/已熔断/超时/出错（调用方退回
        未裁剪）；[] = 确无语音。熔断后快速返回 None，本会话不重启 worker。
        """
        if not pcm_bytes or CANCEL.is_set():
            return None
        if pp_client_cls is None or pp_client_holder[0] is None or pp_broken.is_set():
            return None
        _to = vad_timeout if timeout is None else timeout
        segs, _kind = _pp_vad_ex(pcm_bytes, timeout=_to, threshold=None,
                                 ready_wait_s=max(0.0, min(_to, 2.0)))
        if _kind == "ok":
            return segs
        if debug and _kind in ("error", "dead", "missing"):
            log(f"vad via worker failed kind={_kind}, decode untrimmed")
        return None

    def decode_chunk_pcm(idx: int, chunk_pcm: bytes):
        """一块 PCM → (text, info)。info.ok=False 表示解码失败（终稿不可信）。"""
        t0 = time.monotonic()
        info = {"text": "", "speech_s": 0.0, "speech_known": False,
                "orig_s": audio_seconds(len(chunk_pcm)), "trim_s": 0.0,
                "ok": True, "ms": 0, "preprocess": None}
        use_pcm = chunk_pcm
        # 会话预处理：先 process_chunk，等长 applied 才替换（之后 speech_trim
        # 照旧作用于 use_pcm——trim 基于预处理后音频判 VAD，与整段路径一致）。
        if pp_enabled and not CANCEL.is_set() and not pp_broken.is_set():
            _res = _pp_stateful("chunk", chunk_pcm, ready_wait_s=2.0)
            if _res is None:
                if pp_broken.is_set():
                    info["preprocess"] = {"applied": False, "enabled": False,
                                          "error": "worker-broken"}
                # 未就绪/不可用：保持基线 info.preprocess=None，不改音频
            else:
                try:
                    _pp_out, _pp_info = _res
                except Exception:
                    info["preprocess"] = {"applied": False, "enabled": False,
                                          "error": "chunk-bad-result"}
                    _pp_mark_broken("chunk-bad-result")
                else:
                    if _pp_applied(_pp_info, _pp_out, len(chunk_pcm)):
                        use_pcm = bytes(_pp_out)
                        info["preprocess"] = _pp_info
                    elif isinstance(_pp_info, dict):
                        info["preprocess"] = _pp_info
        if speech_trim and vad_available:
            # trim 基于当前 use_pcm（预处理 applied 时即预处理后音频；未 applied
            # 时 use_pcm is chunk_pcm，与基线逐字一致）。
            segs = run_vad(use_pcm)
            _pp_trim_src = use_pcm  # 裁剪前源（预处理后或原始），安全网回退判据
            if segs is None:
                if debug:
                    log(f"chunk {idx}: vad failed, decode untrimmed")
            elif not segs:
                # VAD 在 use_pcm 上判无语音：若 use_pcm 系预处理产物（applied），
                # 可能是预处理把目标语音静音掉——不静默吞字：退回原 chunk_pcm
                # 重试一次（非取消），重试文本作为本块结果；重试仍空/失败才回
                # 纯静音语义。未 applied 时保持基线直接返回（不送模型）。
                _pp_ap = bool(info.get("preprocess")
                              and info["preprocess"].get("applied"))
                if _pp_ap and not CANCEL.is_set() and use_pcm is not chunk_pcm:
                    if debug:
                        log(f"chunk {idx}: vad empty on preprocessed audio, "
                            "retry raw chunk (no swallow)")
                    _rw = next_tmp(f"chunk{idx}v") + ".wav"
                    _rt = _rw + ".txt"
                    try:
                        write_wav(_rw, chunk_pcm)
                        _ok2, _text2 = run_transcribe(_rw, _rt, final_threads,
                                                      chunk_timeout, abort_on_stop=False)
                    finally:
                        for _p in (_rw, _rt, _rt + ".err"):
                            try:
                                os.unlink(_p)
                            except OSError:
                                pass
                    if _ok2 and _text2:
                        info["speech_known"] = True
                        info["speech_s"] = audio_seconds(len(chunk_pcm))
                        info["trim_s"] = audio_seconds(len(chunk_pcm))
                        info["text"] = _text2
                        info["ms"] = int((time.monotonic() - t0) * 1000)
                        return _text2, info
                    # 重试仍空/失败：按解码失败语义上报（ok=False → 整轮回退）
                    # 而非静默纯静音；取消时同样 ok=False。
                    info["speech_known"] = True
                    info["ok"] = False
                    info["ms"] = int((time.monotonic() - t0) * 1000)
                    if debug:
                        log(f"chunk {idx}: vad-empty-on-preprocessed retry raw "
                            f"failed/empty ok={_ok2}")
                    return "", info
                info["speech_known"] = True
                info["ms"] = int((time.monotonic() - t0) * 1000)
                return "", info  # 纯静音块：不送模型
            else:
                trimmed = build_trimmed_pcm(use_pcm, segs, keep_gap_ms, vad_pad_ms)
                info["speech_s"] = segments_speech_seconds(segs)
                info["speech_known"] = True
                if trimmed:
                    use_pcm = trimmed
        info["trim_s"] = audio_seconds(len(use_pcm))
        if not use_pcm:
            info["ms"] = int((time.monotonic() - t0) * 1000)
            return "", info
        wav_p = next_tmp(f"chunk{idx}") + ".wav"
        txt_p = wav_p + ".txt"
        try:
            write_wav(wav_p, use_pcm)
            ok, text = run_transcribe(wav_p, txt_p, final_threads,
                                       chunk_timeout, abort_on_stop=False)
        finally:
            for p in (wav_p, txt_p, txt_p + ".err"):
                try:
                    os.unlink(p)
                except OSError:
                    pass
        info["ms"] = int((time.monotonic() - t0) * 1000)
        if not info["speech_known"]:
            info["speech_s"] = info["trim_s"]
        if CANCEL.is_set():
            info["ok"] = False
            return "", info
        if not ok:
            info["ok"] = False
            log(f"chunk {idx}: decode failed")
            return "", info
        info["text"] = text
        # 安全网：预处理或裁剪后解码为空（且 VAD 判有语音或预处理曾 applied）
        # → 未裁剪原块重试一次（绝不吞字）。原条件需 speech_known+speech_s>0；
        # 预处理是处理过的音频：解空即视为可疑，非取消时也重试原块。
        _pp_tried = False
        try:
            _pp_tried = bool(info.get("preprocess")
                             and info["preprocess"].get("applied"))
        except Exception:
            _pp_tried = False
        if (not text and use_pcm is not chunk_pcm and not CANCEL.is_set()
                and ((info.get("speech_known")
                      and info.get("speech_s", 0.0) > 0) or _pp_tried)):
            if debug:
                log(f"chunk {idx}: processed decode empty, retry unprocessed "
                    f"pp={_pp_tried}")
            wav_p = next_tmp(f"chunk{idx}r") + ".wav"
            txt_p = wav_p + ".txt"
            try:
                write_wav(wav_p, chunk_pcm)
                ok2, text2 = run_transcribe(wav_p, txt_p, final_threads,
                                             chunk_timeout, abort_on_stop=False)
            finally:
                for p in (wav_p, txt_p, txt_p + ".err"):
                    try:
                        os.unlink(p)
                    except OSError:
                        pass
            if ok2 and text2:
                text = text2
                info["trim_s"] = audio_seconds(len(chunk_pcm))
        info["text"] = text
        info["ms"] = int((time.monotonic() - t0) * 1000)
        return text, info

    def decode_preview_pcm(active_pcm: bytes):
        """活跃块最近窗口预览解码（无裁剪）；失败返回 None。"""
        if not active_pcm:
            return None
        win = active_pcm[-int(window_sec * BYTES_PER_SEC):] \
            if len(active_pcm) > int(window_sec * BYTES_PER_SEC) else active_pcm
        win = win[: (len(win) // SW) * SW]
        if not win:
            return None
        # 会话预处理预览：process_preview 等长 applied 才用过滤窗口送解码。
        if pp_enabled and not CANCEL.is_set() and not pp_broken.is_set():
            _res = _pp_stateful("preview", win, ready_wait_s=0.0)
            if _res is not None:
                try:
                    _pv_out, _pv_info = _res
                    if _pp_applied(_pv_info, _pv_out, len(win)):
                        win = bytes(_pv_out)
                except Exception:
                    _pp_mark_broken("preview-bad-result")
        wav_p = next_tmp("preview") + ".wav"
        txt_p = wav_p + ".txt"
        try:
            write_wav(wav_p, win)
            ok, text = run_transcribe(wav_p, txt_p, preview_threads,
                                       15.0, abort_on_stop=True)
        finally:
            for p in (wav_p, txt_p, txt_p + ".err"):
                try:
                    os.unlink(p)
                except OSError:
                    pass
        return text if ok else None

    # ---- 单 worker 队列：chunk 优先（顺序入队），preview 仅空闲时入队 ----
    job_q = queue.Queue()
    pending_cond = threading.Condition()
    pending = [0]

    def enqueue(job):
        with pending_cond:
            pending[0] += 1
        job_q.put(job)

    def wait_drain(timeout_s: float) -> bool:
        deadline = time.monotonic() + timeout_s
        with pending_cond:
            while pending[0] > 0:
                remain = deadline - time.monotonic()
                if remain <= 0:
                    return False
                pending_cond.wait(timeout=min(remain, 0.25))
            return True

    def worker_idle() -> bool:
        with lock:
            busy = shared["worker_kind"] is not None
        return not busy and job_q.empty()

    def recompute_committed_locked():
        # worker 单线程顺序完成，idx 升序即话音顺序；缺块（失败）不拼。
        # 开 LLM 时展示文本走逐段 opt/raw 混合（未优化时与旧 raw join 完全一致）；
        # 关 LLM 时保持旧语义不变。
        if llm_enabled:
            shared["committed"] = llm_display_text_locked()
        else:
            texts = [shared["results"][i]["text"]
                     for i in sorted(shared["results"])]
            shared["committed"] = join_chunk_texts(texts, lang)

    def worker():
        while True:
            job = job_q.get()
            try:
                if job is None:
                    return
                with lock:
                    shared["worker_kind"] = job[0]
                if CANCEL.is_set():
                    if job[0] == "chunk":
                        with lock:
                            shared["failed"] = True
                    continue
                if job[0] == "chunk":
                    _, idx, start_s, end_s, chunk_pcm = job
                    text, info = decode_chunk_pcm(idx, chunk_pcm)
                    is_tail = False
                    # 尾块判定需在 recompute 前拿到：shutdown 时入队的尾块在
                    # enqueue_remaining_final 里标记（见下方 _mark_tail_chunk）。
                    with lock:
                        is_tail = bool(shared.get("tail_chunk_idx") == idx)
                        shared["results"][idx] = info
                        if not info["ok"]:
                            shared["failed"] = True
                        if info.get("speech_s", 0.0) > 0 or info.get("text"):
                            if info.get("speech_known"):
                                shared["speech_any"] = True
                            elif info.get("text"):
                                shared["speech_any"] = True
                        # 先把本块 raw 登记为段并入队，再 recompute：
                        # committed 立即包含新块 raw（未优化部分 raw 兜底）。
                        # llm_enqueue_chunk 需要 lock 内的段表，先登记后入队。
                        if llm_enabled and info.get("ok") and info.get("text"):
                            segs = split_llm_segments(info["text"], final=is_tail)
                            ids = []
                            for si, s in enumerate(segs):
                                sid = shared["llm_seq"]
                                shared["llm_seq"] += 1
                                shared["llm_segments"][sid] = {
                                    "chunk_idx": idx, "seg_idx": si, "raw": s,
                                    "opt": None, "final": is_tail,
                                }
                                ids.append(sid)
                            shared["llm_by_chunk"][idx] = ids
                            if is_tail and shared.get("llm_tail_enqueue_mono") is None:
                                # 尾块计时从 ASR 解码完成入队时刻起算（预算起点）。
                                shared["llm_tail_enqueue_mono"] = time.monotonic()
                            recompute_committed_locked()
                            # 入队需在 lock 外取 previous/发队列消息，用快照数据。
                            _llm_jobs = [(sid, segs[pos]) for pos, sid in enumerate(ids)]
                            _llm_prev = llm_previous_context_locked(max_chars=160)
                        else:
                            recompute_committed_locked()
                            _llm_jobs = None
                            _llm_prev = ""
                    if _llm_jobs:
                        with llm_cond:
                            llm_stats["total"] += len(_llm_jobs)
                            llm_pending[0] += len(_llm_jobs)
                        for pos, (sid, seg_raw) in enumerate(_llm_jobs):
                            llm_q.put({"sid": sid, "chunk_idx": idx,
                                       "seg_idx": pos, "raw": seg_raw,
                                       "previous": (_llm_prev if pos == 0 else ""),
                                       "final": is_tail})
                        log(f"llm enqueue chunk={idx} segs={len(_llm_jobs)} final={int(is_tail)} chars={len(info.get('text') or '')}")
                    if debug:
                        log(f"chunk {idx} [{start_s/SR:.2f}-{end_s/SR:.2f}s] "
                            f"orig={info['orig_s']:.1f}s trim={info['trim_s']:.1f}s "
                            f"speech={info['speech_s']:.1f}s ms={info['ms']} "
                            f"text={info['text']!r}")
                    if not STOP.is_set() and not CANCEL.is_set():
                        try:
                            emit("recording",
                                 elapsed=audio_seconds(pcm_len()))
                        except Exception:
                            pass
                elif job[0] == "preview":
                    _, p_chunk_start, active_pcm = job
                    text = decode_preview_pcm(active_pcm)
                    if text and not STOP.is_set() and not CANCEL.is_set():
                        with lock:
                            # 切块后滑落的旧块预览直接丢弃（chunk_start 已变）。
                            if shared["chunk_start"] == p_chunk_start:
                                shared["tentative"] = merge_texts(
                                    shared["tentative"], text)
                                new_ten = shared["tentative"]
                            else:
                                new_ten = None
                        if new_ten is not None:
                            try:
                                emit("recording",
                                     elapsed=audio_seconds(pcm_len()))
                            except Exception:
                                pass
            except Exception:
                log("worker job failed:\n" + traceback.format_exc())
                if job and job[0] == "chunk":
                    with lock:
                        shared["failed"] = True
            finally:
                with lock:
                    shared["worker_kind"] = None
                with pending_cond:
                    pending[0] -= 1
                    pending_cond.notify_all()
                job_q.task_done()

    worker_thread = threading.Thread(target=worker, daemon=True, name="vd-worker")
    worker_thread.start()

    next_idx = [0]

    def enqueue_chunk(start_samp: int, end_samp: int, data: bytes):
        idx = next_idx[0]
        next_idx[0] += 1
        with lock:
            shared["jobs"][idx] = {"start": start_samp, "end": end_samp}
        enqueue(("chunk", idx, start_samp, end_samp, data))
        if debug:
            log(f"enqueue chunk {idx} [{start_samp/SR:.2f}-{end_samp/SR:.2f}s]")

    def active_segments_abs(snap: bytes, start_samp: int):
        """对 [start_samp, 当前结尾) 跑 VAD → 绝对样本 segments；失败 None。"""
        rel = snap[start_samp * SW:] if start_samp * SW <= len(snap) else b""
        segs = run_vad(rel)
        if segs is None:
            return None
        return [(s + start_samp, e + start_samp) for (s, e) in segs]

    def enqueue_remaining_final(snap: bytes, total_samples: int):
        """对 [chunk_start,total) 用当前模式切尾并依次入队（EOF/stop 共用）。

        cohere：对剩余整段复用 cohere_split_chunks（绝对边界与整段一致地续接
        已 finalize 片：前片边界已按 cohere_next_split 确定，剩余自洽）。
        vad：旧停顿切块循环（VAD 失败整块硬切 max）。返回新 chunk_start。

        LLM 尾块：最后一个 chunk 标记为 tail（worker 按 final 模式切段、
        单请求优化）。EOF 尾块同样标记——它在录音中提前解完并 finalize，
        尾等待预算从它入队时起算（此时 LLM 已有充足时间，不额外等）。
        幂等：EOF 已入队过尾部（chunk_start 已达 total）时直接返回，
        不重复入队（否则同段音频被解两次、文本翻倍）。
        """
        with lock:
            cs = shared["chunk_start"]
        if cs >= total_samples:
            return cs
        spans = []
        start_cs = cs
        if chunk_mode == "cohere":
            spans = [(cs + s_rel, cs + e_rel)
                     for (s_rel, e_rel) in cohere_split_chunks(snap[cs * SW:total_samples * SW])]
            cs = total_samples  # cohere 分支必须推进到尾部，否则 EOF 后 shutdown 会重复入队
        else:
            while cs < total_samples:
                if total_samples - cs <= int(chunk_max * SR):
                    spans.append((cs, total_samples))
                    cs = total_samples
                    break
                segs_abs = active_segments_abs(snap, cs)
                if segs_abs is None:
                    cut = cs + int(chunk_max * SR)
                else:
                    cut = choose_chunk_end(
                        snap, cs, segs_abs, total_samples,
                        min_s=chunk_min, target_s=chunk_target,
                        max_s=chunk_max, pause_min_ms=pause_min_ms, final=True)
                    if cut is None or cut <= cs:
                        cut = cs + int(chunk_max * SR)
                spans.append((cs, cut))
                cs = cut
            cs = spans[-1][1] if spans else cs
        last_idx = next_idx[0] + len(spans) - 1 if spans else -1
        if spans:
            with lock:
                # 只在 spans 是真正的尾部（cs 起点未被 EOF 提前切过）时标记：
                # EOF 已入队尾块时 shutdown 的 spans 为空，此处不会到达。
                # 若 EOF 入过尾块（tail_chunk_idx 已设），不覆盖。
                if shared.get("tail_chunk_idx", -1) < 0:
                    shared["tail_chunk_idx"] = last_idx
        for (s, e) in spans:
            enqueue_chunk(s, e, snap[s * SW:e * SW])
        with lock:
            shared["chunk_start"] = cs
            shared["tentative"] = ""
        return cs

    def cleanup_tmp_files():
        for p in (preview_wav, preview_txt, preview_err):
            try:
                os.unlink(p)
            except OSError:
                pass
        try:
            with open(ff_pid_path, encoding="utf-8") as fh:
                if fh.read().strip() == str(ff.pid):
                    os.unlink(ff_pid_path)
        except OSError:
            pass

    def shutdown(error_msg: str = "") -> int:
        fin_t0 = time.monotonic()
        # 停 ffmpeg 并回收（最多等 2s，超时强杀）；reader 读完剩余 PCM。
        if ff.poll() is None:
            try:
                ff.terminate()
            except Exception:
                pass
            try:
                ff.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                try:
                    ff.kill()
                except Exception:
                    pass
                try:
                    ff.wait(timeout=2.0)
                except Exception:
                    pass
        reader_thread.join(timeout=1.0)
        stop_level_meter()
        try:
            ff_log.close()
        except Exception:
            pass

        snapshot = pcm_snapshot()
        total_samples = len(snapshot) // SW
        cancelled = CANCEL.is_set() or os.path.exists(cancel_flag)
        rc = 0
        llm_fin_t0 = None
        try:
            if cancelled:
                CANCEL.set()
                with lock:
                    shared["llm_stopped"] = True
                llm_shutdown_client()
                proc = CURRENT_DECODE.get("proc")
                if proc is not None and proc.poll() is None:
                    try:
                        proc.terminate()
                    except Exception:
                        pass
                job_q.put(None)  # worker 处理完当前/队列后退出
                try:
                    os.unlink(wav_path)
                except OSError:
                    pass
                for p in (final_raw_path, final_meta_path, final_llm_path, final_llm_meta_path):
                    try:
                        os.unlink(p)
                    except OSError:
                        pass
                with lock:
                    com, ten = shared["committed"], shared["tentative"]
                write_preview(state_dir, state="cancelled", committed=com,
                              tentative=ten,
                              elapsed=audio_seconds(len(snapshot)),
                              detail="已取消", target_win=args.target_win,
                              target_cls=args.target_cls, session=session)
            else:
                write_wav(wav_path, snapshot)
                # 补切尾块并入队，然后顺序排空（此时不再接预览）。
                was_tail_enqueued = False
                with lock:
                    was_tail_enqueued = shared.get("llm_tail_enqueue_mono") is not None
                llm_fin_t0 = time.monotonic()
                if chunking_on and total_samples > 0:
                    enqueue_remaining_final(snapshot, total_samples)
                drained = wait_drain(final_timeout) if chunking_on else True
                if chunking_on and not drained:
                    # 超时防卡死：终止当前孩子、整轮 finalize 作废 → bash 回退。
                    log(f"finalize drain timeout {final_timeout}s, abandon chunks")
                    proc = CURRENT_DECODE.get("proc")
                    if proc is not None and proc.poll() is None:
                        try:
                            proc.kill()
                        except Exception:
                            pass
                    wait_drain(3.0)
                # ---- LLM 尾等待预算：从尾块入队后计时，最多 VD_LLM_FINAL_WAIT_MS ----
                # EOF 提前 finalize 的尾块此时已优化完（pending=0）直接跳过等待；
                # 停止时新入队的尾块从 enqueue_remaining_final 完成时刻近似起算
                # （上方 llm_fin_t0 在入队前取，含 ASR 尾解码时间——按任务要求
                # \"从尾块入队后计时\"，等待窗口从 ASR drain 完成那一刻重新起算
                # 更准确：取 max(llm_fin_t0, tail_enqueue) 的基准见下）。
                if llm_enabled and llm_client is not None and not CANCEL.is_set():
                    with lock:
                        tail_mono = shared.get("llm_tail_enqueue_mono")
                    if tail_mono is None:
                        tail_mono = llm_fin_t0 if llm_fin_t0 is not None else time.monotonic()
                    # 尾块 ASR 刚解完才真正入 LLM 队列：以 ASR drain 完成时刻为
                    # 预算起点与 tail_mono 取较晚者，避免把 ASR 解码时间算进
                    # LLM 等待预算（任务：\"尾延迟含 ASR 解码 + LLM≤预算\"）。
                    budget_start = max(tail_mono, min(time.monotonic(), tail_mono + llm_final_wait_ms / 1000.0)) if tail_mono else time.monotonic()
                    # 实际可等时间 = 预算 - 已消耗（tail_mono 起）；但 ASR 解尾
                    # 往往已超过预算，此时 pending 若为 0 直接收尾，否则只给
                    # 一个 call 的残余窗口——按契约硬上限执行，不延长。
                    deadline = tail_mono + llm_final_wait_ms / 1000.0
                    # 若尾块是 EOF 提前入队的，deadline 早已过但 pending 应已排空；
                    # 排空检查在 llm_wait 内立即返回 True。未排空（如录音中段
                    # 积压）则立即冻结回退 raw，不再等（进程随后被回收）。
                    llm_drained = llm_wait_drained(deadline)
                    if not llm_drained:
                        log(f"llm final wait budget exhausted wait_ms={llm_final_wait_ms} pending_left")
                        with llm_cond:
                            llm_stats["degraded"] = True
                    # 冻结并组装（未完成段 opt=None 自动 raw 兜底）。
                    fin = llm_freeze_and_collect()
                    llm_text = fin["text"]
                    llm_elapsed = int((time.monotonic() - fin_t0) * 1000)
                    # 停 client（budget 耗尽强杀已在 request 超时里做过；正常
                    # 排空走优雅 shutdown）。禁止残留。
                    llm_shutdown_client()
                elif llm_enabled:
                    # client 不可用（spawn 失败）：不写 .final-llm（bash 走 raw）。
                    llm_text = ""
                    fin = {"text": "", "segments_total": 0, "segments_ok": 0,
                           "backend": "", "model": "", "degraded": True,
                           "elapsed_ms": 0, "warmup_ms": None}
                    llm_elapsed = int((time.monotonic() - fin_t0) * 1000)
                    llm_shutdown_client()
                else:
                    llm_text = ""
                    fin = None
                    llm_elapsed = 0
                elapsed_ms = int((time.monotonic() - fin_t0) * 1000)
                # ---- 会话预处理 finalize 校验（wait_drain 后、raw_ok 前）----
                # pp 启用 + chunking 开 + 未取消/未失败 + drained 时经 worker
                # finalize（此点 pending 已排空、顺序保持）；ok=False 或
                # (enabled 且 matches_chunks=False) → chunked final 不可用。
                # worker 失败/超时/死亡 → 合成 rejected info，不写 ready。
                pp_final_info = None
                pp_final_bad = False
                if (pp_enabled and chunking_on
                        and not CANCEL.is_set() and drained):
                    with lock:
                        _pp_failed_now = bool(shared.get("failed"))
                    if not _pp_failed_now:
                        if (not pp_ready.is_set() and not pp_broken.is_set()
                                and pp_client_cls is not None
                                and pp_client_holder[0] is not None):
                            pp_ready.wait(2.0)
                        if (pp_client_cls is None or pp_client_holder[0] is None
                                or pp_broken.is_set() or not pp_ready.is_set()):
                            # 从未 ready（模块缺失/启动全败）：本会话全程走原始
                            # 音频，chunked 终稿本身可信 → 不拒绝（graceful degrade，
                            # 与缺模块/VD_PREPROCESS=0 基线一致）。仅当曾 ready 后
                            # 死亡/熔断（可能已有 applied 块）才拒绝 chunked 终稿
                            # → bash 整段回退。区分靠 pp_ready 是否曾置位。
                            if pp_ready_was_set[0]:
                                pp_final_bad = True
                                pp_final_info = {"ok": False, "enabled": False,
                                                 "error": "worker-died"}
                                log("preprocess finalize rejected, chunked final "
                                    f"unusable info={pp_final_info!r}")
                            elif debug:
                                log("preprocess worker never ready, chunked final "
                                    "kept (raw chunks)")
                        else:
                            try:
                                pp_final_info = _pp_call(
                                    "finalize", (), {}, timeout=pp_finalize_timeout_s)
                                if not isinstance(pp_final_info, dict):
                                    pp_final_info = {"ok": False, "enabled": False,
                                                     "error": "finalize-non-dict"}
                                    pp_final_bad = True
                                elif (pp_final_info.get("ok") is False
                                      or (pp_final_info.get("enabled")
                                          and pp_final_info.get("matches_chunks") is False)):
                                    pp_final_bad = True
                                if pp_final_bad:
                                    log("preprocess finalize rejected, chunked final "
                                        f"unusable info={pp_final_info!r}")
                                elif debug:
                                    log(f"preprocess finalize ok info={pp_final_info!r}")
                            except Exception as _exc:
                                pp_final_bad = True
                                pp_final_info = {"ok": False, "enabled": False,
                                                 "error": "finalize-failed:%s" % type(_exc).__name__}
                                if _pp_is_fatal_exc(_exc):
                                    _pp_mark_broken("finalize:%s" % type(_exc).__name__)
                                log(f"preprocess finalize failed, chunked final "
                                    f"unusable info={pp_final_info!r}:\n"
                                    + traceback.format_exc())
                if error_msg:
                    write_preview(state_dir, state="error", error=error_msg,
                                  elapsed=audio_seconds(len(snapshot)),
                                  target_win=args.target_win,
                                  target_cls=args.target_cls, session=session)
                    rc = 1
                else:
                    emit("processing", elapsed=audio_seconds(len(snapshot)))
                    # ---- 组装终稿 raw + meta（任一条件不满足都不写 ready）----
                    with lock:
                        results = dict(shared["results"])
                        failed = shared["failed"] or not drained
                        speech_any = shared["speech_any"] or any(
                            r.get("text") for r in results.values())
                    ordered = [results[i] for i in sorted(results)]
                    raw_text = join_chunk_texts(
                        [r.get("text", "") for r in ordered], lang)
                    n_chunks = len(shared_jobs_count(results))
                    raw_ok = (chunking_on and drained and not failed and speech_any
                              and not pp_final_bad
                              and n_chunks >= 1 and raw_text.strip()
                              and all(r.get("ok") for r in ordered))
                    if raw_ok:
                        speech_s = sum(r.get("speech_s", 0.0) for r in ordered)
                        meta = {
                            "schema": 1,
                            "session": session,
                            "ready": True,
                            "mode": chunk_mode,
                            "chunks": n_chunks,
                            "boundaries": [shared["jobs"][i]["start"] for i in sorted(results)] + [total_samples] if results else [],
                            "raw_chars": len(raw_text),
                            "vad": bool(vad_available),
                            "trim": bool(trim_needs_vad),
                            "speech_seconds": round(speech_s, 3),
                            "total_seconds": round(total_samples / SR, 3),
                            "elapsed_ms": elapsed_ms,
                            "chunk_min_s": chunk_min,
                            "chunk_target_s": chunk_target,
                            "chunk_max_s": chunk_max,
                            "keep_gap_ms": keep_gap_ms,
                            "vad_threshold": vad_threshold,
                            "final_threads": final_threads,
                            "decode_ms_total": sum(r.get("ms", 0) for r in ordered),
                            # 可选预处理摘要（schema/session/ready/raw_chars 校验不受影响）。
                            "preprocess": pp_final_info,
                            "chunks_detail": [
                                {"idx": i, "start_s": round(shared["jobs"][i]["start"] / SR, 3),
                                 "end_s": round(shared["jobs"][i]["end"] / SR, 3),
                                 "orig_s": round(r.get("orig_s", 0.0), 3),
                                 "trim_s": round(r.get("trim_s", 0.0), 3),
                                 "speech_s": round(r.get("speech_s", 0.0), 3),
                                 "ms": r.get("ms", 0),
                                 "chars": len(r.get("text", ""))}
                                for i, r in sorted(results.items())
                            ],
                        }
                        write_text_atomic(final_raw_path, raw_text)
                        write_json_atomic(final_meta_path, meta)
                        log(f"finalize ready chunks={n_chunks} "
                            f"raw_chars={len(raw_text)} elapsed_ms={elapsed_ms}")
                        # ---- .final-llm.*（raw_ok 时才写；内容为 opt/raw 混合，bash 校验后采用） ----
                        if llm_enabled:
                            llm_meta = {
                                "schema": 1,
                                "session": session,
                                "ready": True,
                                "optimized": bool(fin and fin.get("segments_ok", 0) > 0),
                                "chars": len(llm_text or ""),
                                "raw_chars": len(raw_text),
                                "segments_ok": int(fin.get("segments_ok", 0)) if fin else 0,
                                "segments_total": int(fin.get("segments_total", 0)) if fin else 0,
                                "degraded": bool(fin.get("degraded", True)) if fin else True,
                                "backend": (fin.get("backend") or "") if fin else "",
                                "model": (fin.get("model") or "") if fin else "",
                                "elapsed_ms": llm_elapsed,
                                "warmup_ms": fin.get("warmup_ms") if fin else None,
                            }
                            # 只有文本非空白才写（空文本由 bash 的非空白校验兜底拒绝）。
                            if (llm_text or "").strip():
                                write_text_atomic(final_llm_path, llm_text)
                                write_json_atomic(final_llm_meta_path, llm_meta)
                                log(f"llm finalize ready chars={llm_meta['chars']} "
                                    f"segments_ok={llm_meta['segments_ok']}/{llm_meta['segments_total']} "
                                    f"backend={llm_meta['backend']} elapsed_ms={llm_elapsed}")
                    else:
                        if debug:
                            log(f"finalize not ready: chunking={chunking_on} "
                                f"drained={drained} failed={failed} "
                                f"speech_any={speech_any} chunks={n_chunks} "
                                f"raw_chars={len(raw_text)}")
        except Exception:
            log("shutdown write failed:\n" + traceback.format_exc())
            rc = 1
        finally:
            # 无论正常/异常/取消（取消路径在此前已 return 前走到本 finally 前
            # 的 except 结构外由外层保证；此处统一回收预处理 worker）。
            try:
                _pp_shutdown_client()
            except Exception:
                pass
            try:
                _rt = pp_readiness_thread[0]
                if _rt is not None and _rt.is_alive():
                    _rt.join(timeout=2.0)
            except Exception:
                pass
            # 无论正常/异常/取消：确保 LLM server 不残留。
            try:
                llm_shutdown_client()
            except Exception:
                pass
            try:
                if llm_q is not None:
                    llm_q.put(None)
            except Exception:
                pass
            cleanup_tmp_files()
        return rc

    def shared_jobs_count(results) -> list:
        return list(results.keys())

    # ---- 主循环：切块检查 + 空闲预览 + elapsed 节流写盘 ----
    start_mono = time.monotonic()
    next_hop = start_mono + hop
    next_chunk_check = start_mono + chunk_check_s
    last_write = 0.0
    eof_tail_enqueued = False
    error_msg = ""
    try:
        while not STOP.is_set():
            if os.path.exists(cancel_flag):
                CANCEL.set()
                STOP.set()
                with lock:
                    shared["llm_stopped"] = True
                llm_shutdown_client()
                proc = CURRENT_DECODE.get("proc")
                if proc is not None:
                    try:
                        proc.terminate()
                    except Exception:
                        pass
                break
            now = time.monotonic()
            cur_len = pcm_len()
            cur_samples = cur_len // SW

            if EOF.is_set() and not eof_tail_enqueued:
                # 输入文件播完（测试钩子）：把尾块入队在后台 finalize，但不退出
                # （bash 仍以为在录音，等它 SIGTERM 才走 shutdown；尾块已先解完）。
                eof_tail_enqueued = True
                if chunking_on and cur_samples > 0:
                    enqueue_remaining_final(pcm_snapshot(), cur_samples)

            if chunking_on and not EOF.is_set() and now >= next_chunk_check:
                next_chunk_check = now + chunk_check_s
                with lock:
                    cs = shared["chunk_start"]
                if chunk_mode == "cohere":
                    # 可用 >35s 才切（≤35s 必须是尾片整体，不提前切）；切点只
                    # 取决于 [start+30s,start+35s] 已完整数据 → 确定性。
                    if cur_samples - cs > COHERE_CHUNK_SIZE:
                        snap = pcm_snapshot()
                        cut = cohere_next_split(snap, cs, len(snap) // SW)
                        if cut is not None and cut > cs:
                            enqueue_chunk(cs, cut, snap[cs * SW:cut * SW])
                            with lock:
                                shared["chunk_start"] = cut
                                shared["tentative"] = ""
                            try:
                                emit("recording",
                                     elapsed=audio_seconds(len(snap)))
                            except Exception:
                                pass
                elif cur_samples - cs >= int(chunk_min * SR):
                    snap = pcm_snapshot()
                    avail = len(snap) // SW
                    segs_abs = active_segments_abs(snap, cs)
                    if segs_abs is not None:
                        cut = choose_chunk_end(
                            snap, cs, segs_abs, avail,
                            min_s=chunk_min, target_s=chunk_target,
                            max_s=chunk_max, pause_min_ms=pause_min_ms,
                            final=False)
                        if cut is not None and cut > cs:
                            enqueue_chunk(cs, cut, snap[cs * SW:cut * SW])
                            with lock:
                                shared["chunk_start"] = cut
                                shared["tentative"] = ""
                            try:
                                emit("recording",
                                     elapsed=audio_seconds(len(snap)))
                            except Exception:
                                pass
                    # VAD 失败（segs None）：本轮不切，下轮重试（不丢音频）。

            if now >= next_hop:
                # 预览只在 worker 空闲时入队：忙则整轮跳过，下一 hop 用更新窗口合并。
                if cur_len >= SW and worker_idle() and not EOF.is_set():
                    with lock:
                        cs = shared["chunk_start"]
                    active = pcm_slice(cs, cur_samples)
                    if active:
                        enqueue(("preview", cs, active))
                next_hop = time.monotonic() + hop
                continue
            if now - last_write >= 0.8:
                try:
                    emit("recording", elapsed=audio_seconds(cur_len))
                except Exception:
                    pass
                last_write = now
            STOP.wait(0.05)
    except Exception:
        error_msg = "预览会话异常"
        log("main loop failed:\n" + traceback.format_exc())

    return shutdown(error_msg)


if __name__ == "__main__":
    raise SystemExit(main())
