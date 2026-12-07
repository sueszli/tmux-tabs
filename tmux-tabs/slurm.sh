#!/usr/bin/env bash
# sourced by tmux-tabs.sh on slurm clusters to keep one session on the login nodes

# prints "live", else seconds for a fixed cksum. no `exit`, because exiting a login shell runs ~/.bash_logout
TABS_PROBE='if tmux -L tabs has-session 2>/dev/null; then echo live; else LC_ALL=C TIMEFORMAT=%R; { time head -c 64000000 /dev/zero | cksum >/dev/null; } 2>&1; fi'

tabs_probe() {
    # "node result" for each node that answers within 10 s
    local cmd node out
    printf -v cmd 'bash -lc %q' "$TABS_PROBE"
    for node in "$@"; do
        # the last line skips output from the remote shell profile
        { out=$(timeout 10 ssh -nT -o BatchMode=yes -o ConnectTimeout=5 -- "$node" "$cmd" 2>/dev/null) &&
            printf '%s %s\n' "$node" "${out##*$'\n'}"; } &
    done
    wait
}

tabs_hop() {
    # reattach on a login node, else start on the fastest
    local nodes=() node result best='' min='' verb=starting self cmd file=$HOME/.config/tabs/login-nodes
    if [ -f "$file" ]; then
        IFS=$' \t\n\r,' read -rd '' -a nodes <"$file" || true
    elif [ -n "${SLURM_SUBMIT_HOST:-}" ]; then
        nodes=("$SLURM_SUBMIT_HOST")
    fi
    [ ${#nodes[@]} -gt 0 ] || return 0
    while read -r node result; do
        if [ "$result" = live ]; then
            best=$node verb=reconnecting
            break
        fi
        result=${result//./}
        case $result in '' | *[!0-9]*) continue ;; esac
        if [ -z "$min" ] || [ $((10#$result)) -lt $((10#$min)) ]; then
            best=$node min=$result
        fi
    done < <(tabs_probe "${nodes[@]}")
    if [ -z "$best" ]; then
        printf 'tabs: no login node answered, starting here\n' >&2
        return 0
    fi
    [ "${best%%.*}" != "$(hostname -s)" ] || return 0
    printf 'tabs: %s on %s\n' "$verb" "$best" >&2
    self=$(cd -- "$(dirname -- "$0")" >/dev/null && pwd)/$(basename -- "$0")
    # login shell for a PATH with tmux
    printf -v cmd 'bash -lc %q' "TABS_HOP=0 exec $(printf %q "$self")"
    exec ssh -t -- "$best" "$cmd"
}

tabs_slurm() {
    # move a new session to a login node, or start it here so it outlives logout
    # inside tmux, a hop would attach the session to itself
    if [ -n "${TMUX:-}" ] || tmux -L tabs has-session 2>/dev/null; then
        return 0
    fi
    [ "${TABS_HOP:-}" = 0 ] || tabs_hop
    unset TABS_HOP
    # job processes must stay in the job cgroup, and lingering keeps a user scope alive after logout
    if [ -z "${SLURM_JOB_ID:-}" ] && ! grep -qs slurm /proc/self/cgroup &&
        [ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" = yes ] &&
        systemd-run --scope --user --quiet true 2>/dev/null; then
        exec systemd-run --scope --user --quiet tmux -L tabs -f <(tmux_config) new-session -A -s tabs
    fi
}
