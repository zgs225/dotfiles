#!/usr/bin/env bash
# voice-dictate-install.sh — install/repair the user-level (non-repo) ASR stack
# used by voice-dictate: transcribe.cpp (transcribe-cli) + Cohere Transcribe
# 2.0-nano GGUF(s) + Silero VAD GGUF. Manual only; never run from .chezmoiscripts.
#
#   $VD_BASE/transcribe.cpp/build/bin/transcribe-cli   (pure CPU build)
#   $VD_BASE/models/cohere-transcribe-2.0-nano-Q5_K_M.gguf   (default model)
#   $VD_BASE/models/silero-vad-v6.2-F32.gguf                 (VAD, optional at runtime)
#
# Env overrides:
#   VD_BASE         base dir (default: ~/.local/share/voice-dictate)
#   VD_MODELS_DIR   offline reuse dir: a GGUF with matching sha256 found there
#                   is copied instead of downloaded (mirrors OCR_WHEELS_DIR)
# Idempotent: files already present with matching sha256 are skipped; a clone
# already at the pinned commit with an existing binary skips the build
# (--force rebuilds). Downloads land in a temp file, are sha256-verified, and
# only then moved into place. This script never uses sudo and never writes
# outside $VD_BASE (system packages belong to eos-bootstrap/pacman).

set -euo pipefail

# ---------------- pinned provenance (do not guess; update deliberately) ----------------
VD_BASE="${VD_BASE:-$HOME/.local/share/voice-dictate}"
VD_MODELS_DIR="${VD_MODELS_DIR:-}"
TRANSCRIBE_CPP_REPO="https://github.com/handy-computer/transcribe.cpp.git"
TRANSCRIBE_CPP_COMMIT="fcdf11ce393741db1bf7a84c9d3b6d74c6684866"
HF_NANO_BASE="https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/main"
HF_VAD_BASE="https://huggingface.co/handy-computer/silero-vad-v6.2-gguf/resolve/main"
# filename|url|sha256|size-bytes
PIN_Q5_K_M="cohere-transcribe-2.0-nano-Q5_K_M.gguf|${HF_NANO_BASE}/cohere-transcribe-2.0-nano-Q5_K_M.gguf|b4777c482d026ef4f9b9df26692e41abf0a214cf4324ebbee86756e97c16286f|385788960"
PIN_Q4_K_M="cohere-transcribe-2.0-nano-Q4_K_M.gguf|${HF_NANO_BASE}/cohere-transcribe-2.0-nano-Q4_K_M.gguf|96685bb54510d43e6cd7c729d02931a232466721cc4de3cec5d5d4f3438bcf81|334728224"
PIN_Q8_0="cohere-transcribe-2.0-nano-Q8_0.gguf|${HF_NANO_BASE}/cohere-transcribe-2.0-nano-Q8_0.gguf|2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89|527797280"
PIN_VAD="silero-vad-v6.2-F32.gguf|${HF_VAD_BASE}/silero-vad-v6.2-F32.gguf|0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6|1241056"

usage() {
    cat <<'EOF'
Usage: voice-dictate-install.sh [--model Q4_K_M|Q8_0] [--force] [--check] [--help]

  (no args)       Clone/checkout pinned transcribe.cpp to $VD_BASE/transcribe.cpp,
                  build transcribe-cli (CMake Release, Ninja if available),
                  download default Q5_K_M model + silero-vad (sha256-verified).
  --model <quant> Additionally download that quantization (Q4_K_M or Q8_0).
  --force         Rebuild even if clone/bin already present; re-download on sha mismatch.
  --check         Read-only diagnosis: report BASE, transcribe-cli, the three
                  model quants and the VAD model (existence/size/sha vs pin),
                  and the clone commit. Modifies nothing.
  --help          Show this help.

Environment:
  VD_BASE         base dir (default ~/.local/share/voice-dictate)
  VD_MODELS_DIR   offline reuse dir for GGUFs with matching sha256 (default unset)

System build tools (git/cmake/a C++ compiler/curl/sha256sum) are NOT installed
by this script (no sudo); install them via eos-bootstrap/pacman, e.g.
  pacman -S git cmake gcc curl coreutils ninja
EOF
}

die() { echo "voice-dictate-install: $*" >&2; exit 1; }

sha_of() { sha256sum -- "$1" 2>/dev/null | awk '{print $1}'; }

# $1=pin record  $2=label ; sets nothing, returns 0 ok / 1 missing-or-mismatch (for --check reporting)
report_one() {
    local pin="$1" label="$2"
    local fname="${pin%%|*}"
    local rest="${pin#*|}"
    local _url="${rest%%|*}"
    local rest2="${rest#*|}"
    local sha="${rest2%%|*}" size="${rest2##*|}"
    local path="$VD_BASE/models/$fname"
    if [ -f "$path" ]; then
        local actual_sz actual_sha match="mismatch"
        actual_sz="$(stat -c %s -- "$path" 2>/dev/null || echo '?')"
        if command -v sha256sum >/dev/null 2>&1; then
            actual_sha="$(sha_of "$path")"
            [ "$actual_sha" = "$sha" ] && match="sha256 OK vs pin"
        else
            actual_sha="(sha256sum unavailable)"
        fi
        printf '  %-8s present size=%s (pin %s) sha256=%s [%s]\n' "$label" "$actual_sz" "$size" "$actual_sha" "$match"
        [ "$match" = "sha256 OK vs pin" ]
    else
        printf '  %-8s MISSING %s (pin size %s sha256 %s)\n' "$label" "$path" "$size" "$sha"
        return 1
    fi
}

do_check() {
    echo "voice-dictate-install --check (read-only)"
    echo "BASE (VD_BASE)=$VD_BASE"
    local bin="$VD_BASE/transcribe.cpp/build/bin/transcribe-cli"
    if [ -x "$bin" ]; then
        printf '  bin      present+executable %s size=%s\n' "$bin" "$(stat -c %s -- "$bin" 2>/dev/null || echo '?')"
    elif [ -e "$bin" ]; then
        printf '  bin      present but NOT executable %s\n' "$bin"
    else
        printf '  bin      MISSING %s\n' "$bin"
    fi
    report_one "$PIN_Q5_K_M" "Q5_K_M" || true
    report_one "$PIN_Q4_K_M" "Q4_K_M" || true
    report_one "$PIN_Q8_0" "Q8_0" || true
    report_one "$PIN_VAD" "vad" || true
    local repo="$VD_BASE/transcribe.cpp"
    if [ -d "$repo/.git" ] && command -v git >/dev/null 2>&1; then
        local head dirty
        head="$(git -C "$repo" rev-parse HEAD 2>/dev/null || echo '?')"
        dirty="$(git -C "$repo" status --porcelain 2>/dev/null | head -n 1)"
        printf '  clone    commit=%s pin=%s %s%s\n' "$head" "$TRANSCRIBE_CPP_COMMIT" \
            "$([ "$head" = "$TRANSCRIBE_CPP_COMMIT" ] && echo 'matches pin' || echo 'DIFFERS from pin')" \
            "$([ -n "$dirty" ] && echo ' dirty(untracked/modified present)' || echo ' clean')"
        printf '  repo     %s\n' "$TRANSCRIBE_CPP_REPO"
    else
        printf '  clone    MISSING/not a git repo at %s (pin %s)\n' "$repo" "$TRANSCRIBE_CPP_COMMIT"
    fi
    return 0
}

require_tools() {
    local missing=()
    command -v git >/dev/null 2>&1 || missing+=("git")
    command -v cmake >/dev/null 2>&1 || missing+=("cmake")
    { command -v c++ >/dev/null 2>&1 || command -v g++ >/dev/null 2>&1 || command -v gcc >/dev/null 2>&1; } || missing+=("gcc/c++")
    command -v curl >/dev/null 2>&1 || missing+=("curl")
    command -v sha256sum >/dev/null 2>&1 || missing+=("sha256sum(coreutils)")
    if [ "${#missing[@]}" -gt 0 ]; then
        die "missing required tool(s): ${missing[*]}. Install system packages via eos-bootstrap/pacman (this script never runs sudo), e.g.: pacman -S git cmake gcc curl coreutils ninja"
    fi
}

# $1=pin record
ensure_model() {
    local pin="$1"
    local fname="${pin%%|*}"
    local rest="${pin#*|}"
    local url="${rest%%|*}"
    local rest2="${rest#*|}"
    local sha="${rest2%%|*}" size="${rest2##*|}"
    local dest="$VD_BASE/models/$fname"
    mkdir -p "$VD_BASE/models"
    if [ -f "$dest" ] && [ "$(sha_of "$dest")" = "$sha" ]; then
        echo "==> $fname already present, sha256 OK (skip)"
        return 0
    fi
    if [ -f "$dest" ]; then
        echo "==> $fname present but sha256 mismatch (expected $sha); re-downloading"
    fi
    # Offline reuse: matching file in $VD_MODELS_DIR wins over the network.
    if [ -n "$VD_MODELS_DIR" ] && [ -f "$VD_MODELS_DIR/$fname" ] && [ "$(sha_of "$VD_MODELS_DIR/$fname")" = "$sha" ]; then
        echo "==> $fname reusing $VD_MODELS_DIR/$fname (sha256 OK)"
        cp -- "$VD_MODELS_DIR/$fname" "$dest.tmp.$$"
        mv -f -- "$dest.tmp.$$" "$dest"
        return 0
    fi
    echo "==> downloading $fname ($size bytes, pin sha256 $sha)"
    echo "    from $url"
    local tmp="$dest.part.$$"
    curl -L --fail --retry 3 -o "$tmp" -- "$url" || { rm -f -- "$tmp"; die "download failed: $url"; }
    local got
    got="$(sha_of "$tmp")"
    if [ "$got" != "$sha" ]; then
        rm -f -- "$tmp"
        die "sha256 mismatch for $fname: got $got want $sha (refusing to install; re-check pin/url against docs/models/cohere-v2.md upstream)"
    fi
    mv -f -- "$tmp" "$dest"
    echo "==> $fname installed (sha256 OK)"
}

ensure_engine() {
    local repo="$VD_BASE/transcribe.cpp"
    local bin="$repo/build/bin/transcribe-cli"
    mkdir -p "$VD_BASE"
    if [ -d "$repo/.git" ]; then
        local head
        head="$(git -C "$repo" rev-parse HEAD 2>/dev/null || echo '')"
        if [ "$head" != "$TRANSCRIBE_CPP_COMMIT" ]; then
            echo "==> checkout pinned commit $TRANSCRIBE_CPP_COMMIT (was ${head:-unknown})"
            git -C "$repo" fetch --depth 1 origin "$TRANSCRIBE_CPP_COMMIT" 2>/dev/null \
                || git -C "$repo" fetch origin
            git -C "$repo" checkout --detach "$TRANSCRIBE_CPP_COMMIT"
            FORCE=1
        else
            echo "==> clone already at pin $TRANSCRIBE_CPP_COMMIT"
        fi
    else
        if [ -e "$repo" ]; then
            die "$repo exists but is not a git clone; move it aside and re-run (refusing to delete)"
        fi
        echo "==> cloning $TRANSCRIBE_CPP_REPO"
        git clone --no-checkout "$TRANSCRIBE_CPP_REPO" "$repo"
        git -C "$repo" checkout --detach "$TRANSCRIBE_CPP_COMMIT"
        FORCE=1
    fi
    if [ -x "$bin" ] && [ "$FORCE" != "1" ]; then
        echo "==> transcribe-cli already built (skip build; use --force to rebuild): $bin"
        return 0
    fi
    echo "==> building transcribe-cli (CMake Release; Ninja if available, else default generator)"
    local gen_args=()
    if command -v ninja >/dev/null 2>&1; then
        gen_args=(-G Ninja)
    fi
    cmake -S "$repo" -B "$repo/build" -DCMAKE_BUILD_TYPE=Release "${gen_args[@]}"
    cmake --build "$repo/build" --target transcribe-cli -j
    [ -x "$bin" ] || die "build finished but binary missing: $bin"
    echo "==> built $bin"
}

main() {
    local check=0 extra_pin=""
    FORCE=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --check) check=1 ;;
            --force) FORCE=1 ;;
            --model)
                [ $# -ge 2 ] || die "--model needs an argument (Q4_K_M|Q8_0)"
                case "$2" in
                    Q4_K_M) extra_pin="$PIN_Q4_K_M" ;;
                    Q8_0) extra_pin="$PIN_Q8_0" ;;
                    *) die "unknown --model: $2 (want Q4_K_M|Q8_0; default Q5_K_M is always installed)" ;;
                esac
                shift ;;
            --help|-h) usage; exit 0 ;;
            *) die "unknown argument: $1 (try --help)" ;;
        esac
        shift
    done

    if [ "$check" = "1" ]; then
        do_check
        return 0
    fi

    require_tools
    echo "==> BASE=$VD_BASE"
    echo "==> repo pin=$TRANSCRIBE_CPP_REPO @ $TRANSCRIBE_CPP_COMMIT"
    ensure_engine
    ensure_model "$PIN_Q5_K_M"
    ensure_model "$PIN_VAD"
    if [ -n "$extra_pin" ]; then
        ensure_model "$extra_pin"
    fi
    echo
    echo "Installed. voice-dictate picks up:"
    echo "  BIN:   $VD_BASE/transcribe.cpp/build/bin/transcribe-cli (override: VD_BIN)"
    echo "  MODEL: $VD_BASE/models/cohere-transcribe-2.0-nano-Q5_K_M.gguf (override: VD_MODEL)"
    echo "  VAD:   $VD_BASE/models/silero-vad-v6.2-F32.gguf (optional; override: VD_VAD_MODEL)"
    echo "Verify any time with: voice-dictate-install.sh --check"
}

main "$@"
