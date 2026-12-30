#!/usr/bin/env bash
# voice-dictate-install.sh — install/repair the user-level (non-repo) ASR stack
# used by voice-dictate: transcribe.cpp (transcribe-cli) + Cohere Transcribe
# 2.0-nano GGUF(s) + Silero VAD v5 ONNX (MIT). Manual only; never run from .chezmoiscripts.
#
#   $VD_BASE/transcribe.cpp/build/bin/transcribe-cli   (pure CPU build)
#   $VD_BASE/models/cohere-transcribe-2.0-nano-Q5_K_M.gguf   (default model)
#   $VD_BASE/models/silero_vad_v5.onnx                      (VAD v5 ONNX, optional at runtime)
#   $VD_BASE/sherpa/lib/libonnxruntime.so + libsherpa-onnx-c-api.so (preprocess)
#   $VD_BASE/models/campplus_zh.onnx + dpdfnet_baseline.onnx (preprocess models)
#
# Env overrides:
#   VD_BASE         base dir (default: ~/.local/share/voice-dictate)
#   VD_MODELS_DIR   offline reuse dir: a GGUF with matching sha256 found there
#                   is copied instead of downloaded (mirrors OCR_WHEELS_DIR)
#                   Applies to GGUFs/ONNX/models by local filename (incl. silero_vad_v5.onnx).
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
# filename|url|sha256|size-bytes
PIN_Q5_K_M="cohere-transcribe-2.0-nano-Q5_K_M.gguf|${HF_NANO_BASE}/cohere-transcribe-2.0-nano-Q5_K_M.gguf|b4777c482d026ef4f9b9df26692e41abf0a214cf4324ebbee86756e97c16286f|385788960"
PIN_Q4_K_M="cohere-transcribe-2.0-nano-Q4_K_M.gguf|${HF_NANO_BASE}/cohere-transcribe-2.0-nano-Q4_K_M.gguf|96685bb54510d43e6cd7c729d02931a232466721cc4de3cec5d5d4f3438bcf81|334728224"
PIN_Q8_0="cohere-transcribe-2.0-nano-Q8_0.gguf|${HF_NANO_BASE}/cohere-transcribe-2.0-nano-Q8_0.gguf|2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89|527797280"
PIN_VAD_V5="silero_vad_v5.onnx|https://github.com/snakers4/silero-vad/raw/refs/tags/v5.0/files/silero_vad.onnx|6b99cbfd39246b6706f98ec13c7c50c6b299181f2474fa05cbc8046acc274396|2313101"
# Preprocess stack: sherpa-onnx v2.0.4 shared libs + campplus embedding + dpdfnet enhancement.
# The tarball pin's extracted members are pinned individually below; only those two
# libs are installed (to $VD_BASE/sherpa/lib/). Note: upstream release dir really is
# spelled "speaker-recongition-models" (sic).
SHERPA_RELEASE_BASE="https://github.com/k2-fsa/sherpa-onnx/releases/download"
SHERPA_TARBALL_TOP="sherpa-onnx-v2.0.4-linux-x64-shared-no-tts"
PIN_SHERPA_TARBALL="sherpa-onnx-v2.0.4-linux-x64-shared-no-tts.tar.bz2|${SHERPA_RELEASE_BASE}/v2.0.4/sherpa-onnx-v2.0.4-linux-x64-shared-no-tts.tar.bz2|cfcec5d93bf52bd3d4653fe766a6cf6018ca2986563a4245617b9353c1eb1327|41877951"
PIN_ONNXRUNTIME="libonnxruntime.so||4b3607aebd1784b26b6f9b20e4bd974c7ab8287043e4d095cb7d2cb40b5e566e|27026609"
PIN_SHERPA_CAPI="libsherpa-onnx-c-api.so||a01f09f095921f3c920d4ab9034d91a8517970741eac6e818fbb8385ce921a3f|7299880"
PIN_CAMPPLUS="campplus_zh.onnx|${SHERPA_RELEASE_BASE}/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx|e6af4d4c444f3dab01d991bb9b7d5af98eb979e329f6c8880a19d5553561ed25|28281139"
PIN_DPDFNET="dpdfnet_baseline.onnx|${SHERPA_RELEASE_BASE}/speech-enhancement-models/dpdfnet_baseline.onnx|debaf0e8893479fca91b8b4c1eae8db195aa8980ccc9012f5809fde2b738151a|8791035"

usage() {
    cat <<'EOF'
Usage: voice-dictate-install.sh [--model Q4_K_M|Q8_0] [--force] [--check] [--help]

  (no args)       Clone/checkout pinned transcribe.cpp to $VD_BASE/transcribe.cpp,
                  build transcribe-cli (CMake Release, Ninja if available),
                  download default Q5_K_M model + silero_vad_v5.onnx (Silero VAD v5 ONNX, MIT, sha256-verified),
                  and install the preprocess stack (sherpa-onnx v2.0.4 libs
                  libonnxruntime.so/libsherpa-onnx-c-api.so to $VD_BASE/sherpa/lib/,
                  plus campplus_zh.onnx and dpdfnet_baseline.onnx models).
  --model <quant> Additionally download that quantization (Q4_K_M or Q8_0).
  --force         Rebuild even if clone/bin already present; re-download on sha mismatch.
  --check         Read-only diagnosis: report BASE, transcribe-cli, the three
                  model quants, the VAD v5 ONNX model (silero_vad_v5.onnx), the two sherpa libs and the
                  campplus/dpdfnet models (existence/size/sha vs pin),
                  and the clone commit. Modifies nothing.
  --help          Show this help.

Environment:
  VD_BASE         base dir (default ~/.local/share/voice-dictate)
  VD_MODELS_DIR   offline reuse dir for assets with matching sha256 (default unset):
                  GGUFs/ONNX/models by local filename, the sherpa tarball by tarball
                  filename, or an extracted sherpa tree/lib dir for the two libs

System build tools (git/cmake/a C++ compiler/curl/sha256sum/tar/bzip2) are NOT
installed by this script (no sudo); install them via eos-bootstrap/pacman, e.g.
  pacman -S git cmake gcc curl coreutils ninja tar bzip2
EOF
}

die() { echo "voice-dictate-install: $*" >&2; exit 1; }

sha_of() { sha256sum -- "$1" 2>/dev/null | awk '{print $1}'; }

# $1=pin record  $2=label  $3=optional dest dir relative to $VD_BASE (default: models)
# sets nothing, returns 0 ok / 1 missing-or-mismatch (for --check reporting)
report_one() {
    local pin="$1" label="$2" destdir="${3:-models}"
    local fname="${pin%%|*}"
    local rest="${pin#*|}"
    local _url="${rest%%|*}"
    local rest2="${rest#*|}"
    local sha="${rest2%%|*}" size="${rest2##*|}"
    local path="$VD_BASE/$destdir/$fname"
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
    report_one "$PIN_VAD_V5" "vad5" || true
    report_one "$PIN_ONNXRUNTIME" "onnxrt" "sherpa/lib" || true
    report_one "$PIN_SHERPA_CAPI" "sherpa" "sherpa/lib" || true
    report_one "$PIN_CAMPPLUS" "campplus" || true
    report_one "$PIN_DPDFNET" "dpdfnet" || true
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
    command -v tar >/dev/null 2>&1 || missing+=("tar")
    command -v bzip2 >/dev/null 2>&1 || missing+=("bzip2")
    command -v sha256sum >/dev/null 2>&1 || missing+=("sha256sum(coreutils)")
    if [ "${#missing[@]}" -gt 0 ]; then
        die "missing required tool(s): ${missing[*]}. Install system packages via eos-bootstrap/pacman (this script never runs sudo), e.g.: pacman -S git cmake gcc curl coreutils ninja tar bzip2"
    fi
}

# $1=pin record  $2=optional dest dir relative to $VD_BASE (default: models)
ensure_model() {
    local pin="$1" destdir="${2:-models}"
    local fname="${pin%%|*}"
    local rest="${pin#*|}"
    local url="${rest%%|*}"
    local rest2="${rest#*|}"
    local sha="${rest2%%|*}" size="${rest2##*|}"
    local dest="$VD_BASE/$destdir/$fname"
    mkdir -p "$VD_BASE/$destdir"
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
    local got_sz
    got_sz="$(stat -c %s -- "$tmp" 2>/dev/null || echo '?')"
    if [ "$got_sz" != "$size" ]; then
        rm -f -- "$tmp"
        die "size mismatch for $fname: got $got_sz want $size (refusing to install)"
    fi
    local got
    got="$(sha_of "$tmp")"
    if [ "$got" != "$sha" ]; then
        rm -f -- "$tmp"
        die "sha256 mismatch for $fname: got $got want $sha (refusing to install; re-check pin/url against docs/models/cohere-v2.md upstream)"
    fi
    mv -f -- "$tmp" "$dest"
    echo "==> $fname installed (sha256 OK)"
}

# $1=path  $2=pin record ; returns 0 iff the file exists and its sha256 matches the pin
file_matches_pin() {
    local path="$1" pin="$2"
    local rest="${pin#*|}"
    local rest2="${rest#*|}"
    local sha="${rest2%%|*}"
    [ -f "$path" ] && [ "$(sha_of "$path")" = "$sha" ]
}

# $1=path  $2=pin record  $3=label ; dies on missing/size/sha mismatch (refusing to install)
verify_pin_file() {
    local path="$1" pin="$2" label="${3:-$1}"
    local rest="${pin#*|}"
    local rest2="${rest#*|}"
    local sha="${rest2%%|*}" size="${rest2##*|}"
    [ -f "$path" ] || die "$label: missing (expected at $path; refusing to install)"
    local got
    got="$(stat -c %s -- "$path" 2>/dev/null || echo '?')"
    [ "$got" = "$size" ] || die "$label: size mismatch: got $got want $size (at $path; refusing to install)"
    got="$(sha_of "$path")"
    [ "$got" = "$sha" ] || die "$label: sha256 mismatch: got $got want $sha (at $path; refusing to install)"
}

# $1=src  $2=pin record  $3=dest ; verify src, copy to a temp sibling, verify again, then mv
install_verified_lib() {
    local src="$1" pin="$2" dest="$3"
    local fname="$(basename -- "$dest")"
    verify_pin_file "$src" "$pin" "$fname"
    local tmp="$dest.tmp.$$"
    cp -- "$src" "$tmp" || { rm -f -- "$tmp"; die "failed to copy $fname to $dest (refusing to install)"; }
    verify_pin_file "$tmp" "$pin" "$fname"
    mv -f -- "$tmp" "$dest"
    echo "==> $fname installed (sha256 OK)"
}

ensure_sherpa_libs() {
    local libdir="$VD_BASE/sherpa/lib"
    mkdir -p "$libdir"
    local onnx_dest="$libdir/libonnxruntime.so" capi_dest="$libdir/libsherpa-onnx-c-api.so"
    if file_matches_pin "$onnx_dest" "$PIN_ONNXRUNTIME" && file_matches_pin "$capi_dest" "$PIN_SHERPA_CAPI"; then
        echo "==> sherpa-onnx libs already present, sha256 OK (skip)"
        return 0
    fi
    # Offline reuse: an already-extracted tree/lib dir under $VD_MODELS_DIR wins.
    if [ -n "$VD_MODELS_DIR" ]; then
        local cand
        for cand in "$VD_MODELS_DIR/$SHERPA_TARBALL_TOP/lib" "$VD_MODELS_DIR/lib" "$VD_MODELS_DIR"; do
            if file_matches_pin "$cand/libonnxruntime.so" "$PIN_ONNXRUNTIME" && file_matches_pin "$cand/libsherpa-onnx-c-api.so" "$PIN_SHERPA_CAPI"; then
                echo "==> sherpa-onnx libs reusing $cand (sha256 OK)"
                install_verified_lib "$cand/libonnxruntime.so" "$PIN_ONNXRUNTIME" "$onnx_dest"
                install_verified_lib "$cand/libsherpa-onnx-c-api.so" "$PIN_SHERPA_CAPI" "$capi_dest"
                return 0
            fi
        done
    fi
    local tname="${PIN_SHERPA_TARBALL%%|*}"
    local trest="${PIN_SHERPA_TARBALL#*|}"
    local turl="${trest%%|*}"
    local trest2="${trest#*|}"
    local tsha="${trest2%%|*}" tsize="${trest2##*|}"
    local workdir="$VD_BASE/sherpa/.extract.$$"
    mkdir -p "$workdir"
    local tarball_path="$workdir/$tname"
    if [ -n "$VD_MODELS_DIR" ] && [ -f "$VD_MODELS_DIR/$tname" ]; then
        echo "==> sherpa-onnx tarball reusing $VD_MODELS_DIR/$tname (verifying)"
        cp -- "$VD_MODELS_DIR/$tname" "$tarball_path" || { rm -rf -- "$workdir"; die "failed to copy offline tarball $VD_MODELS_DIR/$tname (refusing to install)"; }
    else
        echo "==> downloading $tname ($tsize bytes, pin sha256 $tsha)"
        echo "    from $turl"
        curl -L --fail --retry 3 -o "$tarball_path" -- "$turl" || { rm -rf -- "$workdir"; die "download failed: $turl"; }
    fi
    local got_sz got_sha
    got_sz="$(stat -c %s -- "$tarball_path" 2>/dev/null || echo '?')"
    got_sha="$(sha_of "$tarball_path")"
    if [ "$got_sz" != "$tsize" ] || [ "$got_sha" != "$tsha" ]; then
        rm -rf -- "$workdir"
        die "sherpa-onnx tarball verification failed for $tname: got size $got_sz sha256 $got_sha, want size $tsize sha256 $tsha (refusing to install)"
    fi
    # Extract only the two pinned libs; nothing else is installed.
    if ! tar -xjf "$tarball_path" -C "$workdir" -- "$SHERPA_TARBALL_TOP/lib/libonnxruntime.so" "$SHERPA_TARBALL_TOP/lib/libsherpa-onnx-c-api.so"; then
        rm -rf -- "$workdir"
        die "failed to extract sherpa-onnx libs from $tname (refusing to install)"
    fi
    local src_onnx="$workdir/$SHERPA_TARBALL_TOP/lib/libonnxruntime.so"
    local src_capi="$workdir/$SHERPA_TARBALL_TOP/lib/libsherpa-onnx-c-api.so"
    # Verify BOTH extracted libs against their pins before installing either.
    if ! ( verify_pin_file "$src_onnx" "$PIN_ONNXRUNTIME" "libonnxruntime.so" && verify_pin_file "$src_capi" "$PIN_SHERPA_CAPI" "libsherpa-onnx-c-api.so" ); then
        rm -rf -- "$workdir"
        die "extracted sherpa-onnx lib failed pin verification (refusing to install)"
    fi
    install_verified_lib "$src_onnx" "$PIN_ONNXRUNTIME" "$onnx_dest"
    install_verified_lib "$src_capi" "$PIN_SHERPA_CAPI" "$capi_dest"
    rm -rf -- "$workdir"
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
    ensure_model "$PIN_VAD_V5"
    ensure_sherpa_libs
    ensure_model "$PIN_CAMPPLUS"
    ensure_model "$PIN_DPDFNET"
    if [ -n "$extra_pin" ]; then
        ensure_model "$extra_pin"
    fi
    echo
    echo "Installed. voice-dictate picks up:"
    echo "  BIN:   $VD_BASE/transcribe.cpp/build/bin/transcribe-cli (override: VD_BIN)"
    echo "  MODEL: $VD_BASE/models/cohere-transcribe-2.0-nano-Q5_K_M.gguf (override: VD_MODEL)"
    echo "  VAD:   $VD_BASE/models/silero_vad_v5.onnx (Silero VAD v5 ONNX, MIT; optional; override: VD_VAD_MODEL)"
    echo "  SHERPA LIBS: $VD_BASE/sherpa/lib/libonnxruntime.so, $VD_BASE/sherpa/lib/libsherpa-onnx-c-api.so"
    echo "  CAMPPLUS: $VD_BASE/models/campplus_zh.onnx"
    echo "  DPDFNET:  $VD_BASE/models/dpdfnet_baseline.onnx"
    echo "Verify any time with: voice-dictate-install.sh --check"
}

main "$@"
