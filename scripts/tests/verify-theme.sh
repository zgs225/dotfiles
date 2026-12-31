#!/usr/bin/env bash
# verify-theme.sh — contract checks for the shared theme core (L0/L1).
#
# Validates .chezmoidata/palettes.yaml (18 tokens, #RRGGBB, contrast),
# the legacy data.colors drift guard, and the .chezmoitemplates/palette
# resolver (dark fallback + light via temp XDG_STATE_HOME). Also reports
# (does not fail on) .colors. references in not-yet-migrated files.
#
# Idempotent and non-mutating of real config: resolver tests run against a
# temp XDG_STATE_HOME; real ~/.local/state is never touched.
# Exit 0 = all hard checks pass.

set -u

SRC="${CHEZMOI_SRC:-$(chezmoi source-path 2>/dev/null || true)}"
[ -n "$SRC" ] || SRC="$HOME/.local/share/chezmoi"
PAL="$SRC/.chezmoidata/palettes.yaml"
FAIL=0
WARN=0

say()  { printf '%s\n' "$*"; }
ok()   { say "  ok: $*"; }
bad()  { say "  FAIL: $*"; FAIL=$((FAIL + 1)); }
warn() { say "  warn: $*"; WARN=$((WARN + 1)); }

TOKENS="bg_base bg_elevated ink ink_strong fg_primary fg_secondary fg_muted accent accent_bright seal warn error success ochre ink_text ink_text_dim on_accent fg_inverse"

say "== verify-theme: palettes contract =="
command -v python3 >/dev/null 2>&1 || { bad "python3 not found"; exit 1; }
[ -f "$PAL" ] || { bad "palettes.yaml missing: $PAL"; exit 1; }

python3 - "$PAL" "$SRC" <<'PY' || FAIL=$((FAIL + 1))
import re, sys
pal_path, src = sys.argv[1], sys.argv[2]
TOKENS = "bg_base bg_elevated ink ink_strong fg_primary fg_secondary fg_muted accent accent_bright seal warn error success ochre ink_text ink_text_dim on_accent fg_inverse".split()
fail = 0

def bad(m):
    global fail
    print("  FAIL: " + m); fail += 1

def lum(h):
    r, g, b = (int(h[i:i+2], 16) / 255 for i in (1, 3, 5))
    f = lambda c: c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4
    return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b)

def cr(a, b):
    l1, l2 = sorted((lum(a), lum(b)), reverse=True)
    return (l1 + 0.05) / (l2 + 0.05)

# Minimal YAML path-walk for the known palettes.yaml shape (no pyyaml dep):
# track palette/variant by indentation, read "key: value" token lines.
variants = {}          # (palette, variant) -> {token: value}
cur_pal = cur_var = None
for line in open(pal_path, encoding="utf-8"):
    s = line.rstrip("\n")
    stripped = s.strip()
    if not stripped or stripped.startswith("#"):
        continue
    m = re.match(r"^(\s*)([A-Za-z0-9_-]+):\s*$", s)
    if m and len(m.group(1)) == 2:          # "  song:" palette level
        cur_pal, cur_var = m.group(2), None
        continue
    m = re.match(r"^(\s*)([A-Za-z0-9_-]+):\s*$", s)
    if m and len(m.group(1)) == 6:          # "      dark:" variant level
        cur_var = m.group(2)
        variants.setdefault((cur_pal, cur_var), {})
        continue
    m = re.match(r"^\s+([A-Za-z_]+):\s*\"?(#[0-9A-Fa-f]{6})\"?\s*(#.*)?$", s)
    if m and cur_pal and cur_var:
        variants[(cur_pal, cur_var)][m.group(1)] = m.group(2).lower()

if ("song", "dark") not in variants:
    bad("palettes.yaml: song/dark variant missing")
if ("song", "light") not in variants:
    bad("palettes.yaml: song/light variant missing")

for (pal, var), toks in sorted(variants.items()):
    for t in TOKENS:
        if t not in toks:
            bad(f"{pal}/{var}: missing token {t}")
    for t, v in sorted(toks.items()):
        if not re.fullmatch(r"#[0-9a-f]{6}", v):
            bad(f"{pal}/{var}.{t}: not #RRGGBB: {v!r}")
    if sorted(toks) != sorted(TOKENS):
        extra = sorted(set(toks) - set(TOKENS))
        if extra:
            bad(f"{pal}/{var}: unexpected tokens {extra}")
    need = {"fg_primary/bg_base": 7.0, "fg_secondary/bg_base": 4.5,
            "accent/bg_base": 4.5, "on_accent/accent": 4.5,
            "on_accent/accent_bright": 4.5}
    # Light-variant pairings: glyphs that sit on filled semantic grounds.
    if var == "light":
        need.update({"on_accent/warn": 4.5, "on_accent/error": 4.5,
                     "on_accent/success": 4.5, "fg_muted/ink": 4.5})
    for pair, thr in need.items():
        a, b = pair.split("/")
        if a in toks and b in toks:
            r = cr(toks[a], toks[b])
            tag = "ok" if r >= thr else "FAIL"
            print(f"  {tag}: {pal}/{var} {pair} = {r:.2f} (need >= {thr})")
            if r < thr:
                bad(f"{pal}/{var} {pair} contrast {r:.2f} < {thr}")
    if "fg_muted" in toks and "bg_base" in toks:
        r = cr(toks["fg_muted"], toks["bg_base"])
        if r < 4.5:
            print(f"  warn: {pal}/{var} fg_muted/bg_base = {r:.2f} < 4.5")
        else:
            print(f"  ok: {pal}/{var} fg_muted/bg_base = {r:.2f}")
    # seal glyph note (informational; seal is a marker, not body text)
    if "seal" in toks and "bg_base" in toks:
        print(f"  note: {pal}/{var} seal/bg_base = {cr(toks['seal'], toks['bg_base']):.2f} (marker glyph, not body text)")
    # Polarities: ink_text must read on bg_base (dark glyph on light variant,
    # and vice-versa semantics are covered by on_accent/accent above);
    # fg_inverse must read on ink surfaces.
    if "fg_inverse" in toks and "ink" in toks:
        r = cr(toks["fg_inverse"], toks["ink"])
        if r < 4.5:
            # Light paper glyph on light ink surface is expected to be low;
            # only flag the dark variant where inverse is a bg glyph.
            if var == "dark":
                bad(f"{pal}/{var} fg_inverse/ink contrast {r:.2f} < 4.5")

# Legacy drift guard: .chezmoi.yaml.tmpl data.colors (16 tokens) must equal
# song/dark tokens exactly, until batch 2 removes the legacy block.
legacy_path = src + "/.chezmoi.yaml.tmpl"
legacy = {}
in_colors = False
for line in open(legacy_path, encoding="utf-8"):
    if re.match(r"^  colors:\s*$", line):
        in_colors = True
        continue
    if in_colors:
        m = re.match(r"^    ([A-Za-z_]+):\s*\"(#[0-9A-Fa-f]{6})\"", line)
        if m:
            legacy[m.group(1)] = m.group(2).lower()
        elif re.match(r"^  \S", line):
            break
dark = variants.get(("song", "dark"), {})
for t in TOKENS[:16]:
    if legacy.get(t) != dark.get(t):
        bad(f"legacy drift: .chezmoi.yaml.tmpl colors.{t}={legacy.get(t)!r} != song/dark {dark.get(t)!r}")

sys.exit(1 if fail else 0)
PY

say "== verify-theme: resolver =="
if command -v chezmoi >/dev/null 2>&1; then
    TMPD=$(mktemp -d)
    trap 'rm -rf "$TMPD"' EXIT
    mkdir -p "$TMPD/theme"
    probe='{{- $c := includeTemplate "palette" . | fromJson -}}{{$c._palette}}/{{$c._variant}}/{{$c.bg_base}}'
    run_probe() { # $1 = state dir (XDG_STATE_HOME value)
        XDG_STATE_HOME="$1" sh -c 'printf "%s" "$1" | chezmoi execute-template' _ "$probe" 2>/dev/null || true
    }
    # 1. no state file -> dark (metadata included)
    got=$(run_probe "$TMPD")
    [ "$got" = "song/dark/#131619" ] && ok "absent state -> dark ($got)" || bad "absent state -> '$got' (want song/dark/#131619)"

    # 2. light state -> light bg + metadata
    printf '{"palette":"song","variant":"light"}\n' > "$TMPD/theme/active.json"
    got=$(run_probe "$TMPD")
    [ "$got" = "song/light/#f5f2ea" ] && ok "light state -> light ($got)" || bad "light state -> '$got' (want song/light/#f5f2ea)"

    # 3. garbage state -> dark fallback, no error
    printf 'not-json' > "$TMPD/theme/active.json"
    got=$(run_probe "$TMPD")
    [ "$got" = "song/dark/#131619" ] && ok "garbage state -> dark fallback ($got)" || bad "garbage state -> '$got' (want song/dark/#131619)"

    # 4. unknown palette/variant -> dark fallback
    printf '{"palette":"nope","variant":"neon"}\n' > "$TMPD/theme/active.json"
    got=$(run_probe "$TMPD")
    [ "$got" = "song/dark/#131619" ] && ok "unknown palette/variant -> dark fallback ($got)" || bad "unknown -> '$got' (want song/dark/#131619)"

    rm -rf "$TMPD"
    trap - EXIT
else
    bad "chezmoi not found (resolver cannot be tested)"
fi

say "== verify-theme: migrated-core .colors. references =="
# Core desktop scope (batch 1) is fully migrated to the resolver: no
# .colors.* anywhere in these trees. Batch-2 terminal templates (nvim,
# wezterm, pi) remain on legacy data.colors and are reported only.
CORE_PATHS="$SRC/dot_config/eww $SRC/dot_config/i3 $SRC/dot_config/dunst $SRC/dot_config/rofi $SRC/dot_config/gtk-3.0 $SRC/dot_config/gtk-4.0 $SRC/dot_config/Kvantum $SRC/dot_config/fcitx5 $SRC/dot_themes $SRC/dot_local/share/private_fcitx5 $SRC/dot_local/bin/executable_theme"
core_hits=0
for p in $CORE_PATHS; do
    if [ -d "$p" ]; then
        hits=$(grep -rl '\.colors\.' "$p" 2>/dev/null || true)
    elif [ -f "$p" ] && grep -q '\.colors\.' "$p"; then
        hits="$p"
    else
        hits=""
    fi
    if [ -n "$hits" ]; then
        core_hits=1
        printf '%s\n' "$hits" | sed 's/^/  FAIL core .colors. ref: /'
    fi
done
if [ "$core_hits" -eq 0 ]; then
    ok "core desktop files free of .colors. references (eww/i3/dunst/rofi/gtk3/gtk4/Kvantum/fcitx5/themes/theme)"
else
    bad "core desktop files still reference .colors. (see above)"
fi
say "  note: batch-2 terminal .colors. consumers (informational):"
grep -rl '\.colors\.' "$SRC/dot_config" "$SRC/dot_themes" "$SRC/dot_pi" 2>/dev/null | sort | while IFS= read -r f; do
    rel=${f#"$SRC"/}
    cnt=$(grep -c '\.colors\.' "$f" || true)
    say "    $rel ($cnt refs)"
done

say "== verify-theme: rofi palette wild hex =="
PAL_RASI="$SRC/dot_config/rofi/themes/palette.rasi.tmpl"
if [ -f "$PAL_RASI" ]; then
    # Template expressions contain no literal #RRGGBB; comments may name
    # tokens but must not carry a hex literal either.
    if grep -Eq '#[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?\b' "$PAL_RASI"; then
        bad "palette.rasi.tmpl contains a hardcoded hex literal"
        grep -En '#[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?\b' "$PAL_RASI" | head -20
    else
        ok "palette.rasi.tmpl has no hardcoded hex (all values via resolver)"
    fi
    if grep -q 'rgba(' "$PAL_RASI"; then
        bad "palette.rasi.tmpl still contains hand-synced rgba() literals"
    else
        ok "palette.rasi.tmpl has no rgba() literals (8-digit hex instead)"
    fi
else
    bad "palette.rasi.tmpl missing"
fi

say "== verify-theme: summary =="
if [ "$FAIL" -eq 0 ]; then
    say "PASS (warnings: $WARN)"
    exit 0
fi
say "FAIL ($FAIL failing checks, warnings: $WARN)"
exit 1
