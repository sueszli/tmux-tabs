#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT
export HOME=$sandbox/home TMPDIR=$sandbox PI_CODING_AGENT_DIR=$sandbox/home/.pi/agent
export TMUX=/tmp/test/tabs,123,0 TMUX_PANE=%7 TMUX_CALLS=$sandbox/tmux-calls TMUX_STATES=idle
export SSH_CALLS=$sandbox/ssh-calls TABS_TEST_CONFIG=$sandbox/tmux-config
unset BASH_ENV TMUX_PANE_VALID TABS_HOSTS TABS_HOP SLURM_JOB_ID
mkdir -p "$HOME" "$sandbox/bin"
: >"$TMUX_CALLS"
: >"$SSH_CALLS"
cat >"$sandbox/bin/tmux" <<'MOCK'
#!/usr/bin/env bash
# a path-level stub also catches tmux calls made from subshells
set -euo pipefail
printf '%s\n' "$*" >>"$TMUX_CALLS"
[ "${1:-}" != -L ] || shift 2
case ${1:-} in
    display-message)
        [ "${TMUX_PANE_VALID:-1}" != 0 ] || exit 0
        case ${!#} in
            '#{pane_id}') printf '%s\n' "$TMUX_PANE" ;;
            *) printf '@1\n' ;;
        esac
        ;;
    list-windows) printf '@1\n' ;;
    list-panes) printf '%s\n' "$TMUX_STATES" ;;
    set-option | refresh-client) ;;
    has-session) exit "${TMUX_HAS_SESSION:-1}" ;;
    -f) cat "$2" >"$TABS_TEST_CONFIG" ;;
    *)
        printf 'unexpected tmux command: %s\n' "$*" >&2
        exit 1
        ;;
esac
MOCK
chmod +x "$sandbox/bin/tmux"
export PATH=$sandbox/bin:$PATH

# sourcing has no tmux or installation side effects
out=$(bash -c 'source "$1"' bash "$repo/tmux-tabs.sh" 2>&1)
[ -z "$out" ]
[ ! -s "$TMUX_CALLS" ]
[ ! -d "$HOME/.claude" ]

source "$repo/tmux-tabs.sh"
install_json_hooks() {
    tabs_install_json_hooks "$HOME/settings.json" claude \
        '[["SessionStart","startup|resume","SessionStart"],["Stop",null,"Stop"]]' \
        "BASH_ENV=/test/tabs bash -c 'tabs_agent_hook" /old/tabs-agent-hook
}

# codex shim disables the daemon in tabs and preserves the pane environment
mkdir -p "$HOME/.local/bin"
ln -s "$repo/tmux-tabs.sh" "$HOME/.local/bin/codex"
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
PI_CODING_AGENT_DIR='~/custom-agent' tabs_install_pi_hooks "$repo/tmux-tabs.sh"
[ -f "$HOME/custom-agent/extensions/tmux-tabs.js" ]

# pi extension installation backs up an existing extension and is idempotent
printf '// original\n' >"$PI_CODING_AGENT_DIR/extensions/tmux-tabs.js"
tabs_install_pi_hooks "$repo/tmux-tabs.sh"
grep -Fxq '// original' "$PI_CODING_AGENT_DIR/extensions/tmux-tabs.js.before-tabs"
out=$(tabs_install_pi_hooks "$repo/tmux-tabs.sh" 2>&1)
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

# feedback from any pane highlights its window
for agent in claude codex pi; do
    : >"$TMUX_CALLS"
    TMUX_STATES=$'working\nfeedback\nidle' tabs_agent_hook "$agent" Stop >/dev/null
    grep -Fxq -- "-L tabs set-option -p -t %7 @tabs_agent $agent" "$TMUX_CALLS"
    grep -Fxq -- '-L tabs set-option -p -t %7 @tabs_state feedback' "$TMUX_CALLS"
    grep -Fxq -- '-L tabs set-option -w -t @1 window-status-style bg=colour34,fg=colour232' "$TMUX_CALLS"
    grep -Fxq -- '-L tabs set-option -w -t @1 window-status-current-style bg=colour34,fg=colour232,bold' "$TMUX_CALLS"
done

# windows without feedback clear local styles
: >"$TMUX_CALLS"
tabs_agent_hook claude UserPromptSubmit >/dev/null
grep -Fxq -- '-L tabs set-option -wu -t @1 window-status-current-style' "$TMUX_CALLS"

# refresh restores base styles and enumerates all windows
: >"$TMUX_CALLS"
out=$(tabs_agent_hook refresh 2>&1)
[ "$out" = '{}' ]
grep -Fxq -- '-L tabs set-option -g status-style bg=colour236,fg=colour245' "$TMUX_CALLS"
grep -Fxq -- '-L tabs list-windows -a -F #{window_id}' "$TMUX_CALLS"

# hosts come from $TABS_HOSTS or the hosts file, split on whitespace and commas, without comments
[ "$(TABS_HOSTS='a.test,b.test  c.test' tabs_hosts)" = $'a.test\nb.test\nc.test' ]
[ "$(TABS_HOSTS='*' tabs_hosts)" = '*' ]
[ -z "$(tabs_hosts)" ]
mkdir -p "$HOME/.config/tabs"
printf 'a.test, b.test # old\n# c.test\nd.test\r\n' >"$HOME/.config/tabs/hosts"
[ "$(tabs_hosts)" = $'a.test\nb.test\nd.test' ]
[ -z "$(TABS_HOSTS='' tabs_hosts)" ]
rm "$HOME/.config/tabs/hosts"

# the entry point runs with stubs and basic tools only
mkdir -p "$sandbox/sys"
for tool in bash cat dirname basename mktemp mkdir rm sleep hostname id; do
    ln -s "$(type -P "$tool")" "$sandbox/sys/$tool"
done
cat >"$sandbox/bin/ssh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SSH_CALLS"
[ "$1" != -t ] || exit 0
while [ "$1" != -- ]; do shift; done
case " ${SSH_LIVE:-} " in *" $2 "*) printf 'banner\nlive\n' && exit 0 ;; esac
for pair in ${SSH_SPEED:-}; do
    [ "${pair%=*}" != "$2" ] || {
        printf 'banner\n%s\n' "${pair#*=}"
        exit 0
    }
done
exit 1
MOCK
cat >"$sandbox/bin/loginctl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "${TABS_TEST_LINGER:-no}"
MOCK
cat >"$sandbox/bin/systemd-run" <<'MOCK'
#!/usr/bin/env bash
[ "${!#}" != true ] || exit "${TABS_TEST_SCOPE:-0}"
printf 'systemd-run %s\n' "$*" >>"$TMUX_CALLS"
shift 3
exec "$@"
MOCK
chmod +x "$sandbox/bin/ssh" "$sandbox/bin/loginctl" "$sandbox/bin/systemd-run"
run_tabs() {
    : >"$TMUX_CALLS"
    : >"$SSH_CALLS"
    rm -f "$TABS_TEST_CONFIG"
    PATH=$sandbox/bin:$sandbox/sys "$repo/tmux-tabs.sh" 2>"$sandbox/stderr"
}
local_start() {
    [[ $(tail -n 1 "$TMUX_CALLS") == '-L tabs -f /dev/fd/'*' new-session -A -s tabs' ]]
    if grep -q -- '^-t ' "$SSH_CALLS"; then exit 1; fi
}
no_scope() {
    if grep -q systemd-run "$TMUX_CALLS"; then exit 1; fi
}

# without a host list tabs runs the same tmux command and config, without ssh
self=$repo/tmux-tabs.sh
run_tabs
local_start
no_scope
[ ! -s "$SSH_CALLS" ]
cmp "$TABS_TEST_CONFIG" <(printf '%s\n' "${TABS_TMUX_CONFIG//@TABS_SELF@/$self}")

# a live server on a listed host wins over a faster host and is reattached through a login shell
TABS_HOSTS='a.test b.test' SSH_LIVE=b.test SSH_SPEED='a.test=0.100' run_tabs
grep -q -- '^-nT -o BatchMode=yes -o ConnectTimeout=5 -- a.test bash -lc .*has-session' "$SSH_CALLS"
[[ $(tail -n 1 "$SSH_CALLS") == '-t -- b.test bash -lc '*'TABS_HOP=0'*'tmux-tabs.sh' ]]
grep -Fxq 'tabs: reconnecting on b.test' "$sandbox/stderr"

# without a live server tabs starts on the fastest host and skips hosts that fail
TABS_HOSTS='a.test b.test c.test' SSH_SPEED='a.test=1.300 b.test=0,900' run_tabs
[[ $(tail -n 1 "$SSH_CALLS") == '-t -- b.test '* ]]
grep -Fxq 'tabs: starting on b.test' "$sandbox/stderr"
[ "$(grep -c -- '^-nT' "$SSH_CALLS")" = 3 ]

# tabs starts locally when no host answers, this host is fastest, TABS_HOP=0 or a local server exists
host=$(hostname -s)
TABS_HOSTS='a.test b.test' run_tabs
local_start
TABS_HOSTS="a.test $host.test" SSH_SPEED="a.test=0.300 $host.test=0.100" run_tabs
local_start
TABS_HOSTS=a.test TABS_HOP=0 SSH_LIVE=a.test run_tabs
local_start
[ ! -s "$SSH_CALLS" ]
TABS_HOSTS=a.test TMUX_HAS_SESSION=0 SSH_LIVE=a.test run_tabs
local_start
[ ! -s "$SSH_CALLS" ]

# a new server starts in a user scope only with lingering and outside a slurm job
TABS_TEST_LINGER=yes run_tabs
grep -q '^systemd-run --scope --user --quiet tmux -L tabs -f /dev/fd/[0-9]* new-session -A -s tabs$' "$TMUX_CALLS"
TABS_TEST_LINGER=yes SLURM_JOB_ID=1 run_tabs
no_scope
TABS_TEST_LINGER=yes TMUX_HAS_SESSION=0 run_tabs
no_scope
TABS_TEST_LINGER=yes TABS_TEST_SCOPE=1 run_tabs
no_scope
local_start

printf 'tabs tests passed\n'
