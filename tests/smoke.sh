#!/usr/bin/env bash
# tests/smoke.sh -- run migrate.sh and cla in a throwaway CLA_ROOT.
# Touches nothing outside a temp dir.  Needs zsh; claude is not run.
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ROOT=$(mktemp -d)
trap 'rm -rf -- "$ROOT"' EXIT
export CLA_ROOT=$ROOT CLA_SKIP_PROC_CHECK=1
unset CLAUDE_CONFIG_DIR

pass=0 fail=0
ok()   { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# Two accounts with the same settings, separate transcripts, one shared skill.
for a in work home; do
  d=$ROOT/.claude_$a
  mkdir -p "$d/projects/-tmp-demo" "$d/skills/s1"
  printf '{}' >"$d/.credentials.json"; chmod 600 "$d/.credentials.json"
  printf '{"theme":"dark"}\n' >"$d/settings.json"
  printf '{"type":"user","message":{"content":"hello from %s"}}\n' "$a" >"$d/projects/-tmp-demo/$a.jsonl"
  printf 'skill\n' >"$d/skills/s1/SKILL.md"
done
ln -s "$ROOT/.claude_work" "$ROOT/.claude"
: >"$ROOT/.zshrc"

out=$("$REPO/migrate.sh")
check "dry run changes nothing" '[[ ! -e $ROOT/.claude_shared && ! -L $ROOT/.claude_work/projects ]]'
check "dry run says DRY RUN"     '[[ $out == *"DRY RUN"* ]]'

"$REPO/migrate.sh" --apply >/dev/null
check "projects shared"          '[[ -L $ROOT/.claude_home/projects && -f $ROOT/.claude_shared/projects/-tmp-demo/work.jsonl && -f $ROOT/.claude_shared/projects/-tmp-demo/home.jsonl ]]'
check "settings.json shared"     '[[ -L $ROOT/.claude_work/settings.json && -f $ROOT/.claude_shared/settings.json ]]'
check "skills merged"            '[[ -f $ROOT/.claude_shared/skills/s1/SKILL.md ]]'
check "credentials untouched"    '[[ -f $ROOT/.claude_work/.credentials.json && ! -L $ROOT/.claude_work/.credentials.json ]]'
check "default = .claude target" '[[ $(<"$ROOT/.claude_shared/default") == work ]]'
check "zshrc source line added"  'grep -q "cla/cla.zsh" "$ROOT/.zshrc"'
check "backup created"           'compgen -G "$ROOT/.claude_backup_*" >/dev/null'

out=$("$REPO/migrate.sh" --apply)
check "second apply is a no-op"  '[[ $out == *"nothing to do"* ]]'

zrun() { zsh -fc "source '$REPO/cla.zsh'; $1"; }
check "cla ls lists both"        '[[ $(zrun "cla ls") == *home*work* ]]'
check "default adopted"          '[[ $(zrun "print -r -- \$CLAUDE_CONFIG_DIR") == "$ROOT/.claude_work" ]]'
check "cla use switches"         '[[ $(zrun "cla use home >/dev/null; cla path") == "$ROOT/.claude_home" ]]'
check "unknown account rejected" '! zrun "cla use nope" 2>/dev/null'
check "cla doctor clean"        '[[ $(zrun "cla doctor") == *"cla doctor: clean"* ]]'

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
