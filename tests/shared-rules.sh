#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT
export HOME=$sandbox/home XDG_CONFIG_HOME=$sandbox/config
export CLAUDE_CONFIG_DIR=$HOME/.claude CODEX_HOME=$HOME/.codex PI_CODING_AGENT_DIR=$HOME/.pi/agent
mkdir -p "$CLAUDE_CONFIG_DIR" "$HOME/.local/share/tmux-tabs"
cp "$repo/tmux-tabs/guardrails.sh" "$HOME/.local/share/tmux-tabs/guardrails.sh"
run() { bash "$repo/tmux-tabs/tmux-tabs.sh" sync-rules; }

# arguments are rejected before anything is written
if bash "$repo/tmux-tabs/tmux-tabs.sh" sync-rules --dry-run 2>/dev/null; then exit 1; fi
[ ! -e "$CLAUDE_CONFIG_DIR/CLAUDE.md" ]
[ ! -e "$CODEX_HOME/AGENTS.md" ]
[ ! -e "$PI_CODING_AGENT_DIR/AGENTS.md" ]

# default policy syncs cleanly and preserves existing instructions
printf 'Claude-only instruction\n' >"$CLAUDE_CONFIG_DIR/CLAUDE.md"
chmod 640 "$CLAUDE_CONFIG_DIR/CLAUDE.md"
run
# verify faithful syncing of the whole policy, not individual prose choices
source "$repo/tmux-tabs/guardrails.sh"
printf '%s\n' "$TABS_DEFAULT_POLICY" >"$sandbox/expected-policy"
for file in "$CLAUDE_CONFIG_DIR/CLAUDE.md" "$CODEX_HOME/AGENTS.md" "$PI_CODING_AGENT_DIR/AGENTS.md"; do
    awk '
        /^<!-- BEGIN TMUX-TABS SHARED RULES -->$/ { inside=1; next }
        /^<!-- END TMUX-TABS SHARED RULES -->$/ { inside=0; next }
        inside { print }
    ' "$file" >"$sandbox/actual-policy"
    cmp "$sandbox/expected-policy" "$sandbox/actual-policy"
done
grep -q 'Claude-only instruction' "$CLAUDE_CONFIG_DIR/CLAUDE.md"
[ "$(find "$CLAUDE_CONFIG_DIR" -name CLAUDE.md -perm 0640)" = "$CLAUDE_CONFIG_DIR/CLAUDE.md" ]
cp "$CLAUDE_CONFIG_DIR/CLAUDE.md" "$sandbox/first"
chmod 440 "$CLAUDE_CONFIG_DIR/CLAUDE.md"
run
chmod 640 "$CLAUDE_CONFIG_DIR/CLAUDE.md"
cmp "$sandbox/first" "$CLAUDE_CONFIG_DIR/CLAUDE.md"

# custom policies preserve other instructions
mkdir -p "$XDG_CONFIG_HOME/agents"
printf 'Custom policy without trailing newline' >"$XDG_CONFIG_HOME/agents/AGENTS.md"
run
for file in "$CLAUDE_CONFIG_DIR/CLAUDE.md" "$CODEX_HOME/AGENTS.md" "$PI_CODING_AGENT_DIR/AGENTS.md"; do
    grep -qx 'Custom policy without trailing newline' "$file"
    if grep -q 'An explicit request IS authorization' "$file"; then exit 1; fi
done
grep -q 'Claude-only instruction' "$CLAUDE_CONFIG_DIR/CLAUDE.md"

# replacing an existing block preserves surrounding text
printf 'Before\n<!-- BEGIN TMUX-TABS SHARED RULES -->\nOld rules\n<!-- END TMUX-TABS SHARED RULES -->\nAfter\n' >"$CLAUDE_CONFIG_DIR/CLAUDE.md"
run
cmp "$CLAUDE_CONFIG_DIR/CLAUDE.md" <(printf 'Before\n<!-- BEGIN TMUX-TABS SHARED RULES -->\nCustom policy without trailing newline\n<!-- END TMUX-TABS SHARED RULES -->\nAfter\n')

# unclosed block fails without modifying the file
printf '<!-- BEGIN TMUX-TABS SHARED RULES -->\nUnclosed\n' >"$PI_CODING_AGENT_DIR/AGENTS.md"
cp "$PI_CODING_AGENT_DIR/AGENTS.md" "$sandbox/unclosed"
if run 2>/dev/null; then
    printf 'unclosed block should fail\n' >&2
    exit 1
fi
cmp "$sandbox/unclosed" "$PI_CODING_AGENT_DIR/AGENTS.md"
[ -z "$(find "$HOME" -name '*.md.*')" ]
printf '<!-- END TMUX-TABS SHARED RULES -->\n' >"$PI_CODING_AGENT_DIR/AGENTS.md"
if run 2>/dev/null; then
    printf 'orphan end should fail\n' >&2
    exit 1
fi
rm "$PI_CODING_AGENT_DIR/AGENTS.md"
mkdir "$PI_CODING_AGENT_DIR/AGENTS.md"
if run 2>/dev/null; then
    printf 'directory target should fail\n' >&2
    exit 1
fi
[ -z "$(find "$HOME" -name '*.md.*')" ]
rmdir "$PI_CODING_AGENT_DIR/AGENTS.md"
run
[ -f "$PI_CODING_AGENT_DIR/AGENTS.md" ]
[ -z "$(find "$HOME" -name '*.md.*')" ]
printf 'shared-rules tests passed\n'
