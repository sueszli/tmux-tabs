#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
script=$repo/discord-notifs/discord-notifs.sh
sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT
# odd characters in HOME test the hook command quoting
export HOME="$sandbox/a b:c'd" CURL_CALLS="$sandbox/curl-calls"
unset BASH_ENV XDG_CONFIG_HOME STUB_SLEEP STUB_EXIT
url=https://discord.com/api/webhooks/123/abc_DEF-ghi
conf=$HOME/.config/discord-notif/webhook
settings=$HOME/.claude/settings.json
codex=$HOME/.codex/hooks.json
agy=$HOME/.gemini/config/hooks.json
mkdir -p "$HOME" "$sandbox/bin"
: >"$CURL_CALLS"
cat >"$sandbox/bin/curl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CURL_CALLS"
sleep "${STUB_SLEEP:-0}"
exit "${STUB_EXIT:-0}"
MOCK
chmod +x "$sandbox/bin/curl"
export PATH=$sandbox/bin:$PATH
# a typed /discord-notif as each agent logs it, and a transcript without one
printf '%s\n' '{"content":"<command-name>/discord-notif</command-name>"}' >"$sandbox/claude.jsonl"
printf '%s\n' '{"text":"/discord-notif"}' >"$sandbox/codex.jsonl"
printf '%s\n' '{"content":"<USER_REQUEST>\n/discord-notif\n</USER_REQUEST>"}' >"$sandbox/agy.jsonl"
printf '%s\n' '{"text":"- discord-notif: ping (file: /a/skills/discord-notif/SKILL.md)"}' >"$sandbox/off.jsonl"

payload() { printf '{"transcript_path":"%s"%s}' "$sandbox/$1.jsonl" "${2:+,$2}"; }
sent() { grep -c 'username=' "$CURL_CALLS" || true; }
await_send() {
    local _
    for _ in {1..100}; do
        [ "$(sent)" -lt "$1" ] || return 0
        sleep 0.05
    done
    return 1
}

# notify only sends for main sessions that ran /discord-notif
out=$("$script" --notify claude Stop <<<"$(payload claude)" 2>&1)
[ "$out" = '{}' ]
mkdir -p "${conf%/*}"
printf 'url = "%s"\n' "$url" >"$conf"
# skipped payloads go first, so a wrong send lands before the real ones
for input in '' 'not json' '{}' "$(payload off)" "$(payload claude '"agent_id":"sub-1"')" \
    "$(payload agy '"conversationId":"b","rootConversationId":"a"')" "$(payload agy '"fullyIdle":false')"; do
    out=$("$script" --notify claude Stop <<<"$input" 2>&1)
    [ "$out" = '{}' ]
done
for input in "$(payload claude)" "$(payload codex)" \
    "{\"transcriptPath\":\"$sandbox/agy.jsonl\",\"conversationId\":\"a\",\"rootConversationId\":\"a\",\"fullyIdle\":true}"; do
    out=$("$script" --notify claude Stop <<<"$input" 2>&1)
    [ "$out" = '{}' ]
done
await_send 3
[ "$(sent)" -eq 3 ]

# messages carry agent, event, host and project but never agent output or the url
: >"$CURL_CALLS"
mkdir -p "$sandbox/my proj"
out=$(cd "$sandbox/my proj" && "$script" --notify claude PermissionRequest <<<"$(payload claude '"last_assistant_message":"SECRET"')" 2>&1)
[ "$out" = '{}' ]
await_send 1
grep -Fq 'username=claude' "$CURL_CALLS"
grep -Fq "PermissionRequest · $(hostname -s) · my proj" "$CURL_CALLS"
if grep -Fq 'SECRET' "$CURL_CALLS"; then exit 1; fi
if grep -Fq 'webhooks' "$CURL_CALLS"; then exit 1; fi
# agy hooks run in its config dir, so the project comes from the payload
out=$("$script" --notify agy Stop <<<"$(payload agy '"cwd":"/work/agy proj"')" 2>&1)
[ "$out" = '{}' ]
await_send 2
grep -Fq "Stop · $(hostname -s) · agy proj" "$CURL_CALLS"

# the hook returns before a slow curl finishes
SECONDS=0
out=$(CURL_CALLS=$sandbox/slow-calls STUB_SLEEP=3 "$script" --notify claude Stop <<<"$(payload claude)" 2>&1)
[ "$out" = '{}' ]
[ "$SECONDS" -lt 2 ]

# unknown commands and install without a url print usage and fail
if out=$("$script" bogus 2>&1); then exit 1; fi
grep -Fq 'usage: discord-notifs.sh' <<<"$out"
if out=$("$script" --install 2>&1); then exit 1; fi
grep -Fq 'usage: discord-notifs.sh' <<<"$out"

# install changes nothing when the test message fails
rm -rf "$HOME" && mkdir -p "$HOME"
if STUB_EXIT=22 "$script" --install "$url" >/dev/null 2>&1; then exit 1; fi
[ ! -e "$conf" ]
[ ! -e "$HOME/.local/bin/discord-notif" ]
[ ! -e "$settings" ]

# install tests the url, saves it privately and copies the script
: >"$CURL_CALLS"
mkdir -p "${conf%/*}"
printf 'url = "%s"\n' "$url" >"$conf"
chmod 644 "$conf"
"$script" --install "$url"
grep -Fq "url = \"$url\"" "$conf"
[ -n "$(find "$conf" -perm 600)" ]
[ -x "$HOME/.local/bin/discord-notif" ]
grep -Fq 'username=notif ' "$CURL_CALLS"
# discord rejects any sender name that contains discord
if grep -Eq 'username=[^ ]*discord' "$CURL_CALLS"; then exit 1; fi
if grep -Fq 'webhooks' "$CURL_CALLS"; then exit 1; fi
"$HOME/.local/bin/discord-notif" --install "$url"

# install merges hooks once, keeps other hooks and the mode, and backs up the original once
rm -rf "$HOME" && mkdir -p "$HOME/.claude"
printf '%s\n' '{"theme":"dark","hooks":{"Stop":[{"matcher":"x"},{"hooks":[{"type":"command","command":"true"}]}]}}' >"$settings"
chmod 600 "$settings"
cp "$settings" "$sandbox/original"
"$script" --install "$url"
jq -e '.theme == "dark" and (.hooks.Stop | length) == 3 and .hooks.Stop[0].matcher == "x" and .hooks.Stop[1].hooks[0].command == "true" and (.hooks.PermissionRequest | length) == 1' "$settings" >/dev/null
[ -n "$(find "$settings" -perm 600)" ]
cp "$settings" "$sandbox/once"
"$script" --install "$url"
cmp "$sandbox/once" "$settings"
# a later change never replaces the first backup
jq 'del(.hooks.PermissionRequest)' "$sandbox/once" >"$settings"
"$script" --install "$url"
# the re-added event moves to the end, so compare the content
[ "$(jq -S . "$settings")" = "$(jq -S . "$sandbox/once")" ]
cmp "$sandbox/original" "$settings.before-discord-notif"
[ ! -e "$HOME/.codex/hooks.json.before-discord-notif" ]

# install adds a named agy hook and keeps the other named hooks
rm -rf "$HOME" && mkdir -p "${agy%/*}"
printf '%s\n' '{"other":{"Stop":[{"command":"true"}]}}' >"$agy"
"$script" --install "$url"
jq -e '.other.Stop[0].command == "true" and (.["discord-notif"].Stop[0].command | endswith(" --notify agy Stop"))' "$agy" >/dev/null
cp "$agy" "$sandbox/once"
"$script" --install "$url"
cmp "$sandbox/once" "$agy"

# every installed hook command runs
rm -rf "$HOME" && mkdir -p "$HOME"
: >"$CURL_CALLS"
"$script" --install "$url"
n=1
for hook in "$settings .hooks.Stop[0].hooks[0]" "$settings .hooks.StopFailure[0].hooks[0]" \
    "$settings .hooks.PermissionRequest[0].hooks[0]" "$settings .hooks.PreToolUse[0].hooks[0]" \
    "$settings .hooks.Elicitation[0].hooks[0]" "$codex .hooks.Stop[0].hooks[0]" \
    "$codex .hooks.PermissionRequest[0].hooks[0]" "$agy .[\"discord-notif\"].Stop[0]" \
    "$agy .[\"discord-notif\"].PreToolUse[0].hooks[0]"; do
    out=$(sh -c "$(jq -r "${hook##* }.command" "${hook% *}")" <<<"$(payload claude)" 2>&1)
    # agy denies the tool unless its pre-tool hook allows it
    case $hook in
        *PreToolUse*discord-notif* | *discord-notif*PreToolUse*) [ "$out" = '{"decision":"allow"}' ] ;;
        *) [ "$out" = '{}' ] ;;
    esac
    n=$((n + 1))
    await_send "$n"
done
jq -e '.hooks.PreToolUse[0].matcher == "^AskUserQuestion$" and (.hooks.Elicitation[0].hooks[0].command | endswith(" Question"))' "$settings" >/dev/null
jq -e '.["discord-notif"].PreToolUse[0].matcher == "ask_question" and (.hooks // {} | has("StopFailure") | not)' "$agy" >/dev/null
jq -e '.hooks | keys == ["PermissionRequest", "Stop"]' "$codex" >/dev/null
grep -Fq 'username=codex' "$CURL_CALLS"
grep -Fq 'username=agy' "$CURL_CALLS"
grep -Fq 'content=Question' "$CURL_CALLS"
grep -Fq 'content=StopFailure' "$CURL_CALLS"
for skills in "$HOME/.claude/skills" "$HOME/.agents/skills" "$HOME/.gemini/config/skills"; do
    grep -q '^name: discord-notif$' "$skills/discord-notif/SKILL.md"
done

# install treats empty settings as none and refuses settings it cannot merge
for content in '' '   '; do
    printf '%s\n' "$content" >"$settings"
    "$script" --install "$url"
done
for content in '{broken' '[]' 'null' '{}{}' '{"hooks":[]}' '{"hooks":{"Stop":{}}}' '{"hooks":{"PermissionRequest":false}}'; do
    printf '%s\n' "$content" >"$settings"
    if "$script" --install "$url" >/dev/null 2>&1; then exit 1; fi
    cmp "$settings" <(printf '%s\n' "$content")
done

printf 'discord-notifs tests passed\n'
