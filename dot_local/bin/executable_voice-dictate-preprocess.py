#!/usr/bin/env python3
"""voice-dictate-preprocess —— 离线 CPU 会话预处理核心模块（纯标准库 + ctypes）。

职责：在转写解码前对 16kHz 单声道 s16le PCM 做等长处理——VAD →
窗嵌入（sherpa-onnx CAM++）→ 会话级贪心 leader 聚类 → 主簇判定 →
非主簇语音窗零衰减掩蔽（10ms 淡入淡出）→ 可选 DPDFNet 降噪。
不改变样本数与时间轴；无 VoxLock、无持久声纹（状态仅内存、随会话销毁）。
会话主簇自动锚定：终稿分块（process_chunk）用截至当前的累计会话聚类，
预览（process_preview）用独立临时锚点（不污染终稿聚类），关闭会话时
finalize() 用全会话最终聚类重算并与各块实际掩蔽范围比对。

口径冻结（Phase 0 实测）：
- VAD 段按每窗 <= VD_PREPROCESS_SUBWIN_S（默认 2.5s）等分；窗长 <1.0s
  不建簇、不更新质心（不算嵌入）；1.0<=窗<1.5s 只聚类不丢弃；
  仅 窗长>=1.5s 且 cos(主簇质心)<=VD_REJECT_THRESHOLD（默认 0.38）且
  存在另一簇 cos>=VD_ALT_CLUSTER_THRESHOLD（默认 0.55）才静音。
  短于 1.5s 的旁人短插话可能放行（见预览锚点条，已知限制）。
- 贪心 leader 聚类：与现有质心 cos 最高者 >= VD_CLUSTER_THRESHOLD
  （默认 0.50）并入并按窗时长加权更新质心，否则新建簇（需 >=1.0s）。
- 主簇评分 = 总时长 * (0.5 + 0.5 * 簇时长加权均值RMS / 全簇最大均值RMS)；
  top 为最高分簇，share = top分 / 全簇分之和，ratio = top分 / 第二名分；
  需 share >= VD_PRIMARY_MIN_SHARE（默认 0.40）且
  ratio >= VD_PRIMARY_MIN_RATIO（默认 1.25）且簇数 >=2 才允许静音，
  否则整块不做静音（降噪仍可独立进行）。单个簇不做静音。
- 降噪默认 VD_PREPROCESS_DENOISE=auto：仅当非语音 >=0.5s 且
  SNR = 20log10(语音RMS/非语音RMS) < VD_DENOISE_SNR_DB（默认 10）且
  音频时长 <= VD_DENOISE_MAX_S（默认 12s，0=不限制）时启用；
  =1 强制启用（仍受预算约束），=0 关闭。DPDFNet 模型默认
  ~/.local/share/voice-dictate/models/dpdfnet_baseline.onnx，
  attenuation_limit_db = VD_DENOISE_ATTEN_LIMIT_DB（默认 12），threads=1。
  降噪输出不足输入长度时尾部零填充到等长（超长截断），再施加静音掩蔽；
  降噪失败或超预算则丢弃降噪结果、用原 PCM 继续（掩蔽照常），不阻断。
- 预览临时锚点：独立于会话聚类。首个 >=1.0s 语音窗建锚；窗与锚点
  cos>=VD_ANCHOR_MERGE_THRESHOLD（默认 0.55）才按时长加权并入锚点并
  累计一致语音时长，cos<VD_ANCHOR_IGNORE_THRESHOLD（默认 0.40）忽略
  （不并入），中间灰区既不并入也不静音。一致语音时长不足
  VD_ANCHOR_MIN_S（默认 6.0s）前一律放行；充足后仅当
  cos<=VD_ANCHOR_REJECT_THRESHOLD（默认 0.35）且窗长>=1.5s 才静音。
  预览窗多为 3s 窗 / 2s hop 的滑动重叠窗：与上一成功窗做精确字节
  重叠（上一窗后缀 == 当前窗前缀，偶数字节对齐）去重，锚点只累计
  本窗新增样本时长，重复窗不重复累计，防重叠窗刷满锚点时长。
- 短窗策略保守不放宽：<1.0s 不嵌入、<1.5s 不静音（终稿与预览同口径），
  因此短于 1.5s 的旁人短插话可能放行（漏检），这是已知限制——宁可放行
  短插话，也不因短窗嵌入不稳而误删本人语音。
- applied 语义：预处理管线成功完成且实际产生了变化（有静音窗或降噪
  生效）时为 True；禁用、模型缺失/加载失败、VAD 不可用/无语音、
  超预算或异常的透传路径为 False（原 PCM 原样返回）。enabled 表示
  配置启用且嵌入模型/库可用（惰性加载失败后转 False）。
- process_chunk 的会话状态原子性：嵌入/聚类在副本上进行，成功后才
  提交新质心与本块窗口记录；超预算/异常不提交半成品，返回原 PCM。

可调环境变量（默认值见 _Config / load_config）：
  VD_PREPROCESS=1                 总开关（0=禁用透传）
  VD_PREPROCESS_SUBWIN_S=2.5      VAD 段等分窗长上限（秒）
  VD_CLUSTER_THRESHOLD=0.50       leader 聚类阈值
  VD_REJECT_THRESHOLD=0.38        对主簇强不匹配阈值（掩蔽）
  VD_ALT_CLUSTER_THRESHOLD=0.55   替代簇支持阈值（掩蔽）
  VD_PRIMARY_MIN_SHARE=0.40       主簇最小分数份额
  VD_PRIMARY_MIN_RATIO=1.25       主簇最小分数比
  VD_EMBED_THREADS=2              CAM++ 推理线程
  VD_PREPROCESS_BUDGET_S=2.0      单块处理预算（秒，超时原子回滚）
  VD_PREPROCESS_DENOISE=auto      auto|0|1
  VD_DENOISE_SNR_DB=10            auto 降噪 SNR 门槛（dB）
  VD_DENOISE_MAX_S=12             auto 降噪最长音频（秒，0=不限制）
  VD_DENOISE_ATTEN_LIMIT_DB=12    DPDFNet 衰减上限（dB）
  VD_DENOISE_THREADS=1            DPDFNet 推理线程
  VD_ANCHOR_MERGE_THRESHOLD=0.55  预览锚点并入阈值
  VD_ANCHOR_IGNORE_THRESHOLD=0.40 预览锚点忽略阈值
  VD_ANCHOR_REJECT_THRESHOLD=0.35 预览强不匹配阈值
  VD_ANCHOR_MIN_S=6.0             预览锚点一致语音充足时长（秒）
  VD_EMBED_MODEL=~/.local/share/voice-dictate/models/campplus_zh.onnx
  VD_SHARPA_LIB_DIR=~/.local/share/voice-dictate/sherpa/lib
      （别名 VD_SHERPA_LIB_DIR；目录内需 libonnxruntime.so 与
      libsherpa-onnx-c-api.so，先 RTLD_GLOBAL 载前者再载后者）
  VD_DENOISE_MODEL=~/.local/share/voice-dictate/models/dpdfnet_baseline.onnx
  VD_VAD_MODEL=~/.local/share/voice-dictate/models/silero_vad_v5.onnx
  VD_VAD_THRESHOLD=0.5            Silero VAD v5 阈值
  VD_VAD_MIN_SILENCE_S=0.15       Silero min_silence_duration（秒）
  VD_VAD_MIN_SPEECH_S=0.25        Silero min_speech_duration（秒）
  VD_VAD_MAX_SPEECH_S=20.0        Silero max_speech_duration（秒）
  VD_VAD_TIMEOUT_S=2.0            VAD RPC 超时（秒）
  VD_RPC_PING_TIMEOUT_S=1.0       ping RPC 超时（秒）
  VD_RPC_VAD_TIMEOUT_S            VAD RPC 超时别名（秒，优先于 VD_VAD_TIMEOUT_S）
  VD_RPC_CHUNK_TIMEOUT_S=5.0      chunk RPC 超时（秒）
  VD_RPC_PREVIEW_TIMEOUT_S=5.0    preview RPC 超时（秒）
  VD_RPC_FINALIZE_TIMEOUT_S=30.0  finalize RPC 超时（秒）
  VD_WORK_DIR=~/.local/share/voice-dictate/work（保留兼容，不再写临时 wav）

接口契约：
- load_config(env=None) -> _Config（冻结配置快照，公开）
- create_session_preprocessor(vad_fn=None, *, log=None, env=None)
  vad_fn(pcm_bytes) -> [(start_samp, end_samp), ...] | None | []
  由调用方传入既有 run_vad；返回 None（不可用）或 []（无语音）时
  本模块透传原 PCM。vad_fn=None 时走内置 SileroVadAdapter。
- SileroVadAdapter.run_pcm(pcm_bytes) -> [(start, end), ...]
  s16le 单声道 16kHz PCM；仅以恰好 512 样本窗喂入（尾窗零填充）。
- PreprocessClient(env=None, log=None, worker_cmd=None)：父进程客户端，
  经子进程 --worker 以帧协议调用 ping/vad/chunk/preview/finalize 等。
- SessionPreprocessor.process_chunk(chunk_pcm) -> (out_pcm, info)
- SessionPreprocessor.process_preview(window_pcm) -> (out_pcm, info)
- SessionPreprocessor.finalize() -> info
- preprocess_wav_file(input_wav, output_wav, *, env=None, log=None) -> dict
- CLI: python3 voice-dictate-preprocess.py --input IN --output OUT [--meta META]
       python3 voice-dictate-preprocess.py --vad-only --input WAV
       python3 voice-dictate-preprocess.py --worker
"""
import argparse
import array
import collections
import ctypes
import json
import math
import os
import struct
import subprocess
import sys
import threading
import time
import traceback
import wave
from concurrent.futures import ThreadPoolExecutor

SR = 16000
SW = 2
_FADE_SAMP = int(0.010 * SR)  # 10ms 淡入淡出

__all__ = [
    "create_session_preprocessor",
    "preprocess_wav_file",
    "SessionPreprocessor",
    "SileroVadAdapter",
    "PreprocessClient",
    "RpcTimeout",
    "RpcError",
    "WorkerDied",
    "load_config",
    "main",
]

# Silero VAD 固定窗长（样本，16kHz）。任何喂入都必须恰好是这个长度。
VAD_WINDOW_SIZE = 512


def _env_str(env, name, default):
    try:
        v = env.get(name)
    except Exception:
        v = None
    if v is None or v == "":
        return default
    return str(v)


def _parse_float(env, name, default):
    raw = _env_str(env, name, None)
    if raw is None:
        return float(default)
    try:
        return float(raw)
    except (TypeError, ValueError):
        return float(default)


def _parse_int(env, name, default):
    raw = _env_str(env, name, None)
    if raw is None:
        return int(default)
    try:
        return int(float(raw))
    except (TypeError, ValueError):
        return int(default)


def _parse_flag(env, name, default=True):
    raw = _env_str(env, name, None)
    if raw is None:
        return bool(default)
    return str(raw).strip().lower() not in ("0", "false", "no", "off", "")


def _home_dir(env):
    h = None
    try:
        h = env.get("HOME")
    except Exception:
        h = None
    if h:
        return os.path.expanduser(str(h))
    return os.path.expanduser("~")


def _path_from(env, name, default):
    v = _env_str(env, name, None)
    if v is None:
        return default
    return os.path.expanduser(str(v))


class _Config:
    """环境变量快照（创建时解析一次，之后不受环境变化影响）。"""

    def __init__(self, env):
        home = _home_dir(env)
        base = os.path.join(home, ".local", "share", "voice-dictate")
        self.enabled = _parse_flag(env, "VD_PREPROCESS", True)
        self.subwin_s = _parse_float(env, "VD_PREPROCESS_SUBWIN_S", 2.5)
        if not (self.subwin_s > 0):
            self.subwin_s = 2.5
        self.cluster_threshold = _parse_float(env, "VD_CLUSTER_THRESHOLD", 0.50)
        self.reject_threshold = _parse_float(env, "VD_REJECT_THRESHOLD", 0.38)
        self.alt_cluster_threshold = _parse_float(env, "VD_ALT_CLUSTER_THRESHOLD", 0.55)
        self.primary_min_share = _parse_float(env, "VD_PRIMARY_MIN_SHARE", 0.40)
        self.primary_min_ratio = _parse_float(env, "VD_PRIMARY_MIN_RATIO", 1.25)
        self.embed_threads = _parse_int(env, "VD_EMBED_THREADS", 2)
        if self.embed_threads < 1:
            self.embed_threads = 1
        self.budget_s = _parse_float(env, "VD_PREPROCESS_BUDGET_S", 2.0)
        if self.budget_s < 0:
            self.budget_s = 2.0
        denoise_raw = (_env_str(env, "VD_PREPROCESS_DENOISE", "auto") or "auto").strip().lower()
        if denoise_raw in ("0", "off", "false", "no"):
            self.denoise_mode = "off"
        elif denoise_raw in ("1", "on", "true", "yes"):
            self.denoise_mode = "on"
        else:
            self.denoise_mode = "auto"
        self.denoise_snr_db = _parse_float(env, "VD_DENOISE_SNR_DB", 10.0)
        self.denoise_max_s = _parse_float(env, "VD_DENOISE_MAX_S", 12.0)
        if self.denoise_max_s < 0:
            self.denoise_max_s = 12.0
        self.denoise_atten_db = _parse_float(env, "VD_DENOISE_ATTEN_LIMIT_DB", 12.0)
        self.denoise_threads = _parse_int(env, "VD_DENOISE_THREADS", 1)
        if self.denoise_threads < 1:
            self.denoise_threads = 1
        self.anchor_merge_threshold = _parse_float(env, "VD_ANCHOR_MERGE_THRESHOLD", 0.55)
        self.anchor_ignore_threshold = _parse_float(env, "VD_ANCHOR_IGNORE_THRESHOLD", 0.40)
        self.anchor_reject_threshold = _parse_float(env, "VD_ANCHOR_REJECT_THRESHOLD", 0.35)
        self.anchor_min_s = _parse_float(env, "VD_ANCHOR_MIN_S", 6.0)
        if self.anchor_min_s < 0:
            self.anchor_min_s = 6.0
        self.embed_model = _path_from(
            env, "VD_EMBED_MODEL",
            _path_from(env, "VD_EMBEDDING_MODEL",
                       os.path.join(base, "models", "campplus_zh.onnx")))
        lib_dir = _env_str(env, "VD_SHARPA_LIB_DIR", None)
        if lib_dir is None:
            lib_dir = _env_str(env, "VD_SHERPA_LIB_DIR", None)
        if lib_dir is None:
            lib_dir = os.path.join(base, "sherpa", "lib")
        else:
            lib_dir = os.path.expanduser(str(lib_dir))
        self.sherpa_lib_dir = lib_dir
        self.denoise_model = _path_from(
            env, "VD_DENOISE_MODEL",
            os.path.join(base, "models", "dpdfnet_baseline.onnx"))
        self.base_dir = base
        self.vad_model = _path_from(
            env, "VD_VAD_MODEL",
            os.path.join(base, "models", "silero_vad_v5.onnx"))
        self.vad_threshold = _parse_float(env, "VD_VAD_THRESHOLD", 0.5)
        self.vad_min_silence_s = _parse_float(env, "VD_VAD_MIN_SILENCE_S", 0.15)
        self.vad_min_speech_s = _parse_float(env, "VD_VAD_MIN_SPEECH_S", 0.25)
        self.vad_max_speech_s = _parse_float(env, "VD_VAD_MAX_SPEECH_S", 20.0)
        self.vad_window_size = VAD_WINDOW_SIZE
        self.vad_num_threads = 1
        # RPC 超时（冻结初版值；VD_RPC_* 优先，其次 VD_VAD_TIMEOUT_S）
        rpc_ping = _env_str(env, "VD_RPC_PING_TIMEOUT_S", None)
        self.rpc_ping_timeout_s = _parse_float(env, "VD_RPC_PING_TIMEOUT_S", 1.0) if rpc_ping is not None else 1.0
        if not (self.rpc_ping_timeout_s > 0):
            self.rpc_ping_timeout_s = 1.0
        rpc_vad = _env_str(env, "VD_RPC_VAD_TIMEOUT_S", None)
        if rpc_vad is not None:
            self.vad_timeout_s = _parse_float(env, "VD_RPC_VAD_TIMEOUT_S", 2.0)
        else:
            self.vad_timeout_s = _parse_float(env, "VD_VAD_TIMEOUT_S", 2.0)
        if not (self.vad_timeout_s > 0):
            self.vad_timeout_s = 2.0
        self.rpc_vad_timeout_s = self.vad_timeout_s
        self.rpc_chunk_timeout_s = _parse_float(env, "VD_RPC_CHUNK_TIMEOUT_S", 5.0)
        if not (self.rpc_chunk_timeout_s > 0):
            self.rpc_chunk_timeout_s = 5.0
        self.rpc_preview_timeout_s = _parse_float(env, "VD_RPC_PREVIEW_TIMEOUT_S", 5.0)
        if not (self.rpc_preview_timeout_s > 0):
            self.rpc_preview_timeout_s = 5.0
        self.rpc_finalize_timeout_s = _parse_float(env, "VD_RPC_FINALIZE_TIMEOUT_S", 30.0)
        if not (self.rpc_finalize_timeout_s > 0):
            self.rpc_finalize_timeout_s = 30.0
        self.work_dir = _path_from(env, "VD_WORK_DIR", os.path.join(base, "work"))


def load_config(env=None):
    """公开入口：解析环境快照为 _Config（env=None 时用 os.environ）。"""
    return _Config(os.environ if env is None else env)


# ---------------- sherpa-onnx ctypes 绑定（结构照 c-api.h） ----------------

class _EmbConfig(ctypes.Structure):
    _fields_ = [("model", ctypes.c_char_p), ("num_threads", ctypes.c_int32),
                ("debug", ctypes.c_int32), ("provider", ctypes.c_char_p)]


class _DpdfCfg(ctypes.Structure):
    _fields_ = [("model", ctypes.c_char_p), ("attenuation_limit_db", ctypes.c_float)]


class _GtcrnCfg(ctypes.Structure):
    _fields_ = [("model", ctypes.c_char_p)]


class _VoxCfg(ctypes.Structure):
    _fields_ = [("enroll_model", ctypes.c_char_p), ("chunk_model", ctypes.c_char_p),
                ("voice_sample", ctypes.c_char_p)]


class _DenoiserModelCfg(ctypes.Structure):
    _fields_ = [("gtcrn", _GtcrnCfg), ("num_threads", ctypes.c_int32),
                ("debug", ctypes.c_int32), ("provider", ctypes.c_char_p),
                ("dpdfnet", _DpdfCfg), ("voxlock", _VoxCfg)]


class _DenoiserCfg(ctypes.Structure):
    _fields_ = [("model", _DenoiserModelCfg)]


class _DenoisedAudio(ctypes.Structure):
    _fields_ = [("samples", ctypes.POINTER(ctypes.c_float)),
                ("n", ctypes.c_int32), ("sample_rate", ctypes.c_int32)]


# ---- Silero VAD v5（sherpa-onnx v2.0.4 c-api.h 结构）----

class _SileroVadCfg(ctypes.Structure):
    _fields_ = [("model", ctypes.c_char_p), ("threshold", ctypes.c_float),
                ("min_silence_duration", ctypes.c_float),
                ("min_speech_duration", ctypes.c_float),
                ("window_size", ctypes.c_int32),
                ("max_speech_duration", ctypes.c_float)]


class _TenVadCfg(ctypes.Structure):
    _fields_ = [("model", ctypes.c_char_p), ("threshold", ctypes.c_float),
                ("min_silence_duration", ctypes.c_float),
                ("min_speech_duration", ctypes.c_float),
                ("window_size", ctypes.c_int32),
                ("max_speech_duration", ctypes.c_float)]


class _VadModelCfg(ctypes.Structure):
    _fields_ = [("silero_vad", _SileroVadCfg), ("sample_rate", ctypes.c_int32),
                ("num_threads", ctypes.c_int32), ("provider", ctypes.c_char_p),
                ("debug", ctypes.c_int32), ("ten_vad", _TenVadCfg)]


class _SpeechSegment(ctypes.Structure):
    _fields_ = [("start", ctypes.c_int64),
                ("samples", ctypes.POINTER(ctypes.c_float)),
                ("n", ctypes.c_int32)]


_sherpa_lib = None
_sherpa_lib_error = None
_sherpa_setup_done = False
_sherpa_lib_lock = threading.Lock()


def _setup_sherpa_lib(lib):
    global _sherpa_setup_done
    if _sherpa_setup_done:
        return lib
    vp = ctypes.c_void_p
    lib.SherpaOnnxCreateSpeakerEmbeddingExtractor.restype = vp
    lib.SherpaOnnxCreateSpeakerEmbeddingExtractor.argtypes = [ctypes.POINTER(_EmbConfig)]
    lib.SherpaOnnxDestroySpeakerEmbeddingExtractor.restype = None
    lib.SherpaOnnxDestroySpeakerEmbeddingExtractor.argtypes = [vp]
    lib.SherpaOnnxSpeakerEmbeddingExtractorDim.restype = ctypes.c_int32
    lib.SherpaOnnxSpeakerEmbeddingExtractorDim.argtypes = [vp]
    lib.SherpaOnnxSpeakerEmbeddingExtractorCreateStream.restype = vp
    lib.SherpaOnnxSpeakerEmbeddingExtractorCreateStream.argtypes = [vp]
    lib.SherpaOnnxDestroyOnlineStream.restype = None
    lib.SherpaOnnxDestroyOnlineStream.argtypes = [vp]
    lib.SherpaOnnxOnlineStreamAcceptWaveform.restype = None
    lib.SherpaOnnxOnlineStreamAcceptWaveform.argtypes = [
        vp, ctypes.c_int32, ctypes.POINTER(ctypes.c_float), ctypes.c_int32]
    lib.SherpaOnnxOnlineStreamInputFinished.restype = None
    lib.SherpaOnnxOnlineStreamInputFinished.argtypes = [vp]
    lib.SherpaOnnxSpeakerEmbeddingExtractorIsReady.restype = ctypes.c_int32
    lib.SherpaOnnxSpeakerEmbeddingExtractorIsReady.argtypes = [vp, vp]
    lib.SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding.restype = ctypes.POINTER(ctypes.c_float)
    lib.SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding.argtypes = [vp, vp]
    lib.SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding.restype = None
    lib.SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding.argtypes = [ctypes.POINTER(ctypes.c_float)]
    lib.SherpaOnnxCreateOfflineSpeechDenoiser.restype = vp
    lib.SherpaOnnxCreateOfflineSpeechDenoiser.argtypes = [ctypes.POINTER(_DenoiserCfg)]
    lib.SherpaOnnxDestroyOfflineSpeechDenoiser.restype = None
    lib.SherpaOnnxDestroyOfflineSpeechDenoiser.argtypes = [vp]
    lib.SherpaOnnxOfflineSpeechDenoiserGetSampleRate.restype = ctypes.c_int32
    lib.SherpaOnnxOfflineSpeechDenoiserGetSampleRate.argtypes = [vp]
    lib.SherpaOnnxOfflineSpeechDenoiserRun.restype = ctypes.POINTER(_DenoisedAudio)
    lib.SherpaOnnxOfflineSpeechDenoiserRun.argtypes = [
        vp, ctypes.POINTER(ctypes.c_float), ctypes.c_int32, ctypes.c_int32]
    lib.SherpaOnnxDestroyDenoisedAudio.restype = None
    lib.SherpaOnnxDestroyDenoisedAudio.argtypes = [ctypes.POINTER(_DenoisedAudio)]
    # VAD（Silero v5）
    lib.SherpaOnnxCreateVoiceActivityDetector.restype = vp
    lib.SherpaOnnxCreateVoiceActivityDetector.argtypes = [
        ctypes.POINTER(_VadModelCfg), ctypes.c_float]
    lib.SherpaOnnxDestroyVoiceActivityDetector.restype = None
    lib.SherpaOnnxDestroyVoiceActivityDetector.argtypes = [vp]
    lib.SherpaOnnxVoiceActivityDetectorAcceptWaveform.restype = None
    lib.SherpaOnnxVoiceActivityDetectorAcceptWaveform.argtypes = [
        vp, ctypes.POINTER(ctypes.c_float), ctypes.c_int32]
    lib.SherpaOnnxVoiceActivityDetectorEmpty.restype = ctypes.c_int32
    lib.SherpaOnnxVoiceActivityDetectorEmpty.argtypes = [vp]
    lib.SherpaOnnxVoiceActivityDetectorDetected.restype = ctypes.c_int32
    lib.SherpaOnnxVoiceActivityDetectorDetected.argtypes = [vp]
    lib.SherpaOnnxVoiceActivityDetectorFront.restype = ctypes.POINTER(_SpeechSegment)
    lib.SherpaOnnxVoiceActivityDetectorFront.argtypes = [vp]
    lib.SherpaOnnxVoiceActivityDetectorPop.restype = None
    lib.SherpaOnnxVoiceActivityDetectorPop.argtypes = [vp]
    lib.SherpaOnnxVoiceActivityDetectorClear.restype = None
    lib.SherpaOnnxVoiceActivityDetectorClear.argtypes = [vp]
    lib.SherpaOnnxVoiceActivityDetectorReset.restype = None
    lib.SherpaOnnxVoiceActivityDetectorReset.argtypes = [vp]
    lib.SherpaOnnxVoiceActivityDetectorFlush.restype = None
    lib.SherpaOnnxVoiceActivityDetectorFlush.argtypes = [vp]
    lib.SherpaOnnxDestroySpeechSegment.restype = None
    lib.SherpaOnnxDestroySpeechSegment.argtypes = [ctypes.POINTER(_SpeechSegment)]
    _sherpa_setup_done = True
    return lib


def _get_sherpa_lib(lib_dir):
    """惰性加载 sherpa 库：先 RTLD_GLOBAL 载 libonnxruntime 再载 c-api。"""
    global _sherpa_lib, _sherpa_lib_error
    with _sherpa_lib_lock:
        if _sherpa_lib is not None:
            return _sherpa_lib
        if _sherpa_lib_error is not None:
            raise RuntimeError(_sherpa_lib_error)
        try:
            ort_path = os.path.join(lib_dir, "libonnxruntime.so")
            api_path = os.path.join(lib_dir, "libsherpa-onnx-c-api.so")
            if not os.path.isfile(ort_path):
                raise FileNotFoundError("libonnxruntime.so not found in sherpa lib dir: " + str(lib_dir))
            if not os.path.isfile(api_path):
                raise FileNotFoundError("libsherpa-onnx-c-api.so not found in sherpa lib dir: " + str(lib_dir))
            ctypes.CDLL(ort_path, mode=ctypes.RTLD_GLOBAL)
            lib = ctypes.CDLL(api_path, mode=ctypes.RTLD_GLOBAL)
            _setup_sherpa_lib(lib)
            _sherpa_lib = lib
            return lib
        except Exception as exc:
            _sherpa_lib_error = str(exc)
            raise


def _float_buf(samples_f):
    n = len(samples_f)
    if n <= 0:
        return (ctypes.c_float * 1)(0.0), 0
    buf = (ctypes.c_float * n).from_buffer(samples_f)
    return buf, n


class _Embedder:
    def __init__(self, lib, model_path, num_threads):
        self.lib = lib
        self._keep = []
        cfg = _EmbConfig()
        mb = os.fsencode(str(model_path))
        pb = b"cpu"
        self._keep += [mb, pb]
        cfg.model = mb
        cfg.num_threads = int(num_threads)
        cfg.debug = 0
        cfg.provider = pb
        self.ptr = lib.SherpaOnnxCreateSpeakerEmbeddingExtractor(ctypes.byref(cfg))
        if not self.ptr:
            raise RuntimeError("CreateSpeakerEmbeddingExtractor failed: " + str(model_path))
        self.dim = int(lib.SherpaOnnxSpeakerEmbeddingExtractorDim(self.ptr))

    def embedding(self, samples_f, sample_rate=SR):
        lib = self.lib
        stream = lib.SherpaOnnxSpeakerEmbeddingExtractorCreateStream(self.ptr)
        if not stream:
            raise RuntimeError("SpeakerEmbeddingExtractorCreateStream failed")
        try:
            buf, n = _float_buf(samples_f)
            lib.SherpaOnnxOnlineStreamAcceptWaveform(stream, int(sample_rate), buf, n)
            lib.SherpaOnnxOnlineStreamInputFinished(stream)
            if not lib.SherpaOnnxSpeakerEmbeddingExtractorIsReady(self.ptr, stream):
                return None
            p = lib.SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding(self.ptr, stream)
            if not p:
                return None
            try:
                return [p[i] for i in range(self.dim)]
            finally:
                lib.SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding(p)
        finally:
            lib.SherpaOnnxDestroyOnlineStream(stream)


class _Denoiser:
    def __init__(self, lib, model_path, num_threads=1, attenuation_limit_db=12.0):
        self.lib = lib
        self._keep = []
        cfg = _DenoiserCfg()
        mb = os.fsencode(str(model_path))
        pb = b"cpu"
        self._keep += [mb, pb]
        cfg.model.dpdfnet.model = mb
        cfg.model.dpdfnet.attenuation_limit_db = float(attenuation_limit_db)
        cfg.model.num_threads = int(num_threads)
        cfg.model.debug = 0
        cfg.model.provider = pb
        self.ptr = lib.SherpaOnnxCreateOfflineSpeechDenoiser(ctypes.byref(cfg))
        if not self.ptr:
            raise RuntimeError("CreateOfflineSpeechDenoiser failed: " + str(model_path))
        self.sample_rate = int(lib.SherpaOnnxOfflineSpeechDenoiserGetSampleRate(self.ptr))

    def run(self, samples_f, sample_rate=SR):
        lib = self.lib
        buf, n = _float_buf(samples_f)
        p = lib.SherpaOnnxOfflineSpeechDenoiserRun(self.ptr, buf, n, int(sample_rate))
        if not p:
            raise RuntimeError("OfflineSpeechDenoiserRun returned NULL")
        try:
            a = p.contents
            return [a.samples[i] for i in range(int(a.n))], int(a.sample_rate)
        finally:
            lib.SherpaOnnxDestroyDenoisedAudio(p)

    def close(self):
        if getattr(self, "ptr", None):
            try:
                self.lib.SherpaOnnxDestroyOfflineSpeechDenoiser(self.ptr)
            except Exception:
                pass
            self.ptr = None

    @property
    def sample_rate_value(self):
        return self.sample_rate


class SileroVadAdapter:
    """Silero VAD v5 独立请求适配器（每 handle 串行使用，调用方加锁）。

    不变量：每次 run_pcm 都 reset+clear 开头；仅通过 _feed_window
    喂入恰好 window_size(512) 个 float 样本的一窗；尾部不足一窗的
    样本零填充成一整窗再喂；最后 Flush 并 drain 全部 SpeechSegment。
    这样单元测试可 monkeypatch _feed_window 断言长度==512 且尾窗被喂。
    """

    def __init__(self, cfg=None, *, lib_dir=None, model_path=None,
                 threshold=None, min_silence_s=None, min_speech_s=None,
                 max_speech_s=None, window_size=VAD_WINDOW_SIZE,
                 num_threads=1, lib=None):
        cfg = cfg if cfg is not None else load_config()
        self.cfg = cfg
        self.lib_dir = lib_dir if lib_dir is not None else cfg.sherpa_lib_dir
        self.model_path = model_path if model_path is not None else cfg.vad_model
        self.threshold = float(cfg.vad_threshold if threshold is None else threshold)
        self.min_silence_s = float(cfg.vad_min_silence_s if min_silence_s is None else min_silence_s)
        self.min_speech_s = float(cfg.vad_min_speech_s if min_speech_s is None else min_speech_s)
        self.max_speech_s = float(cfg.vad_max_speech_s if max_speech_s is None else max_speech_s)
        self.window_size = int(window_size)
        self.num_threads = int(num_threads)
        self.sample_rate = SR
        self._keep = []
        self._closed = False
        if not os.path.isfile(str(self.model_path)):
            raise FileNotFoundError("vad model not found: " + str(self.model_path))
        self.lib = lib if lib is not None else _get_sherpa_lib(self.lib_dir)
        vcfg = _VadModelCfg()
        mb = os.fsencode(str(self.model_path))
        pb = b"cpu"
        self._keep += [mb, pb]
        vcfg.silero_vad.model = mb
        vcfg.silero_vad.threshold = float(self.threshold)
        vcfg.silero_vad.min_silence_duration = float(self.min_silence_s)
        vcfg.silero_vad.min_speech_duration = float(self.min_speech_s)
        vcfg.silero_vad.window_size = int(self.window_size)
        vcfg.silero_vad.max_speech_duration = float(self.max_speech_s)
        vcfg.sample_rate = int(SR)
        vcfg.num_threads = int(self.num_threads)
        vcfg.provider = pb
        vcfg.debug = 0
        self.ptr = self.lib.SherpaOnnxCreateVoiceActivityDetector(
            ctypes.byref(vcfg), ctypes.c_float(60.0))
        if not self.ptr:
            raise RuntimeError("CreateVoiceActivityDetector failed: " + str(self.model_path))

    # 唯一喂入点：window_f 必须是恰好 window_size 长的 float 序列。
    def _feed_window(self, window_f):
        if len(window_f) != self.window_size:
            raise ValueError("VAD window must be exactly %d samples, got %d" % (self.window_size, len(window_f)))
        buf = (ctypes.c_float * self.window_size)(*window_f)
        self.lib.SherpaOnnxVoiceActivityDetectorAcceptWaveform(
            self.ptr, buf, int(self.window_size))

    def _drain(self):
        out = []
        lib = self.lib
        while not lib.SherpaOnnxVoiceActivityDetectorEmpty(self.ptr):
            p = lib.SherpaOnnxVoiceActivityDetectorFront(self.ptr)
            if not p:
                break
            try:
                seg = p.contents
                start = int(seg.start)
                n = int(seg.n)
                out.append((start, start + n))
            finally:
                lib.SherpaOnnxDestroySpeechSegment(p)
                lib.SherpaOnnxVoiceActivityDetectorPop(self.ptr)
        return out

    def run_pcm(self, pcm_bytes):
        """s16le/mono/16k PCM -> sorted [(start,end),...]（样本）。空 PCM -> []。"""
        if self._closed or not getattr(self, "ptr", None):
            raise RuntimeError("SileroVadAdapter closed")
        if pcm_bytes is None:
            return []
        raw = bytes(pcm_bytes)
        n = (len(raw) // SW) * SW
        if n <= 0:
            return []
        arr = array.array("h")
        arr.frombytes(raw[:n])
        if sys.byteorder == "big":
            arr.byteswap()
        lib = self.lib
        lib.SherpaOnnxVoiceActivityDetectorReset(self.ptr)
        lib.SherpaOnnxVoiceActivityDetectorClear(self.ptr)
        w = self.window_size
        total = len(arr)
        pos = 0
        while pos < total:
            chunk = arr[pos:pos + w]
            if len(chunk) < w:
                window = [float(v) / 32768.0 for v in chunk] + [0.0] * (w - len(chunk))
            else:
                window = [float(v) / 32768.0 for v in chunk]
            self._feed_window(window)
            pos += w
        lib.SherpaOnnxVoiceActivityDetectorFlush(self.ptr)
        segs = self._drain()
        segs.sort()
        return segs

    # 别名便于测试/调用方习惯
    run = run_pcm

    def close(self):
        if not self._closed and getattr(self, "ptr", None):
            try:
                self.lib.SherpaOnnxDestroyVoiceActivityDetector(self.ptr)
            except Exception:
                pass
            self.ptr = None
        self._closed = True

    def __enter__(self):
        return self

    def __exit__(self, *a):
        self.close()



def _overlap_bytes(prev, cur):
    """最大重叠字节数：prev 的后缀 == cur 的前缀，偶数（s16le 样本对齐）。

    快速路径：取 cur 前缀锚点在 prev 中找最靠后位置并逐级收缩验证；
    无锚点命中时退回小长度全扫（<=512B 偶数长）。无匹配返回 0。
    """
    if not prev or not cur:
        return 0
    maxk = min(len(prev), len(cur)) & ~1
    if maxk <= 0:
        return 0
    anchor_len = min(64, maxk) & ~1
    # 全长即短（<=64B）时直接逐级验证，避免锚点搜索漏检短重叠
    if maxk <= 64:
        k = maxk
        while k >= 2:
            if bytes(prev[-k:]) == bytes(cur[:k]):
                return k
            k -= 2
        return 0
    if anchor_len >= 2:
        anchor = bytes(cur[:anchor_len])
        start = 0
        while True:
            pos = prev.find(anchor, start)
            if pos < 0:
                break
            k = len(prev) - pos
            if k <= len(cur) and (k & 1) == 0 and bytes(prev[-k:]) == bytes(cur[:k]):
                return k
            start = pos + 1
    limit = min(maxk, 512)
    k = limit
    while k >= 2:
        if bytes(prev[-k:]) == bytes(cur[:k]):
            return k
        k -= 2
    return 0


# ---------------- PCM / 向量小工具 ----------------

def _samples_from_pcm(pcm):
    n = (len(pcm) // SW) * SW
    arr = array.array("h")
    if n:
        arr.frombytes(bytes(pcm[:n]))
    return arr


def _pcm_from_samples(arr):
    return arr.tobytes()


def _rms_of(arr, start, end):
    if end <= start or start >= len(arr):
        return 0.0
    start = max(0, start)
    end = min(len(arr), end)
    if end <= start:
        return 0.0
    seg = arr[start:end]
    ss = 0
    for v in seg:
        ss += int(v) * int(v)
    return math.sqrt(ss / len(seg)) / 32768.0


def _rms_of_ranges(arr, ranges):
    total = 0
    ss = 0.0
    for (s, e) in ranges:
        s = max(0, int(s))
        e = min(len(arr), int(e))
        if e <= s:
            continue
        seg = arr[s:e]
        acc = 0
        for v in seg:
            acc += int(v) * int(v)
        ss += acc
        total += len(seg)
    if total <= 0:
        return 0.0, 0
    return math.sqrt(ss / total) / 32768.0, total


def _normalize(vec):
    if vec is None:
        return None
    n = math.sqrt(sum(float(x) * float(x) for x in vec))
    if n <= 0 or not math.isfinite(n):
        return None
    return [float(x) / n for x in vec]


def _cos(a, b):
    if a is None or b is None:
        return 0.0
    return sum(float(x) * float(y) for x, y in zip(a, b))


def _clip_segments(segments, total):
    out = []
    try:
        items = list(segments) if segments is not None else []
    except Exception:
        return []
    for it in items:
        try:
            s, e = int(it[0]), int(it[1])
        except Exception:
            continue
        s = max(0, min(total, s))
        e = max(0, min(total, e))
        if e > s:
            out.append((s, e))
    out.sort()
    merged = []
    for s, e in out:
        if merged and s <= merged[-1][1]:
            if e > merged[-1][1]:
                merged[-1] = (merged[-1][0], e)
        else:
            merged.append((s, e))
    return merged


def _non_speech_ranges(segments, total):
    ranges = []
    cur = 0
    for s, e in segments:
        if s > cur:
            ranges.append((cur, s))
        cur = max(cur, e)
    if cur < total:
        ranges.append((cur, total))
    return ranges


def _build_windows(samples, segments, subwin_s):
    max_samp = max(1, int(float(subwin_s) * SR))
    windows = []
    for (s, e) in segments:
        dur = e - s
        if dur <= 0:
            continue
        nwin = int(math.ceil(dur / max_samp)) if max_samp > 0 else 1
        if nwin < 1:
            nwin = 1
        base = dur // nwin
        rem = dur % nwin
        cur = s
        for i in range(nwin):
            size = base + (1 if i < rem else 0)
            if size <= 0:
                continue
            seg_end = cur + size
            windows.append({
                "start": cur,
                "end": seg_end,
                "dur_s": size / SR,
                "rms": _rms_of(samples, cur, seg_end),
                "emb": None,
                "cluster": -1,
            })
            cur = seg_end
    windows.sort(key=lambda w: w["start"])
    return windows


def _apply_mutes(arr, ranges):
    """在 int16 数组原地施加零衰减掩蔽（10ms 线性淡入淡出）。"""
    fade = _FADE_SAMP
    for (s0, e0) in ranges:
        s = max(0, int(s0))
        e = min(len(arr), int(e0))
        if e <= s:
            continue
        seg = arr[s:e]
        length = e - s
        arr[s:e] = array.array("h", bytes(2 * length))
        f = min(fade, length)
        if f > 0:
            for i in range(f):
                factor = 1.0 - (i + 1) / float(fade)
                if factor < 0.0:
                    factor = 0.0
                arr[s + i] = int(round(seg[i] * factor))
            for j in range(f):
                pos = e - f + j
                factor = j / float(fade)
                arr[pos] = int(round(seg[pos - s] * factor))
    return arr


def _floats_of(arr, start, end):
    seg = arr[start:end]
    return array.array("f", (float(v) / 32768.0 for v in seg))


def _samples_from_floats(floats, total):
    out = array.array("h", bytes(2 * total))
    n = min(total, len(floats))
    for i in range(n):
        v = float(floats[i])
        if not math.isfinite(v):
            v = 0.0
        q = int(round(v * 32768.0))
        if q > 32767:
            q = 32767
        elif q < -32768:
            q = -32768
        out[i] = q
    return out


# ---------------- 聚类 / 主簇 ----------------

def _centroid(cluster):
    return _normalize(cluster["sum"])


def _copy_clusters(clusters):
    return [{"sum": list(c["sum"]), "dur": float(c["dur"]),
             "rms_sum": float(c["rms_sum"])} for c in clusters]


def _cluster_windows(clusters, windows, threshold):
    """贪心 leader 聚类（原地改 clusters 与 window.cluster）。

    <1.0s 窗 emb 为 None（不算嵌入），不建簇、不更新质心、不入簇统计。
    """
    for w in windows:
        emb = w.get("emb")
        if emb is None:
            w["cluster"] = -1
            continue
        best_idx = -1
        best_cos = -2.0
        for idx, c in enumerate(clusters):
            v = _cos(emb, _centroid(c))
            if v > best_cos:
                best_cos = v
                best_idx = idx
        dur = float(w["dur_s"])
        if best_idx >= 0 and best_cos >= threshold:
            idx = best_idx
            if dur >= 1.0:
                c = clusters[idx]
                ssum = c["sum"]
                dim = len(emb)
                if len(ssum) < dim:
                    ssum.extend([0.0] * (dim - len(ssum)))
                for i in range(dim):
                    ssum[i] += emb[i] * dur
                c["dur"] = float(c["dur"]) + dur
                c["rms_sum"] = float(c["rms_sum"]) + float(w["rms"]) * dur
            w["cluster"] = idx
        else:
            if dur >= 1.0:
                clusters.append({
                    "sum": [float(x) * dur for x in emb],
                    "dur": dur,
                    "rms_sum": float(w["rms"]) * dur,
                })
                w["cluster"] = len(clusters) - 1
            else:
                w["cluster"] = -1
    return clusters


def _primary_info(clusters, min_share, min_ratio):
    details = []
    scores = []
    for idx, c in enumerate(clusters):
        dur = float(c["dur"])
        mean_rms = (float(c["rms_sum"]) / dur) if dur > 0 else 0.0
        details.append({"index": idx, "duration_s": round(dur, 4),
                        "mean_rms": round(mean_rms, 6)})
    if not clusters:
        return {"primary": None, "share": 0.0, "ratio": None,
                "scores": [], "details": details}
    max_rms = max((d["mean_rms"] for d in details), default=0.0)
    for d in details:
        dur = d["duration_s"]
        raw_dur = float(clusters[d["index"]]["dur"])
        factor = 0.5 + 0.5 * (d["mean_rms"] / max_rms) if max_rms > 0 else 0.5
        score = raw_dur * factor
        scores.append(score)
        d["score"] = round(score, 4)
    total_score = sum(scores)
    top_idx = max(range(len(scores)), key=lambda i: scores[i]) if scores else None
    share = (scores[top_idx] / total_score) if (top_idx is not None and total_score > 0) else 0.0
    ordered = sorted(scores, reverse=True)
    ratio = None
    if len(ordered) >= 2 and ordered[1] > 0:
        ratio = ordered[0] / ordered[1]
    primary = None
    if (len(clusters) >= 2 and top_idx is not None and ratio is not None
            and share >= min_share and ratio >= min_ratio):
        primary = top_idx
    return {"primary": primary, "top": top_idx,
            "share": float(share),
            "ratio": (float(ratio) if ratio is not None else None),
            "scores": [round(float(x), 4) for x in scores],
            "details": details}


def _muted_ranges_for(windows, clusters, primary, reject_threshold, alt_threshold):
    if primary is None or primary >= len(clusters) or len(clusters) < 2:
        return []
    centroids = [_centroid(c) for c in clusters]
    primary_c = centroids[primary]
    ranges = []
    for w in windows:
        emb = w.get("emb")
        if emb is None or float(w["dur_s"]) < 1.5:
            continue
        if _cos(emb, primary_c) > reject_threshold:
            continue
        alt_best = -2.0
        for idx, cen in enumerate(centroids):
            if idx == primary:
                continue
            v = _cos(emb, cen)
            if v > alt_best:
                alt_best = v
        if alt_best >= alt_threshold:
            ranges.append((int(w["start"]), int(w["end"])))
    ranges.sort()
    return ranges


def _write_wav(path, pcm, sample_rate=SR):
    parent = os.path.dirname(os.path.abspath(str(path)))
    if parent:
        os.makedirs(parent, exist_ok=True)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(int(sample_rate))
        w.writeframes(bytes(pcm))


def _read_wav_mono16(path):
    with wave.open(str(path), "rb") as w:
        sr = w.getframerate()
        ch = w.getnchannels()
        sw = w.getsampwidth()
        n = w.getnframes()
        params = (sr, ch, sw, n)
        raw = w.readframes(n)
    if sw != 2:
        raise ValueError("expected 16-bit PCM wav, got sampwidth=%d" % sw)
    arr = _samples_from_pcm(raw)
    if ch and ch > 1:
        arr = arr[::ch]
    return sr, params, arr.tobytes(), raw


class _BudgetExceeded(Exception):
    pass


class SessionPreprocessor:
    """会话级预处理器：累计窗聚类（终稿）+ 独立预览锚点，状态仅内存。"""

    def __init__(self, vad_fn=None, log=None, env=None):
        self._env = os.environ if env is None else env
        self._cfg = _Config(self._env)
        self._vad_fn = vad_fn
        self._log_fn = log
        self._lock = threading.RLock()
        self._model_lock = threading.Lock()
        self._sig_logged = set()
        self._embedder = None
        self._embed_error = None
        self.embed_dim = None
        self._denoiser = None
        self._denoise_error = None
        self._denoise_disabled = False
        self._vad_adapter = None
        self._vad_error = None
        self._clusters = []
        self._chunks = []
        self._processed_any = False
        # 预览临时锚点（独立状态，每对象/每会话重置）
        self._anchor_emb = None
        self._anchor_dur = 0.0
        self._anchor_windows = 0
        self._preview_last_pcm = None

    # ---------- 内部小工具 ----------
    def _log_once(self, key, msg):
        if key in self._sig_logged:
            return
        self._sig_logged.add(key)
        if self._log_fn is not None:
            try:
                self._log_fn(msg)
            except Exception:
                pass

    def _effective_enabled(self):
        return bool(self._cfg.enabled and self._embed_error is None)

    def _cluster_details(self, clusters):
        info = _primary_info(clusters, self._cfg.primary_min_share,
                             self._cfg.primary_min_ratio)
        return info

    def _base_info(self):
        pinfo = self._cluster_details(self._clusters)
        return {
            "enabled": self._effective_enabled(),
            "applied": False,
            "denoise": False,
            "clusters": len(self._clusters),
            "primary_share": round(float(pinfo["share"]), 4),
            "primary_ratio": (round(float(pinfo["ratio"]), 4)
                              if pinfo["ratio"] is not None else None),
            "primary_cluster": pinfo["primary"],
            "cluster_details": pinfo["details"],
            "embed_dim": self.embed_dim,
            "muted_windows": 0,
            "muted_s": 0.0,
            "ms": 0,
            "error": self._embed_error,
        }

    def _finish_ms(self, info, t0):
        info["ms"] = int(round((time.monotonic() - t0) * 1000.0))
        return info

    def _ensure_vad_adapter(self):
        if self._vad_adapter is not None:
            return True
        if self._vad_error is not None:
            return False
        try:
            with self._model_lock:
                ad = SileroVadAdapter(self._cfg)
            self._vad_adapter = ad
            return True
        except Exception as exc:
            self._vad_error = "vad-load-failed: %s" % exc
            self._log_once("vad-load", self._vad_error)
            return False

    # worker 预载：返回 (ok_embed, ok_denoise, ok_vad_internal)
    def preload(self):
        ok_e = self._ensure_embedder()
        ok_d = self._ensure_denoiser()
        ok_v = True if self._vad_fn is not None else self._ensure_vad_adapter()
        return ok_e, ok_d, ok_v

    def _ensure_embedder(self):
        if self._embedder is not None:
            return True
        if self._embed_error is not None:
            return False
        try:
            if not os.path.isfile(self._cfg.embed_model):
                raise FileNotFoundError("embed model not found: " + str(self._cfg.embed_model))
            lib = _get_sherpa_lib(self._cfg.sherpa_lib_dir)
            with self._model_lock:
                emb = _Embedder(lib, self._cfg.embed_model, self._cfg.embed_threads)
            self._embedder = emb
            self.embed_dim = int(emb.dim)
            return True
        except Exception as exc:
            self._embed_error = "embed-load-failed: %s" % exc
            self._log_once("embed-load", self._embed_error)
            return False

    def _ensure_denoiser(self):
        if self._denoiser is not None:
            return True
        if self._denoise_disabled or self._denoise_error is not None:
            return False
        try:
            if not os.path.isfile(self._cfg.denoise_model):
                raise FileNotFoundError("denoise model not found: " + str(self._cfg.denoise_model))
            lib = _get_sherpa_lib(self._cfg.sherpa_lib_dir)
            with self._model_lock:
                den = _Denoiser(lib, self._cfg.denoise_model,
                                num_threads=self._cfg.denoise_threads,
                                attenuation_limit_db=self._cfg.denoise_atten_db)
            self._denoiser = den
            return True
        except Exception as exc:
            self._denoise_error = "denoise-load-failed: %s" % exc
            self._denoise_disabled = True
            self._log_once("denoise-load", self._denoise_error)
            return False

    def _get_vad(self, pcm):
        """返回 (segments_or_None, error_or_None)。None=不可用，[]=无语音。"""
        if self._vad_fn is not None:
            try:
                result = self._vad_fn(pcm)
            except Exception as exc:
                self._log_once("vad-exc", "preprocess vad_fn failed: %s" % exc)
                return None, "vad-error: %s" % exc
            if result is None:
                return None, "vad-unavailable"
            try:
                segs = [(int(s), int(e)) for (s, e) in list(result)]
            except Exception as exc:
                self._log_once("vad-shape", "preprocess vad_fn bad result: %s" % exc)
                return None, "vad-error: %s" % exc
            return segs, None
        if not self._ensure_vad_adapter():
            return None, (self._vad_error or "vad-unavailable")
        try:
            with self._model_lock:
                segs = self._vad_adapter.run_pcm(bytes(pcm))
        except Exception as exc:
            self._log_once("vad-int-exc", "preprocess internal vad failed: %s" % exc)
            return None, "vad-error: %s" % exc
        return [(int(s), int(e)) for (s, e) in segs], None

    def _embed_windows(self, windows, samples, t0):
        for w in windows:
            if float(w["dur_s"]) < 1.0:
                w["emb"] = None
                continue
            if time.monotonic() - t0 > self._cfg.budget_s:
                raise _BudgetExceeded("budget-exceeded")
            floats = _floats_of(samples, int(w["start"]), int(w["end"]))
            with self._model_lock:
                emb = self._embedder.embedding(floats, SR)
            if emb is not None:
                w["emb"] = _normalize(emb)
            if time.monotonic() - t0 > self._cfg.budget_s:
                raise _BudgetExceeded("budget-exceeded")

    def _denoise_decision(self, samples, segments, total):
        """返回 (should, snr_db_or_None)。"""
        mode = self._cfg.denoise_mode
        if mode == "off":
            return False, None
        if total <= 0:
            return False, None
        speech_ranges = list(segments)
        if not speech_ranges:
            return False, None
        nonspeech = _non_speech_ranges(speech_ranges, total)
        speech_rms, speech_n = _rms_of_ranges(samples, speech_ranges)
        nonspeech_rms, nonspeech_n = _rms_of_ranges(samples, nonspeech)
        snr = None
        if speech_rms > 0 and nonspeech_rms > 0:
            snr = 20.0 * math.log10(speech_rms / nonspeech_rms)
        if mode == "on":
            return True, snr
        if nonspeech_n < int(0.5 * SR):
            return False, snr
        if snr is None or snr >= self._cfg.denoise_snr_db:
            return False, snr
        if self._cfg.denoise_max_s > 0 and (total / SR) > self._cfg.denoise_max_s:
            return False, snr
        return True, snr

    def _try_denoise(self, samples, segments, t0):
        """返回 (arr_or_None, used_bool, error_or_None, snr)。失败用原 PCM。"""
        total = len(samples)
        should, snr = self._denoise_decision(samples, segments, total)
        if not should:
            return None, False, None, snr
        if time.monotonic() - t0 > self._cfg.budget_s:
            return None, False, "denoise-budget-exceeded", snr
        if not self._ensure_denoiser():
            return None, False, (self._denoise_error or "denoise-unavailable"), snr
        try:
            floats = _floats_of(samples, 0, total)
            with self._model_lock:
                out_floats, _osr = self._denoiser.run(floats, SR)
            if time.monotonic() - t0 > self._cfg.budget_s:
                return None, False, "denoise-budget-exceeded", snr
            return _samples_from_floats(out_floats, total), True, None, snr
        except Exception as exc:
            err = "denoise-failed: %s" % exc
            self._log_once("denoise-run", err)
            return None, False, err, snr

    # ---------- process_chunk ----------
    def process_chunk(self, chunk_pcm):
        t0 = time.monotonic()
        with self._lock:
            info = self._base_info()
            try:
                if isinstance(chunk_pcm, (bytearray, memoryview)):
                    orig = bytes(chunk_pcm)
                elif isinstance(chunk_pcm, bytes):
                    orig = chunk_pcm
                else:
                    info["error"] = "bad-input-type"
                    info["enabled"] = self._effective_enabled()
                    return chunk_pcm, self._finish_ms(info, t0)
                if not self._cfg.enabled:
                    info["enabled"] = False
                    info["error"] = None
                    return orig, self._finish_ms(info, t0)
                if len(orig) < SW:
                    info["enabled"] = self._effective_enabled()
                    return orig, self._finish_ms(info, t0)
                if not self._ensure_embedder():
                    info["enabled"] = False
                    info["error"] = self._embed_error
                    info["clusters"] = len(self._clusters)
                    return orig, self._finish_ms(info, t0)
                info["enabled"] = True
                info["error"] = None
                info["embed_dim"] = self.embed_dim
                total = len(orig) // SW
                samples = _samples_from_pcm(orig)
                segments_raw, vad_error = self._get_vad(orig)
                if segments_raw is None or len(segments_raw) == 0:
                    info["error"] = vad_error
                    info["clusters"] = len(self._clusters)
                    pinfo = self._cluster_details(self._clusters)
                    info["primary_share"] = round(float(pinfo["share"]), 4)
                    info["primary_ratio"] = (round(float(pinfo["ratio"]), 4)
                                              if pinfo["ratio"] is not None else None)
                    info["primary_cluster"] = pinfo["primary"]
                    info["cluster_details"] = pinfo["details"]
                    self._chunks.append({"windows": [], "muted": []})
                    return orig, self._finish_ms(info, t0)
                segments = _clip_segments(segments_raw, total)
                if not segments:
                    self._chunks.append({"windows": [], "muted": []})
                    return orig, self._finish_ms(info, t0)
                windows = _build_windows(samples, segments, self._cfg.subwin_s)
                self._embed_windows(windows, samples, t0)
                clusters_copy = _copy_clusters(self._clusters)
                _cluster_windows(clusters_copy, windows, self._cfg.cluster_threshold)
                pinfo = _primary_info(clusters_copy, self._cfg.primary_min_share,
                                      self._cfg.primary_min_ratio)
                muted = _muted_ranges_for(windows, clusters_copy, pinfo["primary"],
                                          self._cfg.reject_threshold,
                                          self._cfg.alt_cluster_threshold)
                base_arr, denoise_used, denoise_error, snr = self._try_denoise(
                    samples, segments, t0)
                work = array.array("h", base_arr if base_arr is not None else samples)
                _apply_mutes(work, muted)
                out = work.tobytes()
                if len(orig) % SW:
                    out += orig[len(out):]
                if len(out) != len(orig):
                    # 等长兜底（理论不达）：截断/零填充后重新对齐
                    if len(out) > len(orig):
                        out = out[:len(orig)]
                    else:
                        out = out + bytes(len(orig) - len(out))
                # 成功：原子提交会话状态与本块记录（存深拷贝窗，避免外部改动）
                self._clusters = clusters_copy
                self._processed_any = True
                stored_windows = [{
                    "start": int(w["start"]), "end": int(w["end"]),
                    "dur_s": float(w["dur_s"]), "rms": float(w["rms"]),
                    "emb": (list(w["emb"]) if w.get("emb") is not None else None),
                    "cluster": int(w.get("cluster", -1)),
                } for w in windows]
                self._chunks.append({"windows": stored_windows,
                                     "muted": [(int(s), int(e)) for (s, e) in muted]})
                info["applied"] = bool(muted or denoise_used)
                info["denoise"] = bool(denoise_used)
                info["clusters"] = len(clusters_copy)
                info["primary_share"] = round(float(pinfo["share"]), 4)
                info["primary_ratio"] = (round(float(pinfo["ratio"]), 4)
                                          if pinfo["ratio"] is not None else None)
                info["primary_cluster"] = pinfo["primary"]
                info["cluster_details"] = pinfo["details"]
                info["muted_windows"] = len(muted)
                info["muted_s"] = round(sum(e - s for (s, e) in muted) / SR, 4)
                info["error"] = denoise_error
                info["snr_db"] = (round(float(snr), 3) if snr is not None else None)
                info["embed_dim"] = self.embed_dim
                return out, self._finish_ms(info, t0)
            except _BudgetExceeded:
                info["enabled"] = self._effective_enabled()
                info["applied"] = False
                info["error"] = "budget-exceeded"
                info["clusters"] = len(self._clusters)
                return (chunk_pcm if isinstance(chunk_pcm, bytes) else bytes(chunk_pcm or b"")), self._finish_ms(info, t0)
            except Exception as exc:
                self._log_once("chunk-exc", "preprocess process_chunk failed: %s\n%s"
                               % (exc, traceback.format_exc()))
                info["enabled"] = self._effective_enabled()
                info["applied"] = False
                info["error"] = "process-chunk-error: %s" % exc
                info["clusters"] = len(self._clusters)
                try:
                    orig2 = bytes(chunk_pcm) if isinstance(chunk_pcm, (bytes, bytearray, memoryview)) else chunk_pcm
                except Exception:
                    orig2 = b""
                return orig2, self._finish_ms(info, t0)

    # ---------- process_preview ----------
    def process_preview(self, window_pcm):
        t0 = time.monotonic()
        with self._lock:
            info = {
                "enabled": self._effective_enabled(),
                "anchor": bool(self._anchor_emb is not None),
                "applied": False,
                "denoise": False,
                "clusters": len(self._clusters),
                "muted_windows": 0,
                "muted_s": 0.0,
                "anchor_duration_s": round(float(self._anchor_dur), 4),
                "anchor_windows": int(self._anchor_windows),
                "overlap_s": 0.0,
                "ms": 0,
                "error": self._embed_error,
            }
            try:
                if isinstance(window_pcm, (bytearray, memoryview)):
                    orig = bytes(window_pcm)
                elif isinstance(window_pcm, bytes):
                    orig = window_pcm
                else:
                    info["error"] = "bad-input-type"
                    return window_pcm, self._finish_ms(info, t0)
                if not self._cfg.enabled:
                    info["enabled"] = False
                    info["error"] = None
                    return orig, self._finish_ms(info, t0)
                if len(orig) < SW:
                    return orig, self._finish_ms(info, t0)
                if not self._ensure_embedder():
                    info["enabled"] = False
                    info["error"] = self._embed_error
                    info["anchor"] = bool(self._anchor_emb is not None)
                    return orig, self._finish_ms(info, t0)
                info["enabled"] = True
                info["error"] = None
                total = len(orig) // SW
                samples = _samples_from_pcm(orig)
                segments_raw, vad_error = self._get_vad(orig)
                if segments_raw is None or len(segments_raw) == 0:
                    info["error"] = vad_error
                    return orig, self._finish_ms(info, t0)
                segments = _clip_segments(segments_raw, total)
                if not segments:
                    return orig, self._finish_ms(info, t0)
                windows = _build_windows(samples, segments, self._cfg.subwin_s)
                overlap_samp = 0
                if self._preview_last_pcm:
                    overlap_samp = _overlap_bytes(self._preview_last_pcm, orig) // SW
                info["overlap_s"] = round(overlap_samp / SR, 4)
                self._embed_windows(windows, samples, t0)
                # 锚点副本上逐窗判定，成功后才提交（不污染终稿聚类）
                anchor_emb = list(self._anchor_emb) if self._anchor_emb is not None else None
                anchor_sum = ([float(x) for x in anchor_emb]
                              if anchor_emb is not None else None)
                anchor_dur = float(self._anchor_dur)
                anchor_wins = int(self._anchor_windows)
                # 用加权和重建锚点向量：anchor_sum 存“归一化质心 * 总时长”
                if anchor_sum is not None and anchor_dur > 0:
                    anchor_sum = [x * anchor_dur for x in anchor_emb]
                muted = []
                for w in windows:
                    emb = w.get("emb")
                    if emb is None:
                        continue
                    dur = float(w["dur_s"])
                    if dur < 1.0:
                        continue
                    # 重叠去重：本窗相对当前窗的新增时长（重复/重叠部分不累计）
                    new_dur = max(0.0, (int(w["end"]) - max(int(w["start"]), overlap_samp)) / SR)
                    if anchor_emb is None:
                        if new_dur <= 0:
                            continue
                        anchor_emb = list(emb)
                        anchor_sum = [float(x) * new_dur for x in emb]
                        anchor_dur = new_dur
                        anchor_wins = 1
                        continue
                    sufficient = anchor_dur >= self._cfg.anchor_min_s
                    cos_anchor = _cos(emb, anchor_emb)
                    if cos_anchor >= self._cfg.anchor_merge_threshold:
                        if new_dur <= 0:
                            continue
                        if anchor_sum is None:
                            anchor_sum = [float(x) * anchor_dur for x in anchor_emb]
                        for i, x in enumerate(emb):
                            if i < len(anchor_sum):
                                anchor_sum[i] += float(x) * new_dur
                            else:
                                anchor_sum.append(float(x) * new_dur)
                        anchor_dur += new_dur
                        anchor_wins += 1
                        anchor_emb = _normalize(anchor_sum)
                        continue
                    if cos_anchor < self._cfg.anchor_ignore_threshold:
                        if (sufficient and cos_anchor <= self._cfg.anchor_reject_threshold
                                and dur >= 1.5):
                            muted.append((int(w["start"]), int(w["end"])))
                        continue
                    # 灰区：既不并入也不静音，放行
                    continue
                base_arr, denoise_used, denoise_error, snr = self._try_denoise(
                    samples, segments, t0)
                work = array.array("h", base_arr if base_arr is not None else samples)
                _apply_mutes(work, muted)
                out = work.tobytes()
                if len(orig) % SW:
                    out += orig[len(out):]
                if len(out) != len(orig):
                    if len(out) > len(orig):
                        out = out[:len(orig)]
                    else:
                        out = out + bytes(len(orig) - len(out))
                # 提交锚点副本与本次原始窗（成功才记，供下次重叠去重）
                self._preview_last_pcm = bytes(orig)
                self._anchor_emb = anchor_emb
                self._anchor_dur = float(anchor_dur)
                self._anchor_windows = int(anchor_wins)
                info["anchor"] = bool(anchor_emb is not None)
                info["anchor_duration_s"] = round(float(anchor_dur), 4)
                info["anchor_windows"] = int(anchor_wins)
                info["applied"] = bool(muted or denoise_used)
                info["denoise"] = bool(denoise_used)
                info["muted_windows"] = len(muted)
                info["muted_s"] = round(sum(e - s for (s, e) in muted) / SR, 4)
                info["error"] = denoise_error
                info["snr_db"] = (round(float(snr), 3) if snr is not None else None)
                return out, self._finish_ms(info, t0)
            except _BudgetExceeded:
                info["enabled"] = self._effective_enabled()
                info["anchor"] = bool(self._anchor_emb is not None)
                info["applied"] = False
                info["error"] = "budget-exceeded"
                try:
                    orig2 = bytes(window_pcm) if isinstance(window_pcm, (bytes, bytearray, memoryview)) else window_pcm
                except Exception:
                    orig2 = b""
                return orig2, self._finish_ms(info, t0)
            except Exception as exc:
                self._log_once("preview-exc", "preprocess process_preview failed: %s\n%s"
                               % (exc, traceback.format_exc()))
                info["enabled"] = self._effective_enabled()
                info["applied"] = False
                info["error"] = "process-preview-error: %s" % exc
                try:
                    orig2 = bytes(window_pcm) if isinstance(window_pcm, (bytes, bytearray, memoryview)) else window_pcm
                except Exception:
                    orig2 = b""
                return orig2, self._finish_ms(info, t0)

    # ---------- finalize ----------
    def finalize(self):
        t0 = time.monotonic()
        with self._lock:
            pinfo_cur = self._cluster_details(self._clusters)
            base = {
                "ok": True,
                "enabled": self._effective_enabled(),
                "matches_chunks": True,
                "clusters": len(self._clusters),
                "primary_share": round(float(pinfo_cur["share"]), 4),
                "primary_ratio": (round(float(pinfo_cur["ratio"]), 4)
                                  if pinfo_cur["ratio"] is not None else None),
                "primary_cluster": pinfo_cur["primary"],
                "cluster_details": pinfo_cur["details"],
                "summary": "",
                "error": self._embed_error,
            }
            try:
                if not self._cfg.enabled or self._embed_error is not None:
                    base["enabled"] = False
                    base["summary"] = "disabled"
                    base["ms"] = int(round((time.monotonic() - t0) * 1000.0))
                    return base
                if not self._chunks:
                    base["summary"] = "no-chunks"
                    base["ms"] = int(round((time.monotonic() - t0) * 1000.0))
                    return base
                # 全会话批重聚类（与增量同口径、同顺序）
                clusters = []
                all_windows_by_chunk = []
                for rec in self._chunks:
                    ws = []
                    for w in rec.get("windows", []):
                        ws.append({
                            "start": int(w["start"]), "end": int(w["end"]),
                            "dur_s": float(w["dur_s"]), "rms": float(w["rms"]),
                            "emb": (list(w["emb"]) if w.get("emb") is not None else None),
                            "cluster": -1,
                        })
                    all_windows_by_chunk.append(ws)
                    _cluster_windows(clusters, ws, self._cfg.cluster_threshold)
                pinfo = _primary_info(clusters, self._cfg.primary_min_share,
                                      self._cfg.primary_min_ratio)
                matches = True
                actual_total = 0
                recomputed_total = 0
                for rec, ws in zip(self._chunks, all_windows_by_chunk):
                    recomputed = _muted_ranges_for(
                        ws, clusters, pinfo["primary"],
                        self._cfg.reject_threshold, self._cfg.alt_cluster_threshold)
                    actual = [(int(s), int(e)) for (s, e) in rec.get("muted", [])]
                    recomputed_norm = [(int(s), int(e)) for (s, e) in recomputed]
                    actual_total += len(actual)
                    recomputed_total += len(recomputed_norm)
                    if actual != recomputed_norm:
                        matches = False
                base["matches_chunks"] = bool(matches)
                base["clusters"] = len(clusters)
                base["primary_share"] = round(float(pinfo["share"]), 4)
                base["primary_ratio"] = (round(float(pinfo["ratio"]), 4)
                                          if pinfo["ratio"] is not None else None)
                base["primary_cluster"] = pinfo["primary"]
                base["cluster_details"] = pinfo["details"]
                base["error"] = None
                base["summary"] = (
                    "chunks=%d clusters=%d primary=%s share=%.4f ratio=%s "
                    "muted_actual=%d muted_recomputed=%d matches=%s" % (
                        len(self._chunks), len(clusters), pinfo["primary"],
                        float(pinfo["share"]),
                        ("%.4f" % float(pinfo["ratio"])) if pinfo["ratio"] is not None else "None",
                        actual_total, recomputed_total, bool(matches)))
                base["ms"] = int(round((time.monotonic() - t0) * 1000.0))
                return base
            except Exception as exc:
                self._log_once("finalize-exc", "preprocess finalize failed: %s\n%s"
                               % (exc, traceback.format_exc()))
                base["ok"] = False
                base["matches_chunks"] = False
                base["error"] = "finalize-error: %s" % exc
                base["summary"] = "finalize-error"
                base["ms"] = int(round((time.monotonic() - t0) * 1000.0))
                return base

    def close(self):
        with self._lock:
            if getattr(self, "_vad_adapter", None) is not None:
                try:
                    self._vad_adapter.close()
                except Exception:
                    pass
                self._vad_adapter = None
            if self._embedder is not None and self._embedder.ptr:
                try:
                    self._embedder.lib.SherpaOnnxDestroySpeakerEmbeddingExtractor(
                        self._embedder.ptr)
                except Exception:
                    pass
                self._embedder.ptr = None
            if self._denoiser is not None and self._denoiser.ptr:
                try:
                    self._denoiser.lib.SherpaOnnxDestroyOfflineSpeechDenoiser(
                        self._denoiser.ptr)
                except Exception:
                    pass
                self._denoiser.ptr = None


def create_session_preprocessor(vad_fn=None, *, log=None, env=None):
    return SessionPreprocessor(vad_fn=vad_fn, log=log, env=env)


def preprocess_wav_file(input_wav, output_wav, *, env=None, log=None):
    """整段 wav 同口径预处理，输出等长 wav；非法输入/IO 错误抛异常。"""
    env_map = os.environ if env is None else env
    pp = create_session_preprocessor(vad_fn=None, log=log, env=env_map)
    try:
        sr, params, pcm, raw = _read_wav_mono16(input_wav)
        in_sr, in_ch, in_sw, _in_n = params
        if in_sr != SR:
            if not pp._cfg.enabled:
                parent = os.path.dirname(os.path.abspath(str(output_wav)))
                if parent:
                    os.makedirs(parent, exist_ok=True)
                with wave.open(str(output_wav), "wb") as w:
                    w.setnchannels(int(in_ch))
                    w.setsampwidth(int(in_sw))
                    w.setframerate(int(in_sr))
                    w.writeframes(raw)
                _empty_out, info = pp.process_chunk(b"")
                result = dict(info)
                result.update({"ok": True, "input_wav": str(input_wav),
                               "output_wav": str(output_wav),
                               "sample_rate": int(in_sr),
                               "samples": int(len(raw) // (in_sw * max(1, in_ch)))})
                return result
            raise ValueError("expected sample rate %d wav, got %d" % (SR, int(in_sr)))
        out_pcm, info = pp.process_chunk(pcm)
        _write_wav(output_wav, out_pcm, SR)
        result = dict(info)
        result.update({"ok": True, "input_wav": str(input_wav),
                       "output_wav": str(output_wav),
                       "sample_rate": int(sr),
                       "samples": int(len(out_pcm) // SW)})
        return result
    finally:
        try:
            pp.close()
        except Exception:
            pass


# ---------------- 帧协议 / worker / 客户端 ----------------

MAX_HEADER = 1 << 20
MAX_PAYLOAD = 64 << 20


class _FrameError(Exception):
    pass


class _FrameEOF(_FrameError):
    pass


class _ModelMissing(Exception):
    pass


class _BadRequest(Exception):
    pass


class RpcTimeout(TimeoutError):
    pass


class RpcError(RuntimeError):
    def __init__(self, code, msg):
        super().__init__("%s: %s" % (code, msg))
        self.code = code
        self.msg = msg


class WorkerDied(RuntimeError):
    pass


def _encode_frame(header, payload=b""):
    h = dict(header)
    h["payload_len"] = len(payload)
    hb = json.dumps(h, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(hb) > MAX_HEADER:
        raise _FrameError("header too large")
    return struct.pack("<I", len(hb)) + hb + bytes(payload)


def _write_all(stream, data):
    mv = memoryview(bytes(data))
    while mv:
        n = stream.write(mv)
        if not n:
            raise BrokenPipeError("pipe closed")
        mv = mv[n:]
    stream.flush()


def _read_exact(stream, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = stream.read(n - len(buf))
        if not chunk:
            raise _FrameEOF("EOF after %d/%d bytes" % (len(buf), n))
        buf += chunk
    return bytes(buf)


def _read_frame(stream):
    raw = stream.read(4)
    if not raw:
        raise _FrameEOF("clean EOF")
    while len(raw) < 4:
        chunk = stream.read(4 - len(raw))
        if not chunk:
            raise _FrameEOF("EOF in length prefix")
        raw += chunk
    (hlen,) = struct.unpack("<I", raw)
    if hlen > MAX_HEADER:
        raise _FrameError("header_len %d > MAX" % hlen)
    hb = _read_exact(stream, hlen)
    try:
        header = json.loads(hb.decode("utf-8"))
    except Exception as exc:
        raise _FrameError("bad JSON header: %s" % exc)
    if not isinstance(header, dict):
        raise _FrameError("header is not an object")
    try:
        plen = int(header.get("payload_len", 0))
    except Exception:
        raise _FrameError("bad payload_len")
    if plen < 0 or plen > MAX_PAYLOAD:
        raise _FrameError("payload_len out of range")
    payload = _read_exact(stream, plen) if plen else b""
    return header, payload


def _wlog(msg):
    print("[preprocess-worker] %s" % msg, file=sys.stderr, flush=True)


class _Worker:
    def __init__(self, env=None):
        self.env = os.environ if env is None else env
        self.cfg = load_config(self.env)
        self.t0 = time.monotonic()
        self.pid = os.getpid()
        self.load_ms = {}
        self._vad_cache = {}
        self._heavy_vad = None
        self._session = None
        self._write_lock = threading.Lock()
        self._vad_lock = threading.Lock()
        self._heavy_lock = threading.Lock()
        self._shutdown = threading.Event()
        self._load_all()
        self._vad_ex = ThreadPoolExecutor(max_workers=1, thread_name_prefix="vad-lane")
        self._heavy_ex = ThreadPoolExecutor(max_workers=1, thread_name_prefix="heavy-lane")
        self._out = sys.stdout.buffer

    def _try(self, name, fn):
        t = time.perf_counter()
        try:
            obj = fn()
            self.load_ms[name] = round((time.perf_counter() - t) * 1000, 1)
            _wlog("%s loaded %.1f ms" % (name, self.load_ms[name]))
            return obj
        except Exception as exc:
            self.load_ms[name] = -1
            _wlog("%s load failed: %s" % (name, exc))
            traceback.print_exc(file=sys.stderr)
            return None

    def _load_all(self):
        cfg = self.cfg
        default_vad = self._try("vad", lambda: SileroVadAdapter(cfg))
        if default_vad is not None:
            self._vad_cache[float(cfg.vad_threshold)] = default_vad
        self._heavy_vad = self._try(
            "vad_heavy", lambda: SileroVadAdapter(cfg)) if default_vad is not None or True else None
        heavy_vad = self._heavy_vad
        vad_fn = heavy_vad.run_pcm if heavy_vad is not None else (lambda pcm: None)
        self._session = SessionPreprocessor(
            vad_fn=vad_fn, log=lambda m: _wlog(str(m)), env=self.env)
        self._try("embed", lambda: self._session._ensure_embedder())
        # _ensure_* 返回 bool；load_ms 已由 _try 计时，失败为 -1 的语义由 handle 判定兜底
        if self._session._embedder is None:
            self.load_ms["embed"] = -1
        self._try("denoise", lambda: self._session._ensure_denoiser())
        if self._session._denoiser is None:
            self.load_ms["denoise"] = -1
        if self._heavy_vad is None:
            self.load_ms["vad_heavy"] = -1
        # warmup（各项独立 try，失败只记日志）
        ones = array.array("f", [0.0] * SR)
        for name, fn in (
            ("vad warmup", lambda: default_vad.run_pcm(b"\x00\x00" * 512) if default_vad else None),
            ("vad_heavy warmup", lambda: heavy_vad.run_pcm(b"\x00\x00" * 512) if heavy_vad else None),
            ("embed warmup", lambda: self._session._embedder.embedding(ones, SR) if self._session._embedder else None),
            ("denoise warmup", lambda: self._session._denoiser.run(ones, SR) if self._session._denoiser else None),
        ):
            try:
                fn()
            except Exception:
                _wlog(name + " failed")
                traceback.print_exc(file=sys.stderr)

    # ---- 回复 ----
    def _reply(self, rid, ok, result=None, error=None, payload=b""):
        with self._write_lock:
            try:
                _write_all(self._out, _encode_frame(
                    {"id": rid, "ok": ok, "result": result, "error": error}, payload))
            except Exception:
                traceback.print_exc(file=sys.stderr)

    def _reply_err(self, rid, code, msg):
        self._reply(rid, False, None, {"code": code, "msg": str(msg)[:500]})

    def _ping_result(self):
        return {
            "pid": self.pid,
            "uptime_ms": int(round((time.monotonic() - self.t0) * 1000)),
            "handles": {
                "vad": bool(self._vad_cache or self._heavy_vad is not None),
                "embed": self._session is not None and self._session._embedder is not None,
                "denoise": self._session is not None and self._session._denoiser is not None,
            },
            "load_ms": dict(self.load_ms),
        }

    # ---- VAD lane ----
    def _vad_adapter_for(self, threshold):
        key = float(threshold)
        ad = self._vad_cache.get(key)
        if ad is not None:
            return ad
        ad = SileroVadAdapter(self.cfg, threshold=key)
        self._vad_cache[key] = ad
        return ad

    def _op_vad(self, hdr, payload):
        if not payload:
            return {"segments": [], "detected": False}, b""
        thr = hdr.get("threshold", None)
        if thr is None:
            thr = self.cfg.vad_threshold
        if isinstance(thr, bool):
            raise _BadRequest("bad threshold")
        try:
            thr = float(thr)
        except Exception:
            raise _BadRequest("bad threshold")
        if not (0.0 <= thr <= 1.0):
            raise _BadRequest("threshold out of range")
        with self._vad_lock:
            try:
                ad = self._vad_adapter_for(thr)
            except Exception as exc:
                raise _ModelMissing("vad model missing: %s" % exc)
            segs = ad.run_pcm(bytes(payload))
        return {"segments": [[int(s), int(e)] for s, e in segs],
                "detected": bool(segs)}, b""

    # ---- heavy lane ----
    def _op_chunk(self, hdr, payload):
        with self._heavy_lock:
            out, info = self._session.process_chunk(bytes(payload))
        out = bytes(out) if isinstance(out, (bytes, bytearray, memoryview)) else bytes(payload)
        if len(out) > len(payload):
            out = out[:len(payload)]
        elif len(out) < len(payload):
            out = out + bytes(len(payload) - len(out))
        return {"info": info}, out

    def _op_preview(self, hdr, payload):
        with self._heavy_lock:
            out, info = self._session.process_preview(bytes(payload))
        out = bytes(out) if isinstance(out, (bytes, bytearray, memoryview)) else bytes(payload)
        if len(out) > len(payload):
            out = out[:len(payload)]
        elif len(out) < len(payload):
            out = out + bytes(len(payload) - len(out))
        return {"info": info}, out

    def _op_finalize(self, hdr, payload):
        with self._heavy_lock:
            info = self._session.finalize()
        return {"info": info}, b""

    def _op_embed(self, hdr, payload):
        with self._heavy_lock:
            if self._session._embedder is None:
                self._session._ensure_embedder()
            emb_obj = self._session._embedder
            if emb_obj is None:
                raise _ModelMissing("embed model missing")
            if not payload:
                return {"dim": int(getattr(emb_obj, "dim", 0) or 0), "norm": None, "embedding": None}, b""
            arr = _samples_from_pcm(bytes(payload))
            with self._session._model_lock:
                emb = emb_obj.embedding(_floats_of(arr, 0, len(arr)), SR)
        if emb is None:
            return {"dim": int(getattr(emb_obj, "dim", 0) or 0), "norm": None, "embedding": None}, b""
        emb = [float(x) for x in emb]
        norm = math.sqrt(sum(x * x for x in emb))
        return {"dim": len(emb), "norm": norm, "embedding": emb}, b""

    def _op_denoise(self, hdr, payload):
        with self._heavy_lock:
            if self._session._denoiser is None:
                self._session._ensure_denoiser()
            den = self._session._denoiser
            if den is None:
                raise _ModelMissing("denoise model missing")
            if not payload:
                return {"n_out": 0, "sample_rate": SR}, b""
            arr = _samples_from_pcm(bytes(payload))
            with self._session._model_lock:
                out_f, osr = den.run(_floats_of(arr, 0, len(arr)), SR)
        out_pcm = _samples_from_floats(out_f, len(out_f)).tobytes()
        return {"n_out": len(out_f), "sample_rate": int(osr)}, out_pcm

    def _dispatch_done(self, fut, rid):
        try:
            result, payload = fut.result()
            self._reply(rid, True, result, None, payload)
        except _ModelMissing as exc:
            self._reply_err(rid, "model_missing", str(exc))
        except _BadRequest as exc:
            self._reply_err(rid, "bad_request", str(exc))
        except Exception:
            traceback.print_exc(file=sys.stderr)
            self._reply_err(rid, "worker_error", "worker error")

    def _handle(self, hdr, payload):
        op = hdr.get("op", "")
        rid = hdr.get("id", -1)
        try:
            if op == "ping":
                self._reply(rid, True, self._ping_result())
                return
            if op == "shutdown":
                self._reply(rid, True, {"bye": True})
                self._shutdown.set()
                return
            if op == "vad":
                fut = self._vad_ex.submit(self._op_vad, hdr, payload)
            elif op == "chunk":
                fut = self._heavy_ex.submit(self._op_chunk, hdr, payload)
            elif op == "preview":
                fut = self._heavy_ex.submit(self._op_preview, hdr, payload)
            elif op == "finalize":
                fut = self._heavy_ex.submit(self._op_finalize, hdr, payload)
            elif op == "embed":
                fut = self._heavy_ex.submit(self._op_embed, hdr, payload)
            elif op == "denoise":
                fut = self._heavy_ex.submit(self._op_denoise, hdr, payload)
            else:
                self._reply_err(rid, "bad_request", "unknown op: %r" % (op,))
                return
            fut.add_done_callback(lambda f, r=rid: self._dispatch_done(f, r))
        except Exception:
            traceback.print_exc(file=sys.stderr)
            self._reply_err(rid, "worker_error", "dispatch failed")

    def run(self):
        inp = sys.stdin.buffer
        _wlog("ready pid=%d load_ms=%r" % (self.pid, self.load_ms))
        while not self._shutdown.is_set():
            try:
                hdr, payload = _read_frame(inp)
            except _FrameEOF:
                _wlog("EOF on stdin, exiting")
                break
            except _FrameError as exc:
                _wlog("frame error: %s; exiting" % exc)
                break
            except Exception:
                traceback.print_exc(file=sys.stderr)
                break
            if "id" not in hdr or not isinstance(hdr.get("op"), str):
                self._reply_err(hdr.get("id", -1), "bad_request", "bad header")
                continue
            self._handle(hdr, payload)
        try:
            self._vad_ex.shutdown(wait=True)
        except Exception:
            pass
        try:
            self._heavy_ex.shutdown(wait=True)
        except Exception:
            pass
        for ad in list(self._vad_cache.values()):
            try:
                ad.close()
            except Exception:
                pass
        self._vad_cache.clear()
        if self._heavy_vad is not None:
            try:
                self._heavy_vad.close()
            except Exception:
                pass
            self._heavy_vad = None
        if self._session is not None:
            try:
                self._session.close()
            except Exception:
                pass
        _wlog("exit 0")
        return 0


def _run_worker(env=None):
    return _Worker(env=env).run()


class PreprocessClient:
    """父进程客户端：spawn --worker，reader 线程按 id 解复用，线程安全并发 call。"""

    def __init__(self, env=None, log=None, worker_cmd=None):
        self._env_snapshot = dict(os.environ) if env is None else dict(env)
        self.cfg = load_config(self._env_snapshot)
        self.vad_model = self.cfg.vad_model
        self._log_fn = log
        self.worker_cmd = list(worker_cmd) if worker_cmd else [
            sys.executable, os.path.abspath(__file__), "--worker"]
        self.proc = None
        self._wlock = threading.Lock()
        self._plock = threading.Lock()
        self._pending = {}
        self._next_id = 1
        self._dead = threading.Event()
        self._dead_reason = ""
        self._stderr_lines = collections.deque(maxlen=500)
        self._reader_thread = None
        self._stderr_thread = None
        self._shutdown_lock = threading.Lock()

    @property
    def pid(self):
        return self.proc.pid if self.proc is not None else None

    def alive(self):
        return (self.proc is not None and self.proc.poll() is None
                and not self._dead.is_set())

    def stderr_tail(self, n=30):
        if n is None:
            return list(self._stderr_lines)
        if n <= 0:
            return []
        return list(self._stderr_lines)[-n:]

    def _client_log(self, msg):
        if self._log_fn is not None:
            try:
                self._log_fn(msg)
            except Exception:
                pass

    def start(self):
        if self.proc is not None and self.proc.poll() is None:
            return self.proc.pid
        env = dict(self._env_snapshot)
        env["PYTHONUNBUFFERED"] = "1"
        proc = subprocess.Popen(
            list(self.worker_cmd), stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            env=env, bufsize=0)
        self.proc = proc
        self._dead.clear()
        self._dead_reason = ""
        with self._plock:
            self._pending.clear()
        self._reader_thread = threading.Thread(
            target=self._read_loop, args=(proc,), name="pp-rpc-reader", daemon=True)
        self._reader_thread.start()
        self._stderr_thread = threading.Thread(
            target=self._drain_stderr, args=(proc,), name="pp-rpc-stderr", daemon=True)
        self._stderr_thread.start()
        return proc.pid

    def _drain_stderr(self, proc):
        try:
            for raw in proc.stderr:
                line = raw.decode("utf-8", "replace").rstrip() if isinstance(raw, (bytes, bytearray)) else str(raw).rstrip()
                self._stderr_lines.append(line)
                self._client_log(line)
        except Exception:
            pass

    def _die(self, reason):
        self._dead_reason = reason
        self._dead.set()
        with self._plock:
            pend = dict(self._pending)
            self._pending.clear()
        for ev, holder in pend.values():
            holder["error"] = WorkerDied(reason)
            ev.set()

    def _read_loop(self, proc):
        try:
            while True:
                hdr, payload = _read_frame(proc.stdout)
                rid = hdr.get("id")
                with self._plock:
                    entry = self._pending.pop(rid, None)
                if entry is None:
                    continue
                ev, holder = entry
                holder["hdr"] = hdr
                holder["payload"] = payload
                ev.set()
        except _FrameEOF as exc:
            self._die("EOF: %s" % exc)
        except _FrameError as exc:
            self._die("frame desync: %s" % exc)
        except Exception as exc:
            self._die("reader error: %r" % (exc,))

    def call(self, op, payload=b"", timeout=None, **params):
        proc = self.proc
        if proc is None or proc.poll() is not None or self._dead.is_set():
            raise WorkerDied("worker not running (dead=%r)" % self._dead_reason)
        if payload is None:
            payload = b""
        payload = bytes(payload)
        with self._plock:
            rid = self._next_id
            self._next_id += 1
            ev = threading.Event()
            holder = {}
            self._pending[rid] = (ev, holder)
        hdr = {"id": rid, "op": op}
        hdr.update(params)
        try:
            with self._wlock:
                _write_all(proc.stdin, _encode_frame(hdr, payload))
        except Exception as exc:
            with self._plock:
                self._pending.pop(rid, None)
            raise WorkerDied("write failed: %s" % exc)
        if not ev.wait(timeout):
            with self._plock:
                self._pending.pop(rid, None)
            raise RpcTimeout("%s id=%s timed out" % (op, rid))
        if "error" in holder:
            raise holder["error"]
        rh = holder.get("hdr") or {}
        if not rh.get("ok", False):
            err = rh.get("error") or {}
            raise RpcError(err.get("code", "unknown"), err.get("msg", ""))
        return rh.get("result") or {}, holder.get("payload", b"")

    # ---- typed ----
    def ping(self, timeout=None):
        result, _pl = self.call(
            "ping", b"", timeout=self.cfg.rpc_ping_timeout_s if timeout is None else timeout)
        return result

    def vad(self, pcm, timeout=None, threshold=None):
        params = {}
        if threshold is not None:
            params["threshold"] = threshold
        result, _pl = self.call(
            "vad", bytes(pcm or b""),
            timeout=self.cfg.rpc_vad_timeout_s if timeout is None else timeout, **params)
        return [(int(s), int(e)) for s, e in (result.get("segments") or [])]

    def chunk(self, pcm, timeout=None):
        pcm = bytes(pcm or b"")
        result, out = self.call(
            "chunk", pcm,
            timeout=self.cfg.rpc_chunk_timeout_s if timeout is None else timeout)
        if len(out) > len(pcm):
            out = out[:len(pcm)]
        elif len(out) < len(pcm):
            out = out + bytes(len(pcm) - len(out))
        return out, (result.get("info") or {})

    def preview(self, pcm, timeout=None):
        pcm = bytes(pcm or b"")
        result, out = self.call(
            "preview", pcm,
            timeout=self.cfg.rpc_preview_timeout_s if timeout is None else timeout)
        if len(out) > len(pcm):
            out = out[:len(pcm)]
        elif len(out) < len(pcm):
            out = out + bytes(len(pcm) - len(out))
        return out, (result.get("info") or {})

    def finalize(self, timeout=None):
        result, _pl = self.call(
            "finalize", b"",
            timeout=self.cfg.rpc_finalize_timeout_s if timeout is None else timeout)
        info = result.get("info")
        return info if isinstance(info, dict) else result

    def embed(self, pcm, timeout=None):
        result, _pl = self.call(
            "embed", bytes(pcm or b""),
            timeout=self.cfg.rpc_chunk_timeout_s if timeout is None else timeout)
        return result

    def denoise(self, pcm, timeout=None):
        result, out = self.call(
            "denoise", bytes(pcm or b""),
            timeout=self.cfg.rpc_chunk_timeout_s if timeout is None else timeout)
        return out, result

    def shutdown(self, grace=5.0, timeout=None):
        if timeout is not None:
            grace = timeout
        with self._shutdown_lock:
            proc = self.proc
            if proc is None:
                return None
            rc = proc.poll()
            if rc is None:
                try:
                    self.call("shutdown", b"", timeout=grace)
                except Exception:
                    pass
                try:
                    rc = proc.wait(timeout=grace)
                except Exception:
                    try:
                        proc.terminate()
                    except Exception:
                        pass
                    try:
                        rc = proc.wait(timeout=2)
                    except Exception:
                        try:
                            proc.kill()
                        except Exception:
                            pass
                        try:
                            rc = proc.wait(timeout=5)
                        except Exception:
                            rc = proc.poll()
            else:
                try:
                    rc = proc.wait(timeout=2)
                except Exception:
                    pass
            for stream in (proc.stdin, proc.stdout, proc.stderr):
                try:
                    if stream is not None:
                        stream.close()
                except Exception:
                    pass
            reader = self._reader_thread
            if reader is not None and reader.is_alive():
                try:
                    reader.join(timeout=2)
                except Exception:
                    pass
            return rc

    def close(self):
        return self.shutdown()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.shutdown()


def main(argv=None):
    ap = argparse.ArgumentParser(description="voice-dictate session audio preprocessor")
    ap.add_argument("--worker", action="store_true", help="run framed worker server")
    ap.add_argument("--vad-only", action="store_true", help="run Silero VAD only on --input wav, print one JSON line")
    ap.add_argument("--input", default="", help="input wav (16k mono s16le)")
    ap.add_argument("--output", default="", help="output wav (same length)")
    ap.add_argument("--meta", default="", help="optional JSON meta output path")
    args = ap.parse_args(argv)
    if args.worker:
        try:
            return _run_worker()
        except Exception as exc:
            print("voice-dictate-preprocess worker: %s" % exc, file=sys.stderr, flush=True)
            traceback.print_exc(file=sys.stderr)
            return 1
    if args.vad_only:
        if not args.input:
            print("voice-dictate-preprocess: --vad-only requires --input", file=sys.stderr)
            return 2
        cfg = load_config(os.environ)
        adapter = None
        try:
            sr, params, pcm, _raw = _read_wav_mono16(args.input)
            if int(sr) != SR:
                raise ValueError("expected sample rate %d wav, got %d" % (SR, int(sr)))
            adapter = SileroVadAdapter(cfg)
            segs = adapter.run_pcm(pcm)
        except Exception as exc:
            print("voice-dictate-preprocess --vad-only: %s" % exc, file=sys.stderr)
            return 1
        finally:
            if adapter is not None:
                try:
                    adapter.close()
                except Exception:
                    pass
        out = {"ok": True,
               "segments": [[int(s), int(e)] for s, e in segs],
               "count": len(segs), "detected": bool(segs)}
        sys.stdout.write(json.dumps(out) + "\n")
        sys.stdout.flush()
        return 0
    if not args.input or not args.output:
        ap.error("--input and --output are required (unless --worker/--vad-only)")
    try:
        result = preprocess_wav_file(args.input, args.output, env=os.environ,
                                     log=lambda m: print(m, file=sys.stderr))
        if args.meta:
            parent = os.path.dirname(os.path.abspath(str(args.meta)))
            if parent:
                os.makedirs(parent, exist_ok=True)
            with open(args.meta, "w", encoding="utf-8") as fh:
                json.dump(result, fh, ensure_ascii=False, indent=2, sort_keys=True)
                fh.write("\n")
        return 0
    except Exception as exc:
        print("voice-dictate-preprocess: %s" % exc, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
