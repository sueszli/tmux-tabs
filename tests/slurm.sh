#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT
export HOME=$sandbox/home TMPDIR=$sandbox TMUX_CALLS=$sandbox/tmux-calls SSH_CALLS=$sandbox/ssh-calls
unset BASH_ENV TMUX TABS_HOP SLURM_JOB_ID SLURM_SUBMIT_HOST
mkdir -p "$HOME/.local/share/tmux-tabs" "$HOME/.config/tabs" "$sandbox/bin" "$sandbox/sys"
cp "$repo/tmux-tabs/slurm.sh" "$HOME/.local/share/tmux-tabs/slurm.sh"
nodes=$HOME/.config/tabs/login-nodes

# only stubs and basic tools are on PATH
for tool in bash cat dirname basename mktemp mkdir rm sleep hostname id timeout head cksum; do
    ln -s "$(type -P "$tool")" "$sandbox/sys/$tool"
done
cat >"$sandbox/bin/tmux" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$TMUX_CALLS"
[ "$3" != has-session ] || exit "${TMUX_HAS_SESSION:-1}"
MOCK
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
# the job cgroup check reads /proc, so fake its answer
cat >"$sandbox/bin/grep" <<MOCK
#!/usr/bin/env bash
[ "\${!#}" != /proc/self/cgroup ] || exit "\${TABS_TEST_IN_JOB:-1}"
exec $(type -P grep) "\$@"
MOCK
printf '#!/usr/bin/env bash\n' >"$sandbox/bin/sbatch"
chmod +x "$sandbox/bin/"*

run_tabs() {
    : >"$TMUX_CALLS"
    : >"$SSH_CALLS"
    PATH=$sandbox/bin:$sandbox/sys "$repo/tmux-tabs/tmux-tabs.sh" 2>"$sandbox/stderr"
}
local_start() {
    [[ $(tail -n 1 "$TMUX_CALLS") == '-L tabs -f /dev/fd/'*' new-session -A -s tabs' ]]
    if grep -q -- '^-t ' "$SSH_CALLS"; then exit 1; fi
}
no_scope() {
    if grep -q systemd-run "$TMUX_CALLS"; then exit 1; fi
}

# the real probe reports a live server, else a time in seconds
probe=$(BASH_ENV=$repo/tmux-tabs/slurm.sh bash -c 'printf "bash -lc %q" "$TABS_PROBE"')
[ "$(PATH=$sandbox/bin:$PATH TMUX_HAS_SESSION=0 bash -c "$probe")" = live ]
[[ $(PATH=$sandbox/bin:$PATH bash -c "$probe") =~ ^[0-9]+\.[0-9]+$ ]]

# without sbatch nothing runs
rm "$sandbox/bin/sbatch"
SLURM_SUBMIT_HOST=s.test SSH_LIVE=s.test TABS_TEST_LINGER=yes run_tabs
local_start
no_scope
[ ! -s "$SSH_CALLS" ]
printf '#!/usr/bin/env bash\n' >"$sandbox/bin/sbatch"
chmod +x "$sandbox/bin/sbatch"

# a live server beats a faster node
printf 'a.test,\r\nb.test\n' >"$nodes"
SSH_LIVE=b.test SSH_SPEED='a.test=0.100' run_tabs
grep -q -- '^-nT -o BatchMode=yes -o ConnectTimeout=5 -- a.test bash -lc .*has-session' "$SSH_CALLS"
[[ $(tail -n 1 "$SSH_CALLS") == '-t -- b.test bash -lc '*'TABS_HOP=0'*'tmux-tabs.sh' ]]
grep -Fxq 'tabs: reconnecting on b.test' "$sandbox/stderr"
# the hop command runs tabs on the remote node without hopping again
hop=$(tail -n 1 "$SSH_CALLS")
: >"$TMUX_CALLS"
: >"$SSH_CALLS"
PATH=$sandbox/bin:$sandbox/sys bash -c "${hop#-t -- b.test }" 2>/dev/null
local_start

# else the fastest node, skipping failures
printf 'a.test b.test c.test\n' >"$nodes"
SSH_SPEED='a.test=1.300 b.test=0.900' run_tabs
[[ $(tail -n 1 "$SSH_CALLS") == '-t -- b.test '* ]]
grep -Fxq 'tabs: starting on b.test' "$sandbox/stderr"

# a job without a node list goes to its submit host
rm "$nodes"
SLURM_JOB_ID=1 SLURM_SUBMIT_HOST=s.test SSH_SPEED='s.test=0.500' run_tabs
[[ $(tail -n 1 "$SSH_CALLS") == '-t -- s.test '* ]]

# local start: no answer, local fastest, TABS_HOP=0, a local server or inside tmux
printf 'a.test b.test\n' >"$nodes"
run_tabs
local_start
grep -Fxq 'tabs: no login node answered, starting here' "$sandbox/stderr"
host=$(hostname -s)
printf 'a.test %s.test\n' "$host" >"$nodes"
SSH_SPEED="a.test=0.300 $host.test=0.100" run_tabs
local_start
TABS_HOP=0 SSH_LIVE=a.test run_tabs
local_start
[ ! -s "$SSH_CALLS" ]
TMUX_HAS_SESSION=0 SSH_LIVE=a.test run_tabs
local_start
[ ! -s "$SSH_CALLS" ]
TMUX=/tmp/tabs,1,0 SSH_LIVE=a.test run_tabs
local_start
[ ! -s "$SSH_CALLS" ]
rm "$nodes"

# user scope only with lingering, outside a job and when systemd-run works
TABS_TEST_LINGER=yes run_tabs
grep -q '^systemd-run --scope --user --quiet tmux -L tabs -f /dev/fd/[0-9]* new-session -A -s tabs$' "$TMUX_CALLS"
run_tabs
no_scope
TABS_TEST_LINGER=yes SLURM_JOB_ID=1 run_tabs
no_scope
TABS_TEST_LINGER=yes TABS_TEST_IN_JOB=0 run_tabs
no_scope
TABS_TEST_LINGER=yes TABS_TEST_SCOPE=1 run_tabs
no_scope
local_start

printf 'slurm tests passed\n'
