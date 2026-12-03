#!/usr/bin/env bash
# install.sh -- install cla (and optionally cdx) into ~/.local/share/cla.
#
#   ./install.sh              copy files, add the cla source line to ~/.zshrc
#   ./install.sh --cdx        also add the cdx source line
#   ./install.sh --link       symlink instead of copy (for hacking on the repo)
#   ./install.sh --no-zshrc   do not touch ~/.zshrc; print the lines instead
#
# Installing changes no account directory.  To move existing .claude_<name>
# dirs to the shared layout, run migrate.sh afterwards (dry run first).
set -euo pipefail

SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DEST=${CLA_INSTALL_DIR:-$HOME/.local/share/cla}
ZSHRC=${ZDOTDIR:-$HOME}/.zshrc
FILES=(cla.zsh cdx.zsh cla-hook migrate.sh)

link=0 cdx=0 zshrc=1
for arg in "$@"; do
  case $arg in
    --link)     link=1 ;;
    --cdx)      cdx=1 ;;
    --no-zshrc) zshrc=0 ;;
    -h|--help)  sed -n '2,10p' "$0"; exit 0 ;;
    *) printf 'install: unknown option %s\n' "$arg" >&2; exit 2 ;;
  esac
done

command -v zsh >/dev/null || printf 'install: warning: zsh not found; cla and cdx are zsh functions\n' >&2
command -v jq  >/dev/null || printf 'install: warning: jq not found; "cla to" previews and cla-hook need it\n' >&2

mkdir -p -- "$DEST"
for f in "${FILES[@]}"; do
  if (( link )); then
    ln -sfn -- "$SRC/$f" "$DEST/$f"
  else
    install -m "$( [[ $f == *.zsh ]] && echo 644 || echo 755 )" -- "$SRC/$f" "$DEST/$f"
  fi
done
printf 'install: %s %s -> %s\n' "$( (( link )) && echo linked || echo copied )" "${FILES[*]}" "$DEST"

lines=('source "$HOME/.local/share/cla/cla.zsh"')
(( cdx )) && lines+=('source "$HOME/.local/share/cla/cdx.zsh"')
if [[ $DEST != "$HOME/.local/share/cla" ]]; then
  lines=("source \"$DEST/cla.zsh\"")
  (( cdx )) && lines+=("source \"$DEST/cdx.zsh\"")
fi

if (( zshrc )); then
  touch -- "$ZSHRC"
  for l in "${lines[@]}"; do
    name=${l##*/}; name=${name%\"}
    if grep -Eq -- "^[[:space:]]*(source|\.)[[:space:]]+.*cla/${name//./\\.}" "$ZSHRC"; then
      printf 'install: %s already sources %s\n' "$ZSHRC" "$name"
    else
      if [[ -s $ZSHRC && -n $(tail -c 1 -- "$ZSHRC") ]]; then printf '\n' >>"$ZSHRC"; fi
      printf '%s\n' "$l" >>"$ZSHRC"
      printf 'install: added to %s: %s\n' "$ZSHRC" "$l"
    fi
  done
else
  printf 'install: add to %s:\n' "$ZSHRC"
  printf '    %s\n' "${lines[@]}"
fi

cat <<EOF

Next:
  1. Quit every Claude Code session.
  2. $DEST/migrate.sh            # dry run: shows every action
  3. $DEST/migrate.sh --apply    # backs up, then migrates
  4. Open a new shell, run: cla doctor
EOF
