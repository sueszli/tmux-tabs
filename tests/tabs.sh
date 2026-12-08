#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
real_tmux=$(command -v tmux || true)
server="tabs-test-$$"
sandbox=$(mktemp -d)
trap '[ -z "$real_tmux" ] || "$real_tmux" -L "$server" kill-server 2>/dev/null || true; rm -rf "$sandbox"' EXIT
export HOME=$sandbox/home TMPDIR=$sandbox PI_CODING_AGENT_DIR=$sandbox/home/.pi/agent
export TMUX=/tmp/test/tabs,123,0 TMUX_PANE=%7 TMUX_CALLS=$sandbox/tmux-calls
unset BASH_ENV TMUX_PANE_VALID
mkdir -p "$HOME" "$sandbox/bin"
: >"$TMUX_CALLS"
cat >"$sandbox/bin/tmux" <<'MOCK'
#!/usr/bin/env bash
# a path-level stub also catches tmux calls made from subshells
set -euo pipefail
printf '%s\n' "$*" >>"$TMUX_CALLS"
[ "${1:-}" != -L ] || shift 2
case ${1:-} in
    display-message)
        [ "${TMUX_PANE_VALID:-1}" != 0 ] || exit 0
        printf '%s\n' "$TMUX_PANE"
        ;;
    set-option | refresh-client) ;;
    *)
        printf 'unexpected tmux command: %s\n' "$*" >&2
        exit 1
        ;;
esac
MOCK
chmod +x "$sandbox/bin/tmux"
export PATH=$sandbox/bin:$PATH

# sourcing has no tmux or installation side effects
out=$(bash -c 'source "$1"' bash "$repo/tmux-tabs/tmux-tabs.sh" 2>&1)
[ -z "$out" ]
[ ! -s "$TMUX_CALLS" ]
[ ! -d "$HOME/.claude" ]

source "$repo/tmux-tabs/tmux-tabs.sh"
install_json_hooks() {
    tabs_install_json_hooks "$HOME/settings.json" claude \
        '[["SessionStart","startup|resume","SessionStart"],["Stop",null,"Stop"]]' \
        "BASH_ENV=/test/tabs bash -c 'tabs_agent_hook" /old/tabs-agent-hook
}

# codex shim disables the daemon in tabs and preserves the pane environment
mkdir -p "$HOME/.local/bin"
ln -s "$repo/tmux-tabs/tmux-tabs.sh" "$HOME/.local/bin/codex"
cat >"$sandbox/bin/codex" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$TMUX_PANE" "$@"
MOCK
chmod +x "$sandbox/bin/codex"
for pane in %7 %8; do
    out=$(TMUX_PANE=$pane "$HOME/.local/bin/codex" 'hello world' 2>&1)
    [ "$out" = "$pane"$'\n--no-daemon\nhello world' ]
done
out=$(TMUX=/tmp/other,123,0 "$HOME/.local/bin/codex" 'hello world' 2>&1)
[ "$out" = $'%7\nhello world' ]

# invalid json and hook structures leave the original untouched
for invalid in '{broken' '[]' '{"hooks":[]}' '{"hooks":{"Stop":{}}}'; do
    printf '%s\n' "$invalid" >"$HOME/settings.json"
    cp "$HOME/settings.json" "$sandbox/original"
    if install_json_hooks 2>/dev/null; then exit 1; fi
    cmp "$sandbox/original" "$HOME/settings.json"
    [ ! -e "$HOME/settings.json.before-tabs" ]
    files=$(find "$HOME" -type f)
    [ "$files" = "$HOME/settings.json" ]
done

# json hooks preserve settings and unrelated hooks, back up original, and are idempotent
printf '%s\n' '{"theme":"dark","hooks":{"Stop":[{"hooks":[{"type":"command","command":"true"}]}]}}' >"$HOME/settings.json"
cp "$HOME/settings.json" "$sandbox/original"
install_json_hooks
jq -e '.theme == "dark" and .hooks.Stop[0].hooks[0].command == "true" and (.hooks.Stop | length) == 2 and .hooks.SessionStart[0].matcher == "startup|resume"' "$HOME/settings.json" >/dev/null
cmp "$sandbox/original" "$HOME/settings.json.before-tabs"
cp "$HOME/settings.json" "$sandbox/installed"
out=$(install_json_hooks 2>&1)
[ -z "$out" ]
cmp "$sandbox/installed" "$HOME/settings.json"

# legacy hooks are replaced while unrelated commands remain and backups stay intact
printf '%s\n' '{"hooks":{"Stop":[{"hooks":[{"command":"/old/tabs-agent-hook claude Stop"},{"command":"true"}]}]}}' >"$HOME/settings.json"
install_json_hooks
jq -e '[.hooks.Stop[].hooks[].command] | length == 2 and index("true") != null and index("/old/tabs-agent-hook claude Stop") == null' "$HOME/settings.json" >/dev/null
cmp "$sandbox/original" "$HOME/settings.json.before-tabs"

# settings without a hooks key keep existing keys on install
printf '{"theme":"dark"}\n' >"$HOME/settings.json"
install_json_hooks
jq -e '.theme == "dark" and (.hooks.Stop | length) == 1' "$HOME/settings.json" >/dev/null
cmp "$sandbox/original" "$HOME/settings.json.before-tabs"

# full installation creates claude, codex, and pi hooks and is idempotent
: >"$TMUX_CALLS"
tabs_install_hooks
jq -e '.hooks.SessionStart[0].hooks[0].command | contains("tabs_agent_hook claude SessionStart")' "$HOME/.claude/settings.json" >/dev/null
jq -e '.hooks.Stop[0].hooks[0].command | contains("tabs_agent_hook codex Stop")' "$HOME/.codex/hooks.json" >/dev/null
grep -Fq '["agent_settled", "Stop"]' "$PI_CODING_AGENT_DIR/extensions/tmux-tabs.js"
[ ! -s "$TMUX_CALLS" ]
out=$(tabs_install_hooks 2>&1)
[ -z "$out" ]

# pi extension paths expand a literal tilde from the environment
# shellcheck disable=SC2088
PI_CODING_AGENT_DIR='~/custom-agent' tabs_install_pi_hooks "$repo/tmux-tabs/tmux-tabs.sh"
[ -f "$HOME/custom-agent/extensions/tmux-tabs.js" ]

# pi extension installation backs up an existing extension and is idempotent
printf '// original\n' >"$PI_CODING_AGENT_DIR/extensions/tmux-tabs.js"
tabs_install_pi_hooks "$repo/tmux-tabs/tmux-tabs.sh"
grep -Fxq '// original' "$PI_CODING_AGENT_DIR/extensions/tmux-tabs.js.before-tabs"
out=$(tabs_install_pi_hooks "$repo/tmux-tabs/tmux-tabs.sh" 2>&1)
[ -z "$out" ]

# agent hooks do nothing outside the tabs server or without a pane
: >"$TMUX_CALLS"
out=$(TMUX=/tmp/test/default,123,0 tabs_agent_hook claude Stop 2>&1)
[ "$out" = '{}' ]
[ ! -s "$TMUX_CALLS" ]
out=$({
    unset TMUX_PANE
    tabs_agent_hook claude Stop
} 2>&1)
[ "$out" = '{}' ]
[ ! -s "$TMUX_CALLS" ]
out=$({
    unset TMUX
    tabs_agent_hook claude Stop
} 2>&1)
[ "$out" = '{}' ]
[ ! -s "$TMUX_CALLS" ]

# unknown agents and events are rejected before calling tmux
: >"$TMUX_CALLS"
if tabs_agent_hook unknown Stop; then exit 1; fi
if tabs_agent_hook claude UnknownEvent; then exit 1; fi
[ ! -s "$TMUX_CALLS" ]

# stale panes fail without updating tmux options
: >"$TMUX_CALLS"
for agent in claude codex pi; do
    if out=$(TMUX_PANE_VALID=0 tabs_agent_hook "$agent" Stop 2>&1); then exit 1; fi
    [ -z "$out" ]
done
if grep -Fq 'set-option' "$TMUX_CALLS"; then exit 1; fi

# hook events map to pane agent and state options
while read -r agent event state; do
    : >"$TMUX_CALLS"
    out=$(tabs_agent_hook "$agent" "$event" </dev/null 2>&1)
    [ "$out" = '{}' ]
    if [ "$state" = unset ]; then
        grep -Fxq -- '-L tabs set-option -p -u -t %7 @tabs_agent' "$TMUX_CALLS"
        grep -Fxq -- '-L tabs set-option -p -u -t %7 @tabs_state' "$TMUX_CALLS"
    else
        grep -Fxq -- "-L tabs set-option -p -t %7 @tabs_agent $agent" "$TMUX_CALLS"
        grep -Fxq -- "-L tabs set-option -p -t %7 @tabs_state $state" "$TMUX_CALLS"
    fi
done <<'EOF'
pi SessionStart idle
codex UserPromptSubmit working
codex PostToolUse working
codex PostToolUseFailure working
codex PostQuestion working
claude Stop feedback
claude StopFailure feedback
claude Interrupt feedback
claude PermissionRequest feedback
claude PreQuestion feedback
pi SessionEnd unset
EOF

# agent hooks update only pane options and refresh the client
for agent in claude codex pi; do
    : >"$TMUX_CALLS"
    tabs_agent_hook "$agent" Stop >/dev/null
    grep -Fxq -- "-L tabs set-option -p -t %7 @tabs_agent $agent" "$TMUX_CALLS"
    grep -Fxq -- '-L tabs set-option -p -t %7 @tabs_state feedback' "$TMUX_CALLS"
    grep -Fxq -- '-L tabs refresh-client' "$TMUX_CALLS"
    if grep -Eq 'window-status|status-style' "$TMUX_CALLS"; then exit 1; fi
done

# generated tmux config uses native tab formats and tab_label is removed
if declare -F tab_label >/dev/null; then exit 1; fi
cfg=$(tmux_config)
grep -Fq 'set -g window-status-format ' <<<"$cfg"
grep -Fq 'set -g window-status-current-format ' <<<"$cfg"
if grep -Fq '#(' <<<"$cfg"; then exit 1; fi
if grep -Fq 'tab_label' <<<"$cfg"; then exit 1; fi

[ -n "$real_tmux" ]
tmux_config >"$sandbox/tmux.conf"
rt() { env -u TMUX -u TMUX_PANE "$real_tmux" -L "$server" "$@"; }
rt -f "$sandbox/tmux.conf" new-session -d sleep 60
p0=$(rt display-message -p '#{pane_id}')
cmd=$(rt display-message -p -t "$p0" '#{pane_current_command}')
[ -n "$cmd" ]
[ "$(rt display-message -p -t "$p0" '#{T:window-status-format}')" = " • $cmd " ]
[ "$(rt display-message -p -t "$p0" '#{T:window-status-current-format}')" = " • $cmd " ]
rt set-option -p -t "$p0" @tabs_agent claude
rt set-option -p -t "$p0" @tabs_state idle
[ "$(rt display-message -p -t "$p0" '#{T:window-status-format}')" = ' • claude ' ]
[ "$(rt display-message -p -t "$p0" '#{T:window-status-current-format}')" = ' • claude ' ]
p1=$(rt split-window -d -P -F '#{pane_id}' -t "$p0" sleep 60)
rt set-option -p -t "$p1" @tabs_state idle
[ "$(rt display-message -p -t "$p0" '#{T:window-status-format}')" = ' • claude ' ]
[ "$(rt display-message -p -t "$p0" '#{T:window-status-current-format}')" = ' • claude ' ]
rt set-option -p -t "$p1" @tabs_state feedback
[ "$(rt display-message -p -t "$p0" '#{T:window-status-format}')" = '#[none,bg=colour34,fg=colour232] • claude ' ]
[ "$(rt display-message -p -t "$p0" '#{T:window-status-current-format}')" = '#[bg=colour34,fg=colour232] • claude ' ]
rt set-option -p -t "$p1" @tabs_state idle
rt set-option -p -t "$p0" @tabs_state working
for opt in window-status-format window-status-current-format; do
    fmt=$(rt show-option -gv "$opt")
    grep -Fq '%S' <<<"$fmt"
    [ "$(rt display-message -p -t "$p0" "${fmt//%S/02}")" = ' • claude ' ]
    [ "$(rt display-message -p -t "$p0" "${fmt//%S/03}")" = '   claude ' ]
done

printf 'tabs tests passed\n'
