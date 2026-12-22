# Route bare `dsh` through the agent-only Gitea bot wrapper.
# mise shims precede ~/.local/bin on PATH, so a thin function is required;
# ~/.local/bin/dsh itself calls the real mise install path (no recursion).
dsh() { "$HOME/.local/bin/dsh" "$@" }
