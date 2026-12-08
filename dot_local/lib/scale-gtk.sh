#!/bin/sh
# ---------------------------------------------------------------------------
# scale-gtk.sh — the ONE place a per-app GTK factor is resolved.
#
# Sourced by ~/.local/bin/{thunar,remmina,bowel}.  After sourcing, callers have
#   $SCALE_GDK_SCALE       integer window factor       (168 -> 2)
#   $SCALE_GDK_DPI_SCALE   1/factor, keeps text at its Xft.dpi size (0.5000)
#
# WHY THERE IS NOTHING TO DERIVE HERE
#   The numbers come from the one scale model:
#     ~/.config/scale.env                 chezmoi-rendered from
#                                         .chezmoitemplates/scale (boot value)
#     ~/.local/state/scale/runtime.env    rewritten by displayctl's
#                                         post-switch hook 15-scale-env on
#                                         every DPI change, and it WINS
#   No xrdb, no awk, no int((dpi+48)/96) -- those three copies were exactly the
#   drift this replaced.  A wrapper must never re-derive; if a value is missing
#   it falls back to 1x, which is the safe (unscaled) answer.
#
# Precedence: runtime -> boot-time -> 1.
# ---------------------------------------------------------------------------

[ -f "$HOME/.config/scale.env" ] && . "$HOME/.config/scale.env"
[ -f "${_SCALE_RUNTIME:-/dev/null}" ] && . "$_SCALE_RUNTIME"

SCALE_GDK_SCALE="${SCALE_GDK_SCALE:-${_SCALE_GDK_SCALE:-1}}"
SCALE_GDK_DPI_SCALE="${SCALE_GDK_DPI_SCALE:-${_SCALE_GDK_DPI_SCALE:-1}}"
