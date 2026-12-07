#!/usr/bin/env bash
set -euo pipefail

#
# shared policy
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

#
# sync
#

tabs_sync_rules() {
    local override=${XDG_CONFIG_HOME:-$HOME/.config}/agents/AGENTS.md
    local policy=$TABS_DEFAULT_POLICY path input tmp
    if [ -f "$override" ]; then
        policy=$(<"$override") || return 1
    fi
    for path in \
        "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/CLAUDE.md" \
        "${CODEX_HOME:-$HOME/.codex}/AGENTS.md" \
        "${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/AGENTS.md"; do
        mkdir -p "${path%/*}"
        tmp=$(mktemp "${path}.XXXXXX")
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
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    [ "$#" -eq 0 ] || {
        printf 'usage: tabs sync-rules\n' >&2
        exit 2
    }
    tabs_sync_rules
fi
