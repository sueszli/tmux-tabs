#!/usr/bin/env bats

setup() {
    PROJECT_ROOT=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
    SCRIPT=$BATS_TEST_DIRNAME/discord-notif.sh
    load "$PROJECT_ROOT/tmux-tabs/.tools/bats-support/load.bash"
    load "$PROJECT_ROOT/tmux-tabs/.tools/bats-assert/load.bash"
    # odd characters in HOME test the hook command quoting
    export HOME="$BATS_TEST_TMPDIR/a b:c'd" CURL_CALLS="$BATS_TEST_TMPDIR/curl-calls"
    unset XDG_CONFIG_HOME STUB_SLEEP STUB_EXIT
    URL=https://discord.com/api/webhooks/123/abc_DEF-ghi
    CONF=$HOME/.config/discord-notif/webhook
    SETTINGS=$HOME/.claude/settings.json
    mkdir -p "$HOME" "$BATS_TEST_TMPDIR/bin"
    : >"$CURL_CALLS"
    # stub curl: record the arguments
    cat >"$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CURL_CALLS"
sleep "${STUB_SLEEP:-0}"
exit "${STUB_EXIT:-0}"
STUB
    chmod +x "$BATS_TEST_TMPDIR/bin/curl"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    # a typed /discord-notif as each agent logs it, and a transcript without one
    printf '%s\n' '{"content":"<command-name>/discord-notif</command-name>"}' >"$BATS_TEST_TMPDIR/claude.jsonl"
    printf '%s\n' '{"text":"/discord-notif"}' >"$BATS_TEST_TMPDIR/codex.jsonl"
    printf '%s\n' '{"content":"<USER_REQUEST>\n/discord-notif\n</USER_REQUEST>"}' >"$BATS_TEST_TMPDIR/agy.jsonl"
    printf '%s\n' '{"text":"- discord-notif: ping (file: /a/skills/discord-notif/SKILL.md)"}' >"$BATS_TEST_TMPDIR/off.jsonl"
}

# a hook payload whose transcript is tests/<name>.jsonl, plus extra json fields
payload() { printf '{"transcript_path":"%s"%s}' "$BATS_TEST_TMPDIR/$1.jsonl" "${2:+,$2}"; }

configure() {
    mkdir -p "${CONF%/*}"
    printf 'url = "%s"\n' "$URL" >"$CONF"
}

sent() { grep -c 'username=' "$CURL_CALLS" || true; }

# the send runs in the background after the hook returns
await_send() {
    local _
    for _ in {1..100}; do
        [ "$(sent)" -lt "$1" ] || return 0
        sleep 0.05
    done
    return 1
}

@test "notify only sends for main sessions that ran /discord-notif" {
    run "$SCRIPT" --notify claude Stop <<<"$(payload claude)"
    assert_output '{}'
    configure
    local input
    # skipped payloads go first, so a wrong send lands before the real ones
    for input in '' 'not json' '{}' "$(payload off)" "$(payload claude '"agent_id":"sub-1"')" \
        "$(payload agy '"conversationId":"b","rootConversationId":"a"')" "$(payload agy '"fullyIdle":false')"; do
        run "$SCRIPT" --notify claude Stop <<<"$input"
        assert_output '{}'
    done
    for input in "$(payload claude)" "$(payload codex)" \
        "{\"transcriptPath\":\"$BATS_TEST_TMPDIR/agy.jsonl\",\"conversationId\":\"a\",\"rootConversationId\":\"a\",\"fullyIdle\":true}"; do
        run "$SCRIPT" --notify claude Stop <<<"$input"
    done
    await_send 3
    assert_equal "$(sent)" 3
}

@test "messages carry agent, event, host and project but never agent output or the url" {
    configure
    mkdir -p "$BATS_TEST_TMPDIR/my proj"
    cd "$BATS_TEST_TMPDIR/my proj"
    run "$SCRIPT" --notify claude PermissionRequest <<<"$(payload claude '"last_assistant_message":"SECRET"')"
    await_send 1
    run cat "$CURL_CALLS"
    assert_output --partial 'username=claude'
    assert_output --partial "PermissionRequest · $(hostname -s) · my proj"
    refute_output --partial SECRET
    refute_output --partial webhooks
    # agy hooks run in its config dir, so the project comes from the payload
    run "$SCRIPT" --notify agy Stop <<<"$(payload agy '"cwd":"/work/agy proj"')"
    await_send 2
    run cat "$CURL_CALLS"
    assert_output --partial "Stop · $(hostname -s) · agy proj"
}

@test "the hook returns before a slow curl finishes" {
    configure
    local out
    SECONDS=0
    out=$(STUB_SLEEP=3 "$SCRIPT" --notify claude Stop <<<"$(payload claude)")
    assert_equal "$out" '{}'
    [ "$SECONDS" -lt 2 ]
}

@test "unknown commands and install without a url print usage and fail" {
    run "$SCRIPT" bogus
    assert_failure
    assert_output --partial usage
    run "$SCRIPT" --install
    assert_failure
    assert_output --partial usage
}

@test "install tests the url, saves it privately and copies the script" {
    configure
    chmod 644 "$CONF"
    run "$SCRIPT" --install "$URL"
    assert_success
    grep -qF "url = \"$URL\"" "$CONF"
    [ -n "$(find "$CONF" -perm 600)" ]
    [ -x "$HOME/.local/bin/discord-notif" ]
    run cat "$CURL_CALLS"
    assert_output --partial 'username=notif '
    # discord rejects any sender name that contains discord
    refute_output --regexp 'username=[^ ]*discord'
    refute_output --partial webhooks
    run "$HOME/.local/bin/discord-notif" --install "$URL"
    assert_success
}

@test "install changes nothing when the test message fails" {
    STUB_EXIT=22 run "$SCRIPT" --install "$URL"
    assert_failure
    [ ! -e "$CONF" ]
    [ ! -e "$HOME/.local/bin/discord-notif" ]
    [ ! -e "$SETTINGS" ]
}

@test "install merges hooks once, keeps other hooks and the mode, and backs up the original once" {
    mkdir -p "$HOME/.claude"
    printf '%s\n' '{"theme":"dark","hooks":{"Stop":[{"matcher":"x"},{"hooks":[{"type":"command","command":"true"}]}]}}' >"$SETTINGS"
    chmod 600 "$SETTINGS"
    cp "$SETTINGS" "$BATS_TEST_TMPDIR/original"
    run "$SCRIPT" --install "$URL"
    assert_success
    run jq -e '.theme == "dark" and (.hooks.Stop | length) == 3 and .hooks.Stop[0].matcher == "x" and .hooks.Stop[1].hooks[0].command == "true" and (.hooks.PermissionRequest | length) == 1' "$SETTINGS"
    assert_success
    [ -n "$(find "$SETTINGS" -perm 600)" ]
    cp "$SETTINGS" "$BATS_TEST_TMPDIR/once"
    run "$SCRIPT" --install "$URL"
    assert_success
    cmp "$BATS_TEST_TMPDIR/once" "$SETTINGS"
    # a later change never replaces the first backup
    jq 'del(.hooks.PermissionRequest)' "$BATS_TEST_TMPDIR/once" >"$SETTINGS"
    run "$SCRIPT" --install "$URL"
    assert_success
    # the re-added event moves to the end, so compare the content
    assert_equal "$(jq -S . "$SETTINGS")" "$(jq -S . "$BATS_TEST_TMPDIR/once")"
    cmp "$BATS_TEST_TMPDIR/original" "$SETTINGS.before-discord-notif"
    [ ! -e "$HOME/.codex/hooks.json.before-discord-notif" ]
}

@test "install adds a named agy hook and keeps the other named hooks" {
    local agy=$HOME/.gemini/config/hooks.json
    mkdir -p "${agy%/*}"
    printf '%s\n' '{"other":{"Stop":[{"command":"true"}]}}' >"$agy"
    run "$SCRIPT" --install "$URL"
    assert_success
    run jq -e '.other.Stop[0].command == "true" and (.["discord-notif"].Stop[0].command | endswith(" --notify agy Stop"))' "$agy"
    assert_success
    cp "$agy" "$BATS_TEST_TMPDIR/once"
    run "$SCRIPT" --install "$URL"
    assert_success
    cmp "$BATS_TEST_TMPDIR/once" "$agy"
}

@test "every installed hook command runs" {
    run "$SCRIPT" --install "$URL"
    assert_success
    local agy=$HOME/.gemini/config/hooks.json codex=$HOME/.codex/hooks.json hook n=1
    for hook in "$SETTINGS .hooks.Stop[0].hooks[0]" "$SETTINGS .hooks.StopFailure[0].hooks[0]" \
        "$SETTINGS .hooks.PermissionRequest[0].hooks[0]" "$SETTINGS .hooks.PreToolUse[0].hooks[0]" \
        "$SETTINGS .hooks.Elicitation[0].hooks[0]" "$codex .hooks.Stop[0].hooks[0]" \
        "$codex .hooks.PermissionRequest[0].hooks[0]" "$agy .[\"discord-notif\"].Stop[0]" \
        "$agy .[\"discord-notif\"].PreToolUse[0].hooks[0]"; do
        run sh -c "$(jq -r "${hook##* }.command" "${hook% *}")" <<<"$(payload claude)"
        # agy denies the tool unless its pre-tool hook allows it
        case $hook in
            *PreToolUse*discord-notif* | *discord-notif*PreToolUse*) assert_output '{"decision":"allow"}' ;;
            *) assert_output '{}' ;;
        esac
        n=$((n + 1))
        await_send "$n"
    done
    run jq -e '.hooks.PreToolUse[0].matcher == "^AskUserQuestion$" and (.hooks.Elicitation[0].hooks[0].command | endswith(" Question"))' "$SETTINGS"
    assert_success
    run jq -e '.["discord-notif"].PreToolUse[0].matcher == "ask_question" and (.hooks // {} | has("StopFailure") | not)' "$agy"
    assert_success
    run jq -e '.hooks | keys == ["PermissionRequest", "Stop"]' "$codex"
    assert_success
    run cat "$CURL_CALLS"
    assert_output --partial 'username=codex'
    assert_output --partial 'username=agy'
    assert_output --partial 'content=Question'
    assert_output --partial 'content=StopFailure'
    local skills
    for skills in "$HOME/.claude/skills" "$HOME/.agents/skills" "$HOME/.gemini/config/skills"; do
        grep -q '^name: discord-notif$' "$skills/discord-notif/SKILL.md"
    done
}

@test "install treats empty settings as none and refuses settings it cannot merge" {
    mkdir -p "$HOME/.claude"
    local content
    for content in '' '   '; do
        printf '%s\n' "$content" >"$SETTINGS"
        run "$SCRIPT" --install "$URL"
        assert_success
    done
    for content in '{broken' '[]' 'null' '{}{}' '{"hooks":[]}' '{"hooks":{"Stop":{}}}' '{"hooks":{"PermissionRequest":false}}'; do
        printf '%s\n' "$content" >"$SETTINGS"
        run "$SCRIPT" --install "$URL"
        assert_failure
        assert_equal "$(cat "$SETTINGS")" "$content"
    done
}
