#!/usr/bin/env bash
#
# get agent notifications on discord.
#
# to get your webhook from discord:
#
# 1. click + in the server list > create my own > for me and my friends > create
# 2. click the gear next to #general > integrations > webhooks > new webhook
# 3. click the new webhook > copy webhook url
#
# install with it, from a clone or a download of this file:
#
#     bash discord-notif.sh --install '<webhook url>'
#
# then type /discord-notif in any claude code, codex or agy session to get
# pinged.
#

send() {
    # post <text> as <agent>, reading the url from <conf> so ps never shows it
    curl -sSf -K "$3" --max-time 10 --data-urlencode "username=$1" --data-urlencode "content=$2"
}

merge() {
    # apply jq <edit> to <path>, keeping one backup, failing on unparsable files
    local path=$1 out src=/dev/null
    [ ! -f "$path" ] || src=$path
    out=$(jq -s --arg bin "$2" --arg agent "$3" '(if length == 0 then {} elif length == 1 then .[0] else null end | objects) // error("invalid settings") | '"$4" "$src")
    [ "$out" != "$(cat "$path" 2>/dev/null)" ] || return 0
    mkdir -p "${path%/*}"
    [ ! -f "$path" ] || [ -e "$path.before-discord-notif" ] || cp -p "$path" "$path.before-discord-notif"
    printf '%s\n' "$out" >"$path"
}

notify() {
    # ping when a main session that ran /discord-notif needs you
    local conf=${XDG_CONFIG_HOME:-$HOME/.config}/discord-notif/webhook payload transcript cwd
    # every agent reads json from stdout
    # agy blocks a tool unless its pre-tool hook allows it
    if [ "$1 $2" = "agy Question" ]; then printf '{"decision":"allow"}\n'; else printf '{}\n'; fi
    [ -f "$conf" ] || return 0
    payload=$(cat)
    # skip sub-agents and agy turns that left background work running
    ! jq -e '(.agent_id // "") != "" or (.rootConversationId // .conversationId) != .conversationId or .fullyIdle == false' <<<"$payload" >/dev/null 2>&1 || return 0
    # each agent logs a typed /discord-notif in its transcript (agy after \n)
    transcript=$(jq -r '.transcript_path // .transcriptPath // empty' <<<"$payload" 2>/dev/null)
    grep -qE '(^|[^[:alnum:]_./-]|\\n)/discord-notif([^[:alnum:]_/-]|$)' "$transcript" 2>/dev/null || return 0
    cwd=$(jq -r '.cwd // empty' <<<"$payload" 2>/dev/null)
    cwd=${cwd:-$PWD}
    # detach, or the open pipe stalls the agent until curl exits
    send "$1" "$2 · ${HOSTNAME%%.*} · ${cwd##*/}" "$conf" </dev/null >/dev/null 2>&1 &
}

setup() (
    # test and save the webhook <url>, then install this script, skill and hooks
    set -euo pipefail
    local url=${1:?usage: discord-notif.sh --install <discord webhook url>} conf=${XDG_CONFIG_HOME:-$HOME/.config}/discord-notif/webhook bin=$HOME/.local/bin/discord-notif hooks skills
    # discord rejects sender names that contain discord
    send notif installed - <<<"url = \"$url\""
    mkdir -p "${conf%/*}" "${bin%/*}"
    (umask 077 && rm -f "$conf" && printf 'url = "%s"\n' "$url" >"$conf")
    [ "$0" -ef "$bin" ] || install -m 755 "$0" "$bin"
    # claude, codex and agy each load user skills from their own directory
    for skills in "$HOME/.claude/skills" "$HOME/.agents/skills" "$HOME/.gemini/config/skills"; do
        mkdir -p "$skills/discord-notif"
        printf -- '---\nname: discord-notif\ndescription: ping discord when this session needs you\n---\nReply with exactly: discord notifications on\n' >"$skills/discord-notif/SKILL.md"
    done
    # claude and codex share one format, as [event, tool matcher, label] lists
    # codex asks questions by ending its turn, so stop covers them
    # shellcheck disable=SC2016
    hooks='(if $agent == "claude" then [["Stop"], ["StopFailure"], ["PermissionRequest"], ["PreToolUse", "^AskUserQuestion$", "Question"], ["Elicitation", null, "Question"]] else [["Stop"], ["PermissionRequest"]] end) as $events
        | reduce $events[] as [$e, $m, $l] (.; "\($bin | @sh) --notify \($agent) \($l // $e)" as $c
        | if any((.hooks[$e] + [])[].hooks?[]?; .command? == $c) then . else .hooks[$e] += [{hooks: [{type: "command", command: $c}]} + if $m then {matcher: $m} else {} end] end)'
    merge "$HOME/.claude/settings.json" "$bin" claude "$hooks"
    merge "$HOME/.codex/hooks.json" "$bin" codex "$hooks"
    # agy keys hooks by name and has no permission event
    # shellcheck disable=SC2016
    merge "$HOME/.gemini/config/hooks.json" "$bin" agy '"\($bin | @sh) --notify \($agent)" as $c | .["discord-notif"] = {Stop: [{command: "\($c) Stop"}], PreToolUse: [{matcher: "ask_question", hooks: [{command: "\($c) Question"}]}]}'
)

case ${1:-} in
    --notify) notify "$2" "$3" ;;
    --install) setup "${2:-}" ;;
    *) printf 'usage: discord-notif.sh --install <discord webhook url>\n' >&2 && exit 1 ;;
esac
