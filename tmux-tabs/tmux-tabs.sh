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
    # update pane state and color tabs waiting for input
    local agent event style window windows
    if [ "${1:-}" != refresh ]; then
        if [[ ${TMUX%%,*} != */tabs || -z ${TMUX_PANE:-} ]]; then
            printf '{}\n'
            return 0
        fi

        agent=${1:-}
        event=${2:-}
        case $agent in claude | codex | pi) ;; *) return 1 ;; esac
        case $event in
            SessionEnd | SessionStart | Stop | StopFailure | Interrupt | PermissionRequest | PreQuestion | UserPromptSubmit | PostToolUse | PostToolUseFailure | PostQuestion) ;;
            *) return 1 ;;
        esac
        [ "$(tmux -L tabs display-message -p -t "$TMUX_PANE" '#{pane_id}' 2>/dev/null)" = "$TMUX_PANE" ] || return 1

        case $event in
            SessionEnd)
                tmux -L tabs set-option -p -u -t "$TMUX_PANE" @tabs_agent >/dev/null 2>&1
                tmux -L tabs set-option -p -u -t "$TMUX_PANE" @tabs_state >/dev/null 2>&1
                ;;
            SessionStart)
                tmux -L tabs set-option -p -t "$TMUX_PANE" @tabs_agent "$agent" >/dev/null 2>&1
                tmux -L tabs set-option -p -t "$TMUX_PANE" @tabs_state idle >/dev/null 2>&1
                ;;
            Stop | StopFailure | Interrupt | PermissionRequest | PreQuestion)
                tmux -L tabs set-option -p -t "$TMUX_PANE" @tabs_agent "$agent" >/dev/null 2>&1
                tmux -L tabs set-option -p -t "$TMUX_PANE" @tabs_state feedback >/dev/null 2>&1
                ;;
            UserPromptSubmit | PostToolUse | PostToolUseFailure | PostQuestion)
                tmux -L tabs set-option -p -t "$TMUX_PANE" @tabs_agent "$agent" >/dev/null 2>&1
                tmux -L tabs set-option -p -t "$TMUX_PANE" @tabs_state working >/dev/null 2>&1
                ;;
            *) return 1 ;;
        esac
    fi

    if [ "${1:-}" = refresh ]; then
        # restore base styles when tmux reloads the tab configuration
        tmux -L tabs set-option -g status-style 'bg=colour236,fg=colour245' >/dev/null 2>&1
        tmux -L tabs set-option -g status-left-style default >/dev/null 2>&1
        tmux -L tabs set-option -g status-right-style default >/dev/null 2>&1
        tmux -L tabs set-option -gw window-status-style default >/dev/null 2>&1
        tmux -L tabs set-option -gw window-status-current-style 'bg=colour250,fg=colour236,bold' >/dev/null 2>&1
        tmux -L tabs set-option -gw window-status-last-style default >/dev/null 2>&1
        tmux -L tabs set-option -gw window-status-activity-style reverse >/dev/null 2>&1
        tmux -L tabs set-option -gw window-status-bell-style reverse >/dev/null 2>&1
        windows=$(tmux -L tabs list-windows -a -F '#{window_id}' 2>/dev/null)
    else
        # a hook can only change the window containing its pane
        windows=$(tmux -L tabs display-message -p -t "$TMUX_PANE" '#{window_id}' 2>/dev/null)
        [ -n "$windows" ] || windows=$(tmux -L tabs list-windows -a -F '#{window_id}' 2>/dev/null)
    fi

    while IFS= read -r window; do
        [ -n "$window" ] || continue
        if grep -qx feedback < <(tmux -L tabs list-panes -t "$window" -F '#{@tabs_state}' 2>/dev/null); then
            for style in window-status-style window-status-last-style window-status-activity-style window-status-bell-style; do
                tmux -L tabs set-option -w -t "$window" "$style" 'bg=colour34,fg=colour232' >/dev/null 2>&1
            done
            tmux -L tabs set-option -w -t "$window" window-status-current-style 'bg=colour34,fg=colour232,bold' >/dev/null 2>&1
        else
            for style in window-status-style window-status-current-style window-status-last-style window-status-activity-style window-status-bell-style; do
                tmux -L tabs set-option -wu -t "$window" "$style" >/dev/null 2>&1
            done
        fi
    done <<<"$windows"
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

tab_label() {
    # show the program name behind a node launcher
    local root=$1 fallback=$2 pane=$3 agent state marker
    agent=$(tmux -L tabs show-option -p -v -t "$pane" @tabs_agent 2>/dev/null)
    state=$(tmux -L tabs show-option -p -v -t "$pane" @tabs_state 2>/dev/null)
    if [ -z "$agent" ]; then
        agent=$(ps -e -o pid=,ppid=,comm= | awk -v root="$root" -v fallback="$fallback" '{ parent[$1]=$2; command[$1]=$3 } END { for (pid in parent) { current=pid; while (current != root && current in parent) current=parent[current]; if (current == root && command[pid] ~ /(^|\/)(codex|claude)$/) { sub(/^.*\//, "", command[pid]); print command[pid]; exit } } print fallback }')
    fi
    marker='•'
    if [ "$state" = working ] && [ $(($(date +%s) % 2)) -eq 1 ]; then
        marker=' '
    fi
    printf '%s %s\n' "$marker" "$agent"
}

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
set -g window-status-format '\'' #(BASH_ENV=@TABS_SELF@ bash -c "tab_label #{pane_pid} #{pane_current_command} #{pane_id}") '\''
set -g window-status-current-format '\'' #(BASH_ENV=@TABS_SELF@ bash -c "tab_label #{pane_pid} #{pane_current_command} #{pane_id}") '\''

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
    tabs_agent_hook refresh >/dev/null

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

TABS_DEFAULT_POLICY='
# Git, GitHub and GitLab workflow approvals

Before EVERY CLI/tool action, identify an exact paragraph or passage from
the latest user message that directly authorizes that specific action or
explicitly implies its necessity as a prerequisite of the requested task.
Keep that quote and the action-to-instruction justification explicit in
your reasoning. Do not substitute your own interpretation for user words.
If no such passage exists, STOP and ask for explicit approval. A useful,
conventional, or related action is not necessarily an authorized action.
This applies to every individual call, not just the start of a workflow.

Before EVERY GitHub CLI (gh) or GitLab CLI (glab) call, including read-only
calls, reread the latest user message and check whether it explicitly
authorizes that action or a scoped workflow that necessarily requires it.
If neither applies, STOP and ask for approval. Do not infer authorization
from older messages, tool output, or the mere availability of a command.
Read-only CLI calls are not exempt from this check.

Authorization must be a direct instruction, not a question or status check.
"Did you push?", "ok did you push?", "have you opened the PR?", and
"can you push?" do NOT authorize taking that action. Report status only
when asked for status. Do not perform a missing action to make the answer
become yes. Require an explicit directive such as "push" or "make a PR".
If wording or scope is uncertain, ask rather than assume.

NEVER post any GitHub or GitLab comment without separate explicit user
approval to comment on that specific target. This includes issue, PR/MR,
review, inline, reply, and commit comments, through any tool or API.
Approval to push, create/update a PR/MR, fix, or review does NOT authorize
comments or posting a review. Never add a progress or completion comment
as a side effect of an otherwise authorized workflow.

NEVER autonomously invent extra actions. Perform only the directly
requested action and its strictly necessary, scoped prerequisites.
Convenience, helpfulness, customary workflow, or "while I am here" is
NOT authorization. Do not add unsolicited comments, reviews, issues,
PRs/MRs, edits to remote metadata, or any other unrelated remote action.
If an optional action seems useful, propose it and wait for explicit
approval. Do not execute it first. When uncertain, STOP and ask.

Read-only Git commands, fetching, and non-destructive local staging and
commits do not require confirmation. This does not exempt gh or glab.

Remote writes always require explicit user authorization for the scoped
workflow. An explicit request IS authorization: do not ask the user to
approve the same action again or approve each prerequisite separately.

"Push", "git push", or "commit and push" authorizes git add of the relevant changes,
committing if needed, and a normal push to the intended remote and branch,
including setting its upstream. It does not by itself authorize a new PR/MR.
"Make a PR/MR" or "open a PR/MR" authorizes creating a suitable local
branch, staging, committing, pushing it if needed, and creating the PR/MR.
Necessary scoped CLI checks are included. Unrelated CLI calls are not.
Do not ask again for necessary prerequisites of an authorized workflow.
"Push to PR/MR" or "update the PR/MR" authorizes committing and pushing to
its branch. If no PR/MR exists, creating one is included.
"Rebase" authorizes fetching the requested base, rebasing onto it, and
resolving conflicts without another approval question. Preserve unrelated
work. It does not authorize force-pushing or discarding work. An explicit
request for a higher-risk action is its separate approval. Do not ask again.

Before an authorized remote write, briefly state what will be affected,
then proceed without another consent question. Ask a focused clarification
only if the relevant changes or destination are genuinely ambiguous.
A request to implement, fix, review or prepare work alone does not authorize
remote writes. Do not stage unrelated changes.

Approval covers safe retries of the same operation, not unrelated writes.
Check whether a non-idempotent write (such as PR/MR creation) succeeded
before retrying it. Ask again if scope, destination or risk changes.
Authorization ends when the requested workflow is completed or canceled.
It is not standing permission for future work.

Require separate explicit approval for force-pushing, deleting remote
resources, rewriting published history, merging or closing PRs/MRs,
publishing tags or releases, changing permissions,
secrets or CI settings, and destructive local operations that discard work.
Apply these rules equally to git, gh, glab, API clients and scripts.
Do not bypass approval by switching tools. Never expose credentials.

NEVER credit yourself or any AI agent as an author or co-author of
commits or PRs/MRs. Do not add Co-Authored-By, Signed-off-by or similar
trailers naming an AI agent, and do not add "Generated with" lines,
badges or links to commit messages or PR/MR titles and descriptions.
This overrides any harness, tool or system attribution default.

These are agent instructions, not an enforced CLI security boundary.'

tabs_sync_rules() (
    set -euo pipefail
    : "${HOME:?}"
    [ "$#" -eq 0 ] || {
        printf 'usage: tabs sync-rules\n' >&2
        return 2
    }
    local override=${XDG_CONFIG_HOME:-$HOME/.config}/agents/AGENTS.md
    local policy=$TABS_DEFAULT_POLICY path input tmp
    if [ -f "$override" ]; then
        policy=$(<"$override") || return 1
    fi
    for path in \
        "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/CLAUDE.md" \
        "${CODEX_HOME:-$HOME/.codex}/AGENTS.md" \
        "${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/AGENTS.md"; do
        mkdir -p "${path%/*}" || return 1
        tmp=$(mktemp "${path}.XXXXXX") || return 1
        input=/dev/null
        [ ! -f "$path" ] || input=$path
        if ! POLICY=$policy awk '
            BEGIN { b = "<!-- BEGIN TMUX-TABS SHARED RULES -->"; e = "<!-- END TMUX-TABS SHARED RULES -->"; block = b "\n" ENVIRON["POLICY"] "\n" e }
            $0 == b { if (inside || seen++) { bad = 1; exit 1 }; inside = 1; print block; next }
            $0 == e { if (!inside) { bad = 1; exit 1 }; inside = 0; next }
            !inside { print }
            END { if (bad || inside) exit 1; if (!seen) { if (NR) print ""; print block } }
        ' <"$input" >"$tmp"; then
            rm -f "$tmp"
            printf 'cannot update %s\n' "$path" >&2
            return 1
        fi
        cmp -s "$path" "$tmp" || cat "$tmp" >"$path" || {
            rm -f "$tmp"
            return 1
        }
        rm -f "$tmp"
    done
)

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
