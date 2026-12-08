#!/usr/bin/env bash

#
# hook installation
#

TABS_CLAUDE_EVENTS='[
    ["SessionStart", "startup|resume", "SessionStart"],
    ["UserPromptSubmit", null, "UserPromptSubmit"],
    ["PermissionRequest", null, "PermissionRequest"],
    ["Notification", "^(permission_prompt|idle_prompt)$", "PermissionRequest"],
    ["PreToolUse", "^AskUserQuestion$", "PreQuestion"],
    ["Elicitation", null, "PreQuestion"],
    ["ElicitationResult", null, "PostQuestion"],
    ["PostToolUse", null, "PostToolUse"],
    ["PostToolUseFailure", null, "PostToolUseFailure"],
    ["Stop", null, "Stop"],
    ["StopFailure", null, "StopFailure"],
    ["SessionEnd", null, "SessionEnd"]
]'

# shellcheck disable=SC2016
TABS_PI_EXTENSION='
export default function (pi) {
    if (!/^[^,]*\/tabs(?:,|$)/.test(process.env.TMUX ?? "") || !process.env.TMUX_PANE) return;
    const ignore = () => {};
    // settled excludes pending retries and queued follow-ups
    for (const [event, state] of [
        ["session_start", "SessionStart"], ["agent_start", "UserPromptSubmit"],
        ["agent_settled", "Stop"], ["session_shutdown", "SessionEnd"]
    ]) pi.on(event, (_, ctx) => ctx.mode === "tui"
        ? pi.exec("bash", ["-c", '\''source "$1"; tabs_agent_hook pi "$2"'\'',
            "tmux-tabs", hook, state], { timeout: 3000 }).catch(ignore)
        : undefined);
}'

tabs_finish_hook_file() {
    # preserve backups and avoid replacing unchanged hook files
    local staged=$1 path=$2
    if [ -f "$path" ] && cmp -s "$staged" "$path"; then
        rm "$staged"
        return 0
    fi
    if [ -f "$path" ] && [ ! -e "${path}.before-tabs" ]; then
        cp -p "$path" "${path}.before-tabs"
    fi
    mv "$staged" "$path"
}

tabs_install_json_hooks() {
    # merge agent hooks into json settings while preserving existing hooks
    local path=$1 agent=$2 events=$3 prefix=$4 old=$5 staged original
    mkdir -p "${path%/*}"
    staged=$(mktemp "${path}.XXXXXX") || return 1
    if [ -f "$path" ]; then
        original=$(<"$path")
        cp -p "$path" "$staged" || return 1
    else
        original='{}'
    fi
    if ! jq --arg agent "$agent" --arg prefix "$prefix" --arg old "$old" --argjson events "$events" 'if type != "object" then error("settings must be a JSON object") else . end | .hooks //= {} | if (.hooks | type) != "object" then error("hooks must be a JSON object") else . end | reduce $events[] as $event (.; .hooks[$event[0]] //= [] | if (.hooks[$event[0]] | type) != "array" then error("hook event must be a JSON array") else . end | .hooks[$event[0]] |= map(.hooks |= map(select((.command // "") as $command | (($command | gsub("\\\\"; "") | contains($old)) and ($command | endswith(" " + $agent + " " + $event[2]))) | not)) | select(.hooks | length > 0)) | ($prefix + " " + $agent + " " + $event[2] + "\u0027") as $command | if ([.hooks[$event[0]][]? | .hooks[]? | select(.command == $command)] | length) > 0 then . else .hooks[$event[0]] += [({hooks: [{type: "command", command: $command, timeout: 3}]} + (if $event[1] == null then {} else {matcher: $event[1]} end))] end)' <<<"$original" >"$staged"; then
        rm "$staged"
        return 1
    fi
    tabs_finish_hook_file "$staged" "$path" "$agent"
}

tabs_install_pi_hooks() {
    # pi discovers javascript extensions in its agent directory
    local self=$1 path staged
    path=${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}
    # match literal tildes from the environment, then expand them ourselves
    # shellcheck disable=SC2088
    case $path in
        \~) path=$HOME ;;
        \~/*) path=$HOME/${path#\~/} ;;
    esac
    path=$path/extensions/tmux-tabs.js
    mkdir -p "${path%/*}"
    staged=$(mktemp "${path}.XXXXXX") || return 1
    if [ -f "$path" ]; then
        cp -p "$path" "$staged" || {
            rm "$staged"
            return 1
        }
    fi
    {
        printf 'const hook = %s;\n' "$(jq -n --arg path "$self" '$path')"
        printf '%s\n' "$TABS_PI_EXTENSION"
    } >"$staged"
    tabs_finish_hook_file "$staged" "$path" pi
}

tabs_install_hooks() (
    # configure user hooks for claude code, codex cli and pi
    set -euo pipefail
    command -v jq >/dev/null || {
        printf 'jq required\n' >&2
        exit 1
    }
    local self quoted old prefix codex_events config json event staged
    self=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")
    printf -v quoted '%q' "$self"
    old=${self}-agent-hook
    prefix="BASH_ENV=$quoted bash -c 'tabs_agent_hook"
    local codex_event_names=(SessionStart UserPromptSubmit PermissionRequest PostToolUse Stop Interrupt SessionEnd)
    codex_events=$(jq -n --args '$ARGS.positional | map([., (if . == "SessionStart" then "startup|resume" else null end), .])' "${codex_event_names[@]}")

    json=$HOME/.claude/settings.json
    tabs_install_json_hooks "$json" claude "$TABS_CLAUDE_EVENTS" "$prefix" "$old"

    config=$HOME/.codex/config.toml
    json=$HOME/.codex/hooks.json
    if [ -f "$config" ] && grep -Eq '^[[:space:]]*\[\[?hooks([.][A-Z]|\])' "$config"; then
        if ! grep -Fq 'tabs_agent_hook codex SessionStart' "$config" || grep -Eq '^# [[:upper:]]+ tabs-agent-status$' "$config"; then
            [ -e "${config}.before-tabs" ] || cp -p "$config" "${config}.before-tabs"
            staged=$(mktemp "${config}.XXXXXX")
            cp -p "$config" "$staged"
            if grep -Eqi '^# begin tabs-agent-status$' "$config"; then
                sed '/^# [Bb][Ee][Gg][Ii][Nn] tabs-agent-status$/,/^# [Ee][Nn][Dd] tabs-agent-status$/d' "$config" >"$staged"
            fi
            {
                printf '\n# begin tabs-agent-status\n'
                for event in "${codex_event_names[@]}"; do
                    printf '[[hooks.%s]]\n' "$event"
                    [ "$event" != SessionStart ] || printf 'matcher = "startup|resume"\n'
                    printf 'hooks = [{ type = "command", command = %s, timeout = 3 }]\n\n' "$(jq -n --arg command "$prefix codex $event'" '$command')"
                done
                printf '# end tabs-agent-status\n'
            } >>"$staged"
            mv "$staged" "$config"
        fi
        # migrate old tabs hooks stored beside inline codex hooks
        if [ -f "$json" ] && jq -e --arg old "$old" 'any(.hooks[][]?.hooks[]?; (.command // "") as $command | ($command | gsub("\\\\"; "") | contains($old)) and ($command | contains(" codex ")))' "$json" >/dev/null; then
            staged=$(mktemp "${json}.XXXXXX")
            cp -p "$json" "$staged"
            jq --arg old "$old" '.hooks |= with_entries(.value |= map(.hooks |= map(select((.command // "") as $command | (($command | gsub("\\\\"; "") | contains($old)) and ($command | contains(" codex "))) | not)) | select(.hooks | length > 0)))' "$json" >"$staged"
            if jq -e 'keys == ["hooks"] and ([.hooks[][]?] | length) == 0' "$staged" >/dev/null; then
                rm "$staged" "$json"
            else
                mv "$staged" "$json"
            fi
        fi
    else
        tabs_install_json_hooks "$json" codex "$codex_events" "$prefix" "$old"
    fi

    tabs_install_pi_hooks "$self"
)

#
# agent status
#

tabs_agent_hook() {
    local agent=${1:-} event=${2:-} tmux=${TMUX:-} state
    if [[ ${tmux%%,*} != */tabs || -z ${TMUX_PANE:-} ]]; then
        printf '{}\n'
        return 0
    fi

    case $agent in claude | codex | pi) ;; *) return 1 ;; esac
    case $event in
        SessionEnd) state='' ;;
        SessionStart) state=idle ;;
        Stop | StopFailure | Interrupt | PermissionRequest | PreQuestion) state=feedback ;;
        UserPromptSubmit | PostToolUse | PostToolUseFailure | PostQuestion) state=working ;;
        *) return 1 ;;
    esac
    [ "$(tmux -L tabs display-message -p -t "$TMUX_PANE" '#{pane_id}' 2>/dev/null)" = "$TMUX_PANE" ] || return 1

    if [ -z "$state" ]; then
        tmux -L tabs set-option -p -u -t "$TMUX_PANE" @tabs_agent >/dev/null 2>&1
        tmux -L tabs set-option -p -u -t "$TMUX_PANE" @tabs_state >/dev/null 2>&1
    else
        tmux -L tabs set-option -p -t "$TMUX_PANE" @tabs_agent "$agent" >/dev/null 2>&1
        tmux -L tabs set-option -p -t "$TMUX_PANE" @tabs_state "$state" >/dev/null 2>&1
    fi
    tmux -L tabs refresh-client >/dev/null 2>&1 || true
    # codex stop requires json and claude code accepts the same empty response
    printf '{}\n'
}

#
# tab display
#

resize() (
    # resync terminal size after ssh misses a resize
    tty=$1
    [ -w "$tty" ] || exit 1

    # serialize terminal size queries
    lock=${TMPDIR:-/tmp}/tabs-resize-$(id -u).lock
    mkdir "$lock" 2>/dev/null || exit 0
    trap 'rmdir "$lock" 2>/dev/null' EXIT INT TERM

    # the popup has focus, so the terminal reply arrives on its tty
    exec </dev/tty
    saved=$(stty -g) || exit 1
    stty raw -echo
    printf '\033[18t' >"$tty"
    IFS= read -r -d t -t 1.0 reply
    stty "$saved"

    rows=${reply#*'[8;'}
    rows=${rows%%;*}
    cols=${reply##*;}
    case $rows$cols in *[!0-9]* | '') exit 1 ;; esac

    stty -F "$tty" columns "$cols" rows "$rows" 2>/dev/null || stty -f "$tty" columns "$cols" rows "$rows" 2>/dev/null || exit 1
    exit 0
)

#
# server config
#

TABS_TMUX_CONFIG='set -g prefix None
set -g base-index 1
set -g renumber-windows on
setw -g automatic-rename on
set -g allow-passthrough on

# tab bar
set -g status-position top
set -g status-interval 1
set -g status-style '\''bg=colour236,fg=colour245'\''
set -g window-status-current-style '\''bg=colour250,fg=colour236,bold'\''
set -g status-left '\'''\''
set -g status-right '\'' ^T shell  ^W close  ^← ^→ switch '\''
set -g window-status-format '\''#{?#{P:#{?#{==:#{@tabs_state},feedback},1,}},#[none#,bg=colour34#,fg=colour232],} #{?#{&&:#{==:#{@tabs_state},working},#{m:*[13579],%S}}, ,•} #{?@tabs_agent,#{@tabs_agent},#{pane_current_command}} '\''
set -g window-status-current-format '\''#{?#{P:#{?#{==:#{@tabs_state},feedback},1,}},#[bg=colour34#,fg=colour232],} #{?#{&&:#{==:#{@tabs_state},working},#{m:*[13579],%S}}, ,•} #{?@tabs_agent,#{@tabs_agent},#{pane_current_command}} '\''

# tab keys
bind -n C-t new-window -c '\''#{pane_current_path}'\''
bind -n C-n new-window -c '\''#{pane_current_path}'\''
bind -n C-w kill-window
bind -n C-Right next-window
bind -n C-Left previous-window
bind -n C-f next-window
bind -n C-b previous-window

# redraw after opening or switching tabs
set-hook -g after-select-window "run-shell -b \"BASH_ENV=@TABS_SELF@ bash -c '\''render #{pane_id} #{client_tty}'\''\""
set-hook -g after-new-window "run-shell -b \"BASH_ENV=@TABS_SELF@ bash -c '\''render #{pane_id} #{client_tty}'\''\""'

tmux_config() {
    local self
    self=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")
    printf '%s\n' "${TABS_TMUX_CONFIG//@TABS_SELF@/$self}"
}

render() {
    # reload config, correct shell size and redraw tab labels
    local pane=$1 tty=${2:-} pane_cmd file

    file=$(mktemp "${TMPDIR:-/tmp}/tabs-conf.XXXXXX") || return 1
    tmux_config >"$file"
    tmux -L tabs source-file "$file" || {
        rm -f "$file"
        return 1
    }
    rm -f "$file"

    # query terminal size only from a shell, in a popup so nothing is typed into the pane
    pane_cmd=$(tmux -L tabs display-message -p -t "$pane" '#{pane_current_command}') || return 0
    case $pane_cmd in
        *sh) [ -z "$tty" ] || tmux -L tabs display-popup -c "$tty" -B -w 1 -h 1 -x 0 -y 0 -E \
            "BASH_ENV=$(printf %q "${BASH_SOURCE[0]}") bash -c 'resize \"\$1\"' resize $(printf %q "$tty")" ;;
    esac

    tmux -L tabs refresh-client
}

#
# shared agent rules
#

tabs_sync_rules() {
    local module="${HOME:?}/.local/share/tmux-tabs/guardrails.sh"
    [ -f "$module" ] || {
        printf 'Reinstall tabs to install its guardrails module\n' >&2
        return 1
    }
    bash "$module" "$@"
}

#
# entry point
#

# tmux callbacks source the functions from this file
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    if [ "${0##*/}" != codex ]; then
        if [ "${1:-}" = sync-rules ]; then
            shift
            tabs_sync_rules "$@"
            exit $?
        fi
        slurm=$HOME/.local/share/tmux-tabs/slurm.sh
        if command -v sbatch >/dev/null && [ -f "$slurm" ]; then
            # shellcheck source=slurm.sh
            . "$slurm"
            tabs_slurm
        fi
        exec tmux -L tabs -f <(tmux_config) new-session -A -s tabs
    fi
    real=''
    while IFS= read -r candidate; do
        if [ ! "$candidate" -ef "$0" ]; then
            real=$candidate
            break
        fi
    done < <(type -a -p codex)
    [ -n "$real" ] || {
        printf 'codex not found\n' >&2
        exit 127
    }
    for arg in "$@"; do
        case $arg in
            --) break ;;
            --no-daemon | --remote | --remote=*) exec "$real" "$@" ;;
        esac
    done
    case ${1:-} in
        agents | exec | e | review | login | logout | mcp | plugin | app-server | remote-control | app | completion | update | doctor | sandbox | debug | apply | cloud | queue | archive | delete | unarchive | migrate-rollouts)
            exec "$real" "$@"
            ;;
    esac
    if [[ ${TMUX:-} == */tabs,* && -n ${TMUX_PANE:-} ]]; then
        exec "$real" --no-daemon "$@"
    fi
    exec "$real" "$@"
fi
