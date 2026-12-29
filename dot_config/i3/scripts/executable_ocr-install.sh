#!/bin/bash
# ocr-install.sh — create/repair the persistent (user-level, non-repo) RapidOCR
# venvs used by ocr-preload.py. Manual only; never run from .chezmoiscripts.
#
#   ~/.local/share/ocr/venv-cpu   CPU:  rapidocr==3.10.1 + onnxruntime==1.32.0
#   ~/.local/share/ocr/venv-gpu   GPU:  rapidocr==3.10.1 + onnxruntime-gpu[cuda,cudnn]==1.32.0  (--gpu, ~1.5GB download, not installed on this host)
#
# Env overrides:
#   OCR_VENV_BASE   base dir (default: ~/.local/share/ocr)
#   OCR_PYTHON      base interpreter (default: mise python 3.12.13, then python3.12/python3)
#   OCR_WHEELS_DIR  local wheelhouse to reuse offline (default: /tmp/ocr_proto2/wheels if present)
#   OCR_PIP_CACHE   pip cache dir to reuse (default: pass through if set)
# Idempotent: existing venvs are repaired (pip install --upgrade of the pins).

set -euo pipefail

RAPIDOCR_PIN="${OCR_RAPIDOCR_PIN:-rapidocr==3.10.1}"
ORT_CPU_PIN="${OCR_ORT_PIN:-onnxruntime==1.32.0}"
ORT_GPU_PIN="${OCR_ORT_GPU_PIN:-onnxruntime-gpu[cuda,cudnn]==1.32.0}"
VENV_BASE="${OCR_VENV_BASE:-$HOME/.local/share/ocr}"
WHEELS_DIR="${OCR_WHEELS_DIR:-/tmp/ocr_proto2/wheels}"

usage() {
    cat <<'EOF'
Usage: ocr-install.sh [--gpu] [--help]

  (no args)  Create/repair the CPU venv at $OCR_VENV_BASE/venv-cpu
             (default ~/.local/share/ocr/venv-cpu) with
             rapidocr==3.10.1 and onnxruntime==1.32.0 (CPU).
  --gpu      Also build $OCR_VENV_BASE/venv-gpu with
             onnxruntime-gpu[cuda,cudnn]==1.32.0. This REALLY downloads
             ~1.5 GB of nvidia wheels and installs them; requires an NVIDIA
             driver. Not installed by default and NOT tested on this host.
  --help     Show this help.

Environment:
  OCR_VENV_BASE   venv base dir   (default ~/.local/share/ocr)
  OCR_PYTHON      base interpreter (default: mise 3.12.13, else python3.12/python3)
  OCR_WHEELS_DIR  local wheelhouse (default /tmp/ocr_proto2/wheels if it exists)
  OCR_PIP_CACHE   pip cache dir    (default: unset)
EOF
}

die() { echo "ocr-install: $*" >&2; exit 1; }

find_python() {
    if [[ -n "${OCR_PYTHON:-}" ]]; then
        [[ -x "$OCR_PYTHON" ]] || die "OCR_PYTHON not executable: $OCR_PYTHON"
        printf '%s\n' "$OCR_PYTHON"; return 0
    fi
    local cand
    for cand in \
        "$HOME/.local/share/mise/installs/python/3.12.13/bin/python3.12" \
        "$(command -v python3.12 || true)" \
        "$(command -v python3 || true)"; do
        if [[ -n "$cand" && -x "$cand" ]]; then
            printf '%s\n' "$cand"; return 0
        fi
    done
    die "no python3 interpreter found (set OCR_PYTHON)"
}

build_venv() {
    local dest="$1" pin="$2" label="$3"
    local py pip_args=()
    py="$(find_python)"
    echo "==> [$label] interpreter: $py"
    echo "==> [$label] venv: $dest  pin: $pin"

    if [[ ! -x "$dest/bin/python" ]]; then
        "$py" -m venv "$dest"
    elif grep -q '/tmp/' "$dest/pyvenv.cfg" 2>/dev/null; then
        # Copied/relocated venvs keep stale /tmp shebangs and are not safely
        # reusable; refuse (never auto-delete a user venv) and tell the
        # operator to move it aside and re-run for a clean rebuild.
        die "existing venv $dest references /tmp in pyvenv.cfg (relocated venv?); move it aside (e.g. mv $dest ${dest}.old) and re-run ocr-install.sh to rebuild cleanly"
    fi
    # shellcheck disable=SC1091  # venv activate is generated, not in repo
    . "$dest/bin/activate"
    python -m pip install --upgrade pip >/dev/null

    if [[ -d "$WHEELS_DIR" ]]; then
        echo "==> [$label] reusing wheelhouse + cache: $WHEELS_DIR"
        pip_args+=(--no-index --find-links "$WHEELS_DIR")
        # onnxruntime CPU wheel may only be in the pip cache, not the wheelhouse:
        # fall back to normal resolution when the pin is not in the wheelhouse.
        if ! ls "$WHEELS_DIR"/onnxruntime*.whl >/dev/null 2>&1 \
            && ! ls "$WHEELS_DIR"/onnxruntime_gpu*.whl >/dev/null 2>&1; then
            pip_args=()
        fi
    fi
    if [[ -n "${OCR_PIP_CACHE:-}" ]]; then
        pip_args+=(--cache-dir "$OCR_PIP_CACHE")
    fi

    # shellcheck disable=SC2086  # pin intentionally unquoted for extras syntax
    python -m pip install "${pip_args[@]}" "$RAPIDOCR_PIN" $pin

    echo "==> [$label] verifying imports (offline) ..."
    python - "$dest" <<'PYEOF'
import sys
from pathlib import Path
import onnxruntime as ort
try:
    from importlib.metadata import version
    rapid_ver = version("rapidocr")
except Exception:
    rapid_ver = "unknown"
print(f"    onnxruntime={ort.__version__} rapidocr={rapid_ver} providers={ort.get_available_providers()}")
from rapidocr import RapidOCR
eng = RapidOCR(params={"Global.log_level": "critical"})
for name in ("_load_det_model", "_load_cls_model", "_load_rec_model"):
    getattr(eng, name)()
    obj = getattr(eng, {"_load_det_model": "text_det", "_load_cls_model": "text_cls",
                        "_load_rec_model": "text_rec"}[name])
    sess = getattr(obj, "session", None)
    inner = getattr(sess, "session", sess)
    assert sess is not None and inner is not None and hasattr(inner, "get_providers"), f"{name} session missing"
    provs = inner.get_providers()
    assert provs, f"{name} inner session has no providers"
    print(f"    {name}: providers={provs}")
print("    models (default): "
      f"det={eng.cfg.Det.model_type}/{eng.cfg.Det.ocr_version} "
      f"rec={eng.cfg.Rec.model_type}/{eng.cfg.Rec.ocr_version}")
print(f"    venv python ok: {sys.executable}")
PYEOF
    local size
    size="$(du -sh "$dest" | cut -f1)"
    echo "==> [$label] done: $dest ($size)"
}

main() {
    local want_gpu=0
    while (( $# > 0 )); do
        case "$1" in
            --gpu) want_gpu=1 ;;
            --help|-h) usage; exit 0 ;;
            *) die "unknown argument: $1 (try --help)" ;;
        esac
        shift
    done

    mkdir -p "$VENV_BASE"
    build_venv "$VENV_BASE/venv-cpu" "$ORT_CPU_PIN" "cpu"
    if (( want_gpu )); then
        build_venv "$VENV_BASE/venv-gpu" "$ORT_GPU_PIN" "gpu"
    fi
    echo
    echo "Installed. screenshot.sh OCR picks up:"
    echo "  CPU: $VENV_BASE/venv-cpu/bin/python   (override: OCR_CPU_PYTHON)"
    (( want_gpu )) && echo "  GPU: $VENV_BASE/venv-gpu/bin/python   (override: OCR_GPU_PYTHON)"
    return 0
}

main "$@"
