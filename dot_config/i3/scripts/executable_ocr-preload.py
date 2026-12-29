#!/usr/bin/env python3
"""Non-resident RapidOCR preload worker for screenshot.sh (one hotkey = one process).

Started by screenshot.sh right after the freeze overlay is ready (before slop),
explicitly preloads det/cls/rec ONNX sessions, writes ``ocr.ready``, then polls
for ``ocr.request`` (atomic file holding the cropped image path), runs OCR once,
writes ``ocr.out`` (plain text) + ``ocr.meta.json``, and exits. It never daemonizes.

Exit codes:
  0  success (empty OCR text is still success; ocr.out is empty)
  42 GPU requested but CUDAExecutionProvider unavailable / not actually used
  3  parent process disappeared before any request (no ocr.out is written)
  2  bad arguments / bad request (missing/empty/unreadable request)
  1  model loading or inference error (details in ocr.log / stderr + meta.error)

stdout is kept empty; diagnostics go to stderr (redirected to $work/ocr.log).
Env: OCR_NO_COLUMN_SORT=1 disables the generic column (gutter) reordering.
"""
import argparse
import json
import os
import re
import sys
import threading
import time
from pathlib import Path

EXIT_OK = 0
EXIT_OCR_ERROR = 1
EXIT_BAD_REQUEST = 2
EXIT_PARENT_GONE = 3
EXIT_GPU_UNAVAILABLE = 42


def atomic_write(path: Path, text: str) -> None:
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, path)


def write_meta(work: Path, meta: dict) -> None:
    try:
        atomic_write(work / "ocr.meta.json", json.dumps(meta, ensure_ascii=False, indent=1))
    except OSError:
        pass


# --- generic line/column ordering (ported/minimized from /tmp/ocr_proto2) ---
# Splits columns by vertical gutter, then merges same-visual-line detection
# boxes (strong y-overlap) left-to-right. Never rewrites punctuation/spacing
# inside an OCR fragment; only inserts a conservative separator when merging
# fragments from one visual line. Single column keeps first-seen line order.

def projection_gutter(intervals, page_w):
    """Widest empty x-band in central region; returns (x0, x1) or None."""
    if not intervals:
        return None
    ivs = sorted(intervals)
    merged = [list(ivs[0])]
    for a, b in ivs[1:]:
        if a <= merged[-1][1]:
            merged[-1][1] = max(merged[-1][1], b)
        else:
            merged.append([a, b])
    best = None
    for k in range(len(merged) - 1):
        gx0, gx1 = merged[k][1], merged[k + 1][0]
        if gx1 - gx0 < max(12, 0.01 * page_w):
            continue
        if gx0 < 0.15 * page_w or gx1 > 0.85 * page_w:
            continue
        left_n = sum(1 for a, b in intervals if b <= gx0 + 1)
        right_n = sum(1 for a, b in intervals if a >= gx1 - 1)
        if left_n < 3 or right_n < 3:
            continue
        if best is None or (gx1 - gx0) > (best[1] - best[0]):
            best = (gx0, gx1)
    return best


def box_bounds(box):
    """RapidOCR box -> (x0, x1, y0, y1). Accepts Nx2 quads or [x0,y0,x1,y1]."""
    pts = []
    try:
        seq = list(box)
    except TypeError:
        return None
    if len(seq) == 4 and all(isinstance(v, (int, float)) for v in seq):
        x0, y0, x1, y1 = seq
        return float(x0), float(x1), float(y0), float(y1)
    for p in seq:
        try:
            p = list(p)
            pts.append((float(p[0]), float(p[1])))
        except (TypeError, ValueError, IndexError):
            return None
    if not pts:
        return None
    xs = [p[0] for p in pts]
    ys = [p[1] for p in pts]
    return min(xs), max(xs), min(ys), max(ys)


_CJK_RE = re.compile(r"[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]")
_WORD_RE = re.compile(r"[A-Za-z0-9]")
_CLOSE_PUNCT = ",.;:!?%，。！？：；、）】》」』”’…"
_OPEN_PUNCT = "（【《「『(“‘"


def _char_kind(ch):
    if _CJK_RE.match(ch):
        return "cjk"
    if _WORD_RE.match(ch):
        return "word"
    return "other"


def _same_line(a, b):
    """True when two boxes strongly overlap vertically (same visual line)."""
    ha = max(1.0, a["y1"] - a["y0"])
    hb = max(1.0, b["y1"] - b["y0"])
    overlap = min(a["y1"], b["y1"]) - max(a["y0"], b["y0"])
    if overlap <= 0 or overlap < 0.5 * min(ha, hb):
        return False
    # Do not merge boxes separated by a wide horizontal gap (unsplit
    # multi-column rows); ordinary inline gaps are at most a few line heights.
    gap = max(0.0, max(a["x0"], b["x0"]) - min(a["x1"], b["x1"]))
    return gap <= 3.0 * max(ha, hb)


def _fragment_separator(left, right, gap, min_h):
    if not left or not right:
        return ""
    if left[-1].isspace() or right[0].isspace():
        return ""
    if right[0] in _CLOSE_PUNCT or left[-1] in _OPEN_PUNCT:
        return ""
    if left[-1] in "/@" or right[0] in "/@":
        return ""
    if gap <= 0.15 * max(1.0, min_h):
        lk, rk = _char_kind(left[-1]), _char_kind(right[0])
        if lk == rk and lk in ("cjk", "word"):
            return ""
    return " "


def _merge_line_fragments(items):
    """Group boxes into visual lines (preserve first-seen line order)."""
    groups = []
    for it in items:
        target = None
        for group in groups:
            if any(_same_line(it, member) for member in group):
                target = group
                break
        if target is None:
            groups.append([it])
        else:
            target.append(it)
    lines = []
    for group in groups:
        members = sorted(
            group,
            key=lambda i: (i["x0"], i["y0"], i["x1"], i["y1"], i.get("idx", 0)),
        )
        text = ""
        prev = None
        for m in members:
            frag = m["text"].strip()
            if not frag:
                continue
            if text and prev is not None:
                gap = m["x0"] - prev["x1"]
                min_h = min(
                    max(1.0, m["y1"] - m["y0"]),
                    max(1.0, prev["y1"] - prev["y0"]),
                )
                sep = _fragment_separator(text, frag, gap, min_h)
                if sep and not text.endswith((" ", "\t")) and not frag.startswith((" ", "\t")):
                    text += sep
            text += frag
            prev = m
        if text:
            lines.append(text)
    return lines


def _split_columns(items):
    """Return non-overlapping column groups (recursive vertical gutter)."""
    if not items:
        return []
    if len(items) == 1:
        return [items]
    page_w = max(i["x1"] for i in items) - min(i["x0"] for i in items)
    gutter = projection_gutter([(i["x0"], i["x1"]) for i in items], page_w * 1.15)
    if not gutter:
        return [items]
    left = [i for i in items if (i["x0"] + i["x1"]) / 2 < gutter[0]]
    right = [i for i in items if (i["x0"] + i["x1"]) / 2 >= gutter[0]]
    if not left or not right or len(left) == len(items) or len(right) == len(items):
        return [items]
    return _split_columns(left) + _split_columns(right)


def sort_boxes_column(items):
    """Return column-major flat box order (compat helper)."""
    return [it for col in _split_columns(items) for it in col]


def order_txts_by_boxes(txts, boxes, column_sort=True):
    """Order/merge txts into visual lines using boxes.

    Column-major via gutter splitting; inside each column, boxes with strong
    vertical overlap are merged into one visual line (x-sorted with a
    conservative separator). Falls back to raw txts on mismatch/disabled.
    """
    txts = [str(t) for t in (txts or [])]
    if not column_sort or boxes is None:
        return txts
    try:
        boxes = list(boxes)
    except TypeError:
        return txts
    if not boxes:
        return txts
    n = min(len(txts), len(boxes))
    if n == 0:
        return txts
    items = []
    for i in range(n):
        b = box_bounds(boxes[i])
        if b is None:
            return txts
        x0, x1, y0, y1 = b
        items.append({"text": txts[i], "x0": x0, "x1": x1, "y0": y0, "y1": y1, "idx": i})
    lines = []
    for col in _split_columns(items):
        lines.extend(_merge_line_fragments(col))
    # Any trailing txts without boxes keep their place at the end.
    return lines + txts[n:]


# --- session/provider introspection -----------------------------------------

def _inner_session(obj):
    """RapidOCR wrappers hold OrtInferSession in .session, which itself holds
    the onnxruntime InferenceSession in .session. Return the innermost."""
    sess = getattr(obj, "session", None) if obj is not None else None
    inner = getattr(sess, "session", sess) if sess is not None else None
    return inner


def _session_providers(obj):
    """Best-effort provider list from det/cls/rec wrapper objects."""
    inner = _inner_session(obj)
    if inner is not None and hasattr(inner, "get_providers"):
        try:
            return list(inner.get_providers())
        except Exception:
            return None
    return None


def collect_providers(engine):
    out = {}
    for name, attr in (("det", "text_det"), ("cls", "text_cls"), ("rec", "text_rec")):
        out[name] = _session_providers(getattr(engine, attr, None))
    return out


def assert_sessions_ready(engine):
    """Every enabled model must have a live session after explicit preload."""
    checks = [("det", engine.text_det, True),
              ("cls", engine.text_cls, bool(getattr(engine, "use_cls", False)))]
    if getattr(engine, "use_rec", True):
        checks.append(("rec", engine.text_rec, True))
    for name, obj, required in checks:
        if not required:
            continue
        if obj is None:
            raise RuntimeError(f"{name} model not loaded after preload")
        outer = getattr(obj, "session", None)
        if outer is None:
            raise RuntimeError(f"{name} session is None after preload")
        inner = _inner_session(obj)
        if inner is None or not hasattr(inner, "get_providers"):
            raise RuntimeError(f"{name} inner InferenceSession missing after preload")
        providers = inner.get_providers()
        if not providers:
            raise RuntimeError(f"{name} inner session has no providers after preload")


# --- parent / request polling ------------------------------------------------

def parent_gone(parent_pid: int) -> bool:
    if not parent_pid:
        return False
    if os.getppid() != parent_pid:
        return True
    return not Path(f"/proc/{parent_pid}").exists()


def run_inference(engine, img_path, timeout):
    """Call engine once; optionally bound wall time via a daemon thread."""
    if not timeout or timeout <= 0:
        return engine(img_path)
    result = {}

    def target():
        try:
            result["res"] = engine(img_path)
        except BaseException as exc:  # noqa: BLE001 - re-raised in main thread
            result["error"] = exc

    t = threading.Thread(target=target, daemon=True)
    t.start()
    t.join(timeout)
    if t.is_alive():
        # Native inference cannot be cancelled safely; flush meta then hard-exit.
        raise TimeoutError(f"inference exceeded --timeout {timeout}s")
    if "error" in result:
        raise result["error"]
    return result.get("res")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--work-dir", required=True, help="state dir shared with screenshot.sh")
    ap.add_argument("--mode", choices=["cpu", "gpu"], default="cpu")
    ap.add_argument("--parent-pid", type=int, default=0,
                    help="screenshot.sh pid; exit promptly if it disappears (0 = auto)")
    ap.add_argument("--max-wait", type=float, default=300.0,
                    help="max seconds to wait for ocr.request after ready (default 300)")
    ap.add_argument("--poll-interval", type=float, default=0.04)
    ap.add_argument("--timeout", type=float, default=0.0,
                    help="optional per-inference wall-clock bound in seconds (0 = none; "
                         "the parent shell also enforces OCR_TIMEOUT by killing the group)")
    args = ap.parse_args(argv)

    work = Path(args.work_dir)
    if not work.is_dir():
        print(f"ocr-preload: work dir missing: {work}", file=sys.stderr)
        return EXIT_BAD_REQUEST
    parent_pid = args.parent_pid or os.getppid()
    t_start = time.monotonic()
    meta = {
        "pid": os.getpid(),
        "parent_pid": parent_pid,
        "mode": args.mode,
        "column_sort": os.environ.get("OCR_NO_COLUMN_SORT") != "1",
        "error": None,
    }

    def fail(code, msg):
        meta["error"] = msg
        meta["exit_code"] = code
        meta["total_secs"] = round(time.monotonic() - t_start, 3)
        write_meta(work, meta)
        print(f"ocr-preload: {msg}", file=sys.stderr)
        return code

    # --- GPU availability gate (before any model load) -----------------------
    try:
        import onnxruntime as ort
    except Exception as exc:  # noqa: BLE001
        return fail(EXIT_OCR_ERROR, f"onnxruntime import failed: {exc!r}")
    meta["ort_version"] = getattr(ort, "__version__", None)
    meta["available_providers"] = list(ort.get_available_providers())
    if args.mode == "gpu":
        preload = getattr(ort, "preload_dlls", None)
        if callable(preload):
            try:
                preload()
            except Exception:
                pass  # best effort only (Windows-oriented API)
        if "CUDAExecutionProvider" not in meta["available_providers"] or ort.get_device() != "GPU":
            return fail(EXIT_GPU_UNAVAILABLE,
                        f"CUDAExecutionProvider unavailable (available={meta['available_providers']}, "
                        f"device={ort.get_device()})")

    # --- construct + explicit preload ----------------------------------------
    t_pre = time.monotonic()
    try:
        from rapidocr import RapidOCR
        params = {
            "Global.log_level": "critical",
            "Global.use_cls": True,  # keep upstream default
            "EngineConfig.onnxruntime.intra_op_num_threads": -1,
            "EngineConfig.onnxruntime.inter_op_num_threads": -1,
            "EngineConfig.onnxruntime.use_cuda": args.mode == "gpu",
        }
        if args.mode == "gpu":
            params["EngineConfig.onnxruntime.cuda_ep_cfg.cudnn_conv_algo_search"] = "HEURISTIC"
            params["EngineConfig.onnxruntime.cuda_ep_cfg.device_id"] = 0
        engine = RapidOCR(params=params)
        # RapidOCR 3.10.1 constructor is lazy; force-load every session now.
        for loader in ("_load_det_model", "_load_cls_model", "_load_rec_model"):
            fn = getattr(engine, loader, None)
            if not callable(fn):
                raise RuntimeError(f"RapidOCR.{loader} unavailable (expected 3.10.1)")
            fn()
        assert_sessions_ready(engine)
    except Exception as exc:  # noqa: BLE001
        return fail(EXIT_OCR_ERROR, f"preload failed: {exc!r}")
    meta["preload_secs"] = round(time.monotonic() - t_pre, 3)
    meta["providers"] = collect_providers(engine)
    try:
        meta["threads"] = int(engine.cfg.EngineConfig.onnxruntime.intra_op_num_threads)
    except Exception:
        meta["threads"] = None
    try:
        meta["models"] = {
            "det": f"{engine.cfg.Det.model_type}/{engine.cfg.Det.ocr_version}",
            "rec": f"{engine.cfg.Rec.model_type}/{engine.cfg.Rec.ocr_version}",
        }
    except Exception:
        meta["models"] = None

    if args.mode == "gpu":
        used = [p for v in meta["providers"].values() if v for p in v]
        if "CUDAExecutionProvider" not in used:
            return fail(EXIT_GPU_UNAVAILABLE,
                        f"GPU requested but sessions do not use CUDA (providers={meta['providers']})")

    atomic_write(work / "ocr.ready",
                 f"preload={meta['preload_secs']} mode={args.mode} providers={meta['providers']}\n")
    write_meta(work, meta)

    # --- wait for the request (parent owns the crop-then-OCR deadline) -------
    req = work / "ocr.request"
    t_wait0 = time.monotonic()
    while True:
        if req.is_file():
            break
        if parent_gone(parent_pid):
            meta["wait_secs"] = round(time.monotonic() - t_wait0, 3)
            return _exit_parent_gone(work, meta, t_start)
        if time.monotonic() - t_wait0 > args.max_wait:
            meta["wait_secs"] = round(time.monotonic() - t_wait0, 3)
            return fail(EXIT_OCR_ERROR, f"no ocr.request within max_wait={args.max_wait}s")
        time.sleep(max(0.01, args.poll_interval))
    meta["wait_secs"] = round(time.monotonic() - t_wait0, 3)

    try:
        img_path = req.read_text(encoding="utf-8").strip().splitlines()[0].strip()
    except (OSError, IndexError):
        return fail(EXIT_BAD_REQUEST, "ocr.request unreadable/empty")
    if not img_path or not Path(img_path).is_file():
        return fail(EXIT_BAD_REQUEST, f"ocr.request image missing: {img_path!r}")

    # --- one inference ---------------------------------------------------------
    t_inf = time.monotonic()
    try:
        res = run_inference(engine, img_path, args.timeout)
    except TimeoutError as exc:
        meta["infer_secs"] = round(time.monotonic() - t_inf, 3)
        meta["error"] = str(exc)
        meta["exit_code"] = EXIT_OCR_ERROR
        meta["total_secs"] = round(time.monotonic() - t_start, 3)
        write_meta(work, meta)
        print(f"ocr-preload: {exc}", file=sys.stderr)
        sys.stderr.flush()
        os._exit(EXIT_OCR_ERROR)  # daemon inference thread cannot be joined safely
    except Exception as exc:  # noqa: BLE001 - bad image / inference failure
        meta["infer_secs"] = round(time.monotonic() - t_inf, 3)
        return fail(EXIT_OCR_ERROR, f"inference failed: {exc!r}")
    meta["infer_secs"] = round(time.monotonic() - t_inf, 3)

    txts = [str(t) for t in (getattr(res, "txts", None) or [])]
    try:
        ordered = order_txts_by_boxes(txts, getattr(res, "boxes", None),
                                      column_sort=meta["column_sort"])
    except Exception:
        ordered = txts  # ordering must never lose recognized text
    text = "\n".join(ordered)
    meta["n_lines"] = len(ordered)
    try:
        atomic_write(work / "ocr.out", text + ("\n" if text else ""))
    except OSError as exc:
        return fail(EXIT_OCR_ERROR, f"cannot write ocr.out: {exc!r}")
    meta["exit_code"] = EXIT_OK
    meta["total_secs"] = round(time.monotonic() - t_start, 3)
    write_meta(work, meta)
    return EXIT_OK


def _exit_parent_gone(work, meta, t_start):
    meta["error"] = "parent gone, exiting without request"
    meta["exit_code"] = EXIT_PARENT_GONE
    meta["total_secs"] = round(time.monotonic() - t_start, 3)
    write_meta(work, meta)
    return EXIT_PARENT_GONE


if __name__ == "__main__":
    raise SystemExit(main())
