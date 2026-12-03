#!/usr/bin/env bash
# install.sh -- install cla (and optionally cdx) into ~/.local/share/cla.
#
#   ./install.sh                 copy files, add the cla source line to your shell's rc
#   ./install.sh --cdx           also add the cdx source line
#   ./install.sh --shell bash    rc to edit: zsh (~/.zshrc), bash (~/.bashrc) or both;
#                                default: the shell named by $SHELL
#   ./install.sh --link          symlink instead of copy (for hacking on the repo)
#   ./install.sh --no-rc         do not touch any rc file; print the lines instead
#
# Installing changes no account directory.  To move existing .claude_<name>
# dirs to the shared layout, run migrate.sh afterwards (dry run first).
set -euo pipefail

SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DEST=${CLA_INSTALL_DIR:-$HOME/.local/share/cla}
FILES=(cla.zsh cla.bash cdx.zsh cdx.bash cla-hook migrate.sh)

link=0 cdx=0 rc=1 shell=${SHELL:-}
shell=${shell##*/}
while (( $# )); do
  case $1 in
    --link)          link=1 ;;
    --cdx)           cdx=1 ;;
    --no-rc|--no-zshrc) rc=0 ;;
    --shell)         shift; shell=${1-} ;;
    --shell=*)       shell=${1#--shell=} ;;
    -h|--help)       sed -n '2,13p' "$0"; exit 0 ;;
    *) printf 'install: unknown option %s\n' "$1" >&2; exit 2 ;;
  esac
  shift
done

case $shell in
  zsh)  shells=(zsh) ;;
  bash) shells=(bash) ;;
  both) shells=(zsh bash) ;;
  *) printf 'install: cannot tell your shell (%s); pass --shell zsh|bash|both\n' "${shell:-unset}" >&2; exit 2 ;;
esac

for s in "${shells[@]}"; do
  command -v "$s" >/dev/null || printf 'install: warning: %s not found\n' "$s" >&2
done
if [[ " ${shells[*]} " == *" bash "* ]]; then
  v=$(bash -c 'echo $(( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] ))')
  (( v >= 404 )) || printf 'install: warning: cla.bash needs bash 4.4+, found %s\n' "$(bash -c 'echo $BASH_VERSION')" >&2
fi
command -v jq >/dev/null || printf 'install: warning: jq not found; "cla to" previews and cla-hook need it\n' >&2

mkdir -p -- "$DEST"
for f in "${FILES[@]}"; do
  if (( link )); then
    ln -sfn -- "$SRC/$f" "$DEST/$f"
  else
    case $f in *.zsh|*.bash) mode=644 ;; *) mode=755 ;; esac
    rm -f -- "$DEST/$f"            # replaces an earlier --link symlink instead of writing through it
    install -m "$mode" -- "$SRC/$f" "$DEST/$f"
  fi
done
printf 'install: %s %s -> %s\n' "$( (( link )) && echo linked || echo copied )" "${FILES[*]}" "$DEST"

# The source line uses a literal $HOME when installing to the default place.
if [[ $DEST == "$HOME/.local/share/cla" ]]; then
  # shellcheck disable=SC2016
  dir_expr='$HOME/.local/share/cla'
else
  dir_expr=$DEST
fi

for s in "${shells[@]}"; do
  if [[ $s == zsh ]]; then rcfile=${ZDOTDIR:-$HOME}/.zshrc; else rcfile=$HOME/.bashrc; fi
  tools=(cla)
  (( cdx )) && tools+=(cdx)
  for t in "${tools[@]}"; do
    line="source \"$dir_expr/$t.$s\""
    if (( ! rc )); then
      printf 'install: add to %s:  %s\n' "$rcfile" "$line"
      continue
    fi
    touch -- "$rcfile"
    if grep -Eq -- "^[[:space:]]*(source|\\.)[[:space:]]+.*/$t\\.$s\\b" "$rcfile"; then
      printf 'install: %s already sources %s.%s\n' "$rcfile" "$t" "$s"
    else
      if [[ -s $rcfile && -n $(tail -c 1 -- "$rcfile") ]]; then printf '\n' >>"$rcfile"; fi
      printf '%s\n' "$line" >>"$rcfile"
      printf 'install: added to %s: %s\n' "$rcfile" "$line"
    fi
  done
done

cat <<EOF

Next:
  1. Quit every Claude Code session.
  2. $DEST/migrate.sh            # dry run: shows every action
  3. $DEST/migrate.sh --apply    # backs up, then migrates
  4. Open a new shell, run: cla doctor
EOF
