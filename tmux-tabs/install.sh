#!/usr/bin/env bash
PS4='+${LINENO}: '
set -euox pipefail

#
# installation
#

target="${HOME:?}/.local/bin/tabs"
command -v tmux >/dev/null
command -v jq >/dev/null
base_url="https://raw.githubusercontent.com/sueszli/tmux-tabs/master/tmux-tabs"
mkdir -p "${target%/*}"
tmp=$(mktemp "${target}.XXXXXX")
module_dir="$HOME/.local/share/tmux-tabs"
mkdir -p "$module_dir"
slurm_tmp=$(mktemp "$module_dir/slurm.XXXXXX")
trap 'rm -f "$tmp" "$slurm_tmp"' EXIT

curl -fsSL "$base_url/tmux-tabs.sh" -o "$tmp"
curl -fsSL "$base_url/slurm.sh" -o "$slurm_tmp"
chmod +x "$tmp"
mv "$slurm_tmp" "$module_dir/slurm.sh"
mv "$tmp" "$target"
BASH_ENV="$target" bash -c tabs_install_hooks
"$target" sync-rules

#
# codex shim
#

for shim in "${target%/*}/codex" "$HOME/bin/codex"; do
    [ -d "${shim%/*}" ] || continue
    if [ ! -e "$shim" ] && [ ! -L "$shim" ]; then
        ln -s "$target" "$shim"
    fi
done

case ${SHELL:-} in
    */zsh | zsh) rcs=("${ZDOTDIR:-$HOME}/.zshrc") ;;
    */bash | bash)
        for rc in "$HOME/.bash_profile" "$HOME/.bash_login" "$HOME/.profile"; do
            [ ! -f "$rc" ] || break
        done
        rcs=("$HOME/.bashrc" "$rc")
        ;;
    *) exit 0 ;;
esac
shim=$module_dir/codex
[ "$shim" -ef "$target" ] || ln -s "$target" "$shim"
printf -v quoted '%q' "$shim"
printf -v alias_command 'alias codex=%q' "$quoted"
for rc in "${rcs[@]}"; do
    if ! grep -Fxq "$alias_command" "$rc" 2>/dev/null; then
        [ ! -f "$rc" ] || [ -e "$rc.before-tabs" ] || cp -p "$rc" "$rc.before-tabs"
        printf '\n%s\n' "$alias_command" >>"$rc"
    fi
done
