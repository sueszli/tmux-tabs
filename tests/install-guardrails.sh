#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT
export HOME="$sandbox/home space '\"quote" XDG_CONFIG_HOME=$sandbox/config
export CLAUDE_CONFIG_DIR=$HOME/.claude CODEX_HOME=$HOME/.codex PI_CODING_AGENT_DIR=$HOME/.pi/agent
export TABS_TEST_REPO=$repo TABS_TEST_LOG=$sandbox/downloads
export SHELL=/bin/zsh ZDOTDIR="$sandbox/zsh config"
mkdir -p "$sandbox/bin" "$HOME/.local/bin"
mkdir -p "$ZDOTDIR"
printf 'export KEEP_ME=1\n' >"$ZDOTDIR/.zshrc"
export PATH=$sandbox/bin:$PATH
# mock network
cat >"$sandbox/bin/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
url=$2
printf '%s\n' "$url" >>"$TABS_TEST_LOG"
case $url in
    https://raw.githubusercontent.com/sueszli/tmux-tabs/master/tmux-tabs/tmux-tabs.sh)
        cp "$TABS_TEST_REPO/tmux-tabs/tmux-tabs.sh" "$4"
        [ "${TABS_TEST_FAIL_DOWNLOAD:-0}" = 0 ] || printf '# new\n' >>"$4"
        ;;
    https://raw.githubusercontent.com/sueszli/tmux-tabs/master/tmux-tabs/slurm.sh)
        [ "${TABS_TEST_FAIL_DOWNLOAD:-0}" = 0 ] || exit 1
        cp "$TABS_TEST_REPO/tmux-tabs/slurm.sh" "$4"
        ;;
    *) exit 1 ;;
esac
MOCK
printf '#!/usr/bin/env bash\nexit 0\n' >"$sandbox/bin/tmux"
chmod +x "$sandbox/bin/"*
printf '#!/usr/bin/env bash\nexit 99\n' >"$HOME/.local/bin/codex"
chmod +x "$HOME/.local/bin/codex"

# every install sets up all three harnesses
bash "$repo/tmux-tabs/install.sh"
cmp "$ZDOTDIR/.zshrc.before-tabs" <(printf 'export KEEP_ME=1\n')
grep -q '^alias codex=' "$ZDOTDIR/.zshrc"
cmp "$HOME/.local/bin/codex" <(printf '#!/usr/bin/env bash\nexit 99\n')
cp "$ZDOTDIR/.zshrc" "$sandbox/zshrc"
for file in "$CLAUDE_CONFIG_DIR/CLAUDE.md" "$CODEX_HOME/AGENTS.md" "$PI_CODING_AGENT_DIR/AGENTS.md"; do
    grep -q 'An explicit request IS authorization' "$file"
done
[ -x "$HOME/.local/bin/tabs" ]
[ -f "$HOME/.local/share/tmux-tabs/slurm.sh" ]
cmp "$TABS_TEST_LOG" <(printf 'https://raw.githubusercontent.com/sueszli/tmux-tabs/master/tmux-tabs/tmux-tabs.sh\nhttps://raw.githubusercontent.com/sueszli/tmux-tabs/master/tmux-tabs/slurm.sh\n')

# updates refresh rules and preserve other instructions
printf '<!-- BEGIN TMUX-TABS SHARED RULES -->\nStale rules\n<!-- END TMUX-TABS SHARED RULES -->\nKeep Codex instructions\n' >"$CODEX_HOME/AGENTS.md"
bash "$repo/tmux-tabs/install.sh"
cmp "$sandbox/zshrc" "$ZDOTDIR/.zshrc"
grep -q 'Keep Codex instructions' "$CODEX_HOME/AGENTS.md"
grep -q 'An explicit request IS authorization' "$CODEX_HOME/AGENTS.md"
if grep -q 'Stale rules' "$CODEX_HOME/AGENTS.md"; then exit 1; fi
cp "$CODEX_HOME/AGENTS.md" "$sandbox/updated"
bash "$repo/tmux-tabs/install.sh"
cmp "$sandbox/updated" "$CODEX_HOME/AGENTS.md"
# failed downloads leave installed files intact
cp "$HOME/.local/bin/tabs" "$sandbox/tabs"
cp "$HOME/.local/share/tmux-tabs/slurm.sh" "$sandbox/slurm"
if TABS_TEST_FAIL_DOWNLOAD=1 bash "$repo/tmux-tabs/install.sh" 2>/dev/null; then exit 1; fi
cmp "$sandbox/tabs" "$HOME/.local/bin/tabs"
cmp "$sandbox/slurm" "$HOME/.local/share/tmux-tabs/slurm.sh"
cmp "$sandbox/updated" "$CODEX_HOME/AGENTS.md"
[ -z "$(find "$HOME/.local/bin" -name 'tabs.*')" ]
[ -z "$(find "$HOME/.local/share/tmux-tabs" -name 'slurm.*' ! -name slurm.sh)" ]
SHELL=/bin/bash bash "$repo/tmux-tabs/install.sh"
grep -q '^alias codex=' "$HOME/.profile"
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\n[ "${1:-}" = --no-daemon ]\n' >"$sandbox/bin/codex"
chmod +x "$sandbox/bin/codex"
TMUX=/tmp/tabs,1,0 TMUX_PANE=%1 bash -ic codex 2>/dev/null
TMUX=/tmp/tabs,1,0 TMUX_PANE=%1 bash --rcfile "$HOME/.profile" -ic codex 2>/dev/null
if command -v zsh >/dev/null; then
    TMUX=/tmp/tabs,1,0 TMUX_PANE=%1 zsh -ic codex 2>/dev/null
fi
printf 'installer guardrails tests passed\n'
