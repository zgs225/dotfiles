# Agent-only Gitea bot identity for the coding agent (pi).
# Loaded by ~/.local/bin/agent-git-exec; never source from interactive shell rc files.
unset GITEA_TOKEN
# Ensure inherited overrides cannot bypass the bot ssh config in gitea-bot.gitconfig.
unset GIT_SSH_COMMAND GIT_SSH
if [ -r "$HOME/.config/pi/gitea-bot.env" ]; then
    set -a
    . "$HOME/.config/pi/gitea-bot.env"
    set +a
fi
if [ -z "${GITEA_TOKEN:-}" ]; then
    echo "gitea-bot-env: missing GITEA_TOKEN in ~/.config/pi/gitea-bot.env" >&2
fi
export GITEA_INSTANCE_URL="https://git.yuez.me"
export GITEA_URL="https://git.yuez.me"
export GIT_CONFIG_GLOBAL="$HOME/.config/pi/gitea-bot.gitconfig"
export GIT_AUTHOR_NAME="pi-bot"
export GIT_AUTHOR_EMAIL="pi-bot@yuez.me"
export GIT_COMMITTER_NAME="pi-bot"
export GIT_COMMITTER_EMAIL="pi-bot@yuez.me"
