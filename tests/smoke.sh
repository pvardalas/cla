#!/usr/bin/env bash
# tests/smoke.sh -- run migrate.sh, cla and cdx (zsh and bash versions) in a
# throwaway root.  Touches nothing outside a temp dir.  claude and codex are
# replaced by stubs that print their environment and arguments.
#
#   tests/smoke.sh            test every shell that is installed
#   tests/smoke.sh bash       test one shell only
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
export CLA_SKIP_PROC_CHECK=1
unset CLAUDE_CONFIG_DIR CODEX_HOME CLA_CHOICE CLA_PICK

if (( $# )); then SHELLS=("$@"); else
  SHELLS=()
  for s in zsh bash; do command -v "$s" >/dev/null && SHELLS+=("$s"); done
fi

pass=0 fail=0
ok()    { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad()   { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# make_accounts <root>: two Claude accounts with the same settings, one shared skill.
make_accounts() {
  local root=$1 a d
  for a in work home; do
    d=$root/.claude_$a
    mkdir -p "$d/projects/-tmp-demo" "$d/skills/s1"
    printf '{}' >"$d/.credentials.json"; chmod 600 "$d/.credentials.json"
    printf '{"theme":"dark"}\n' >"$d/settings.json"
    printf '{"type":"user","message":{"content":"hello from %s"}}\n' "$a" >"$d/projects/-tmp-demo/$a.jsonl"
    printf 'skill\n' >"$d/skills/s1/SKILL.md"
  done
  ln -s "$root/.claude_work" "$root/.claude"
}

# ------------------------------------------------------------ migrate.sh
ROOT=$TMP/root
mkdir -p "$ROOT"
make_accounts "$ROOT"
: >"$ROOT/.zshrc"
export CLA_ROOT=$ROOT CDX_ROOT=$ROOT

out=$(CLA_SHELL=zsh "$REPO/migrate.sh")
check "migrate: dry run changes nothing" '[[ ! -e $ROOT/.claude_shared && ! -L $ROOT/.claude_work/projects ]]'
check "migrate: dry run says DRY RUN"    '[[ $out == *"DRY RUN"* ]]'

CLA_SHELL=zsh "$REPO/migrate.sh" --apply >/dev/null
check "migrate: projects shared"         '[[ -L $ROOT/.claude_home/projects && -f $ROOT/.claude_shared/projects/-tmp-demo/work.jsonl && -f $ROOT/.claude_shared/projects/-tmp-demo/home.jsonl ]]'
check "migrate: settings.json shared"    '[[ -L $ROOT/.claude_work/settings.json && -f $ROOT/.claude_shared/settings.json ]]'
check "migrate: skills merged"           '[[ -f $ROOT/.claude_shared/skills/s1/SKILL.md ]]'
check "migrate: credentials untouched"   '[[ -f $ROOT/.claude_work/.credentials.json && ! -L $ROOT/.claude_work/.credentials.json ]]'
check "migrate: default = .claude"       '[[ $(<"$ROOT/.claude_shared/default") == work ]]'
check "migrate: .zshrc sources cla.zsh"  'grep -q "cla/cla.zsh" "$ROOT/.zshrc"'
check "migrate: backup created"          'compgen -G "$ROOT/.claude_backup_*" >/dev/null'
out=$(CLA_SHELL=zsh "$REPO/migrate.sh" --apply)
check "migrate: second apply is a no-op" '[[ $out == *"nothing to do"* ]]'

BROOT=$TMP/broot
mkdir -p "$BROOT"
make_accounts "$BROOT"
printf 'alias switch_x="export CLAUDE_CONFIG_DIR=x"\n' >"$BROOT/.bashrc"
CLA_ROOT=$BROOT CLA_SHELL=bash "$REPO/migrate.sh" --apply >/dev/null
check "migrate: .bashrc sources cla.bash" 'grep -q "cla/cla.bash" "$BROOT/.bashrc" && [[ ! -e $BROOT/.zshrc ]]'
check "migrate: old alias commented out"  'grep -q "^# \[cla\] alias switch_x" "$BROOT/.bashrc"'

# ------------------------------------------------------------ fixtures for cla/cdx
# Stubs for claude and codex.
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nprintf "STUB claude CLAUDE_CONFIG_DIR=%%s ARGS=%%s\\n" "$CLAUDE_CONFIG_DIR" "$*"\n' >"$TMP/bin/claude"
printf '#!/bin/sh\nprintf "STUB codex CODEX_HOME=%%s ARGS=%%s\\n" "${CODEX_HOME-}" "$*"\n' >"$TMP/bin/codex"
chmod +x "$TMP/bin/claude" "$TMP/bin/codex"
export PATH=$TMP/bin:$PATH

# A project folder with two transcripts in the shared projects dir.
WD=$TMP/wd
mkdir -p "$WD"
SLUG=${WD//[!A-Za-z0-9]/-}
mkdir -p "$ROOT/.claude_shared/projects/$SLUG" "$ROOT/.claude_shared/last"
printf '{"type":"user","message":{"content":"first prompt A"}}\n' >"$ROOT/.claude_shared/projects/$SLUG/sess-a.jsonl"
printf '{"type":"user","message":{"content":"first prompt B"}}\n' >"$ROOT/.claude_shared/projects/$SLUG/sess-b.jsonl"

# Codex: base account "main" + overlay "alt".
mkdir -p "$ROOT/.codex/sessions" "$ROOT/.codex_alt"
printf 'main\n' >"$ROOT/.codex/.cdx-name"
printf 'model = "x"\n' >"$ROOT/.codex/config.toml"
printf '{"OPENAI_API_KEY":"k"}' >"$ROOT/.codex/auth.json"
printf '{"OPENAI_API_KEY":"k"}' >"$ROOT/.codex_alt/auth.json"
chmod 600 "$ROOT/.codex/auth.json" "$ROOT/.codex_alt/auth.json"
: >"$ROOT/.codex_alt/.cdx-overlay"

# run <shell> <commands>: source both tools in a clean shell and run the commands.
run() {
  local s=$1 cmd=$2
  case $s in
    zsh)  (cd "$WD" && zsh -fc "source '$REPO/cla.zsh'; source '$REPO/cdx.zsh'; $cmd") ;;
    bash) (cd "$WD" && bash --norc --noprofile -c "source '$REPO/cla.bash'; source '$REPO/cdx.bash'; $cmd") ;;
  esac
}

# ------------------------------------------------------------ cla and cdx per shell
for S in "${SHELLS[@]}"; do
  check "$S: cla ls lists both"          '[[ $(run $S "cla ls") == *home*work* ]]'
  check "$S: default adopted"            '[[ $(run $S "echo \$CLAUDE_CONFIG_DIR") == "$ROOT/.claude_work" ]]'
  check "$S: cla ls marks current"       '[[ $(run $S "cla ls") == *"*d work"* ]]'
  check "$S: cla use switches"           '[[ $(run $S "cla use home >/dev/null; cla path") == "$ROOT/.claude_home" ]]'
  check "$S: unknown account rejected"   '! run $S "cla use nope" 2>/dev/null'
  check "$S: bad name rejected"          '! run $S "cla use a/b" 2>/dev/null'
  check "$S: cla doctor clean"           '[[ $(run $S "cla doctor") == *"cla doctor: clean"* ]]'
  check "$S: cla <acct> runs claude"     '[[ $(run $S "cla home --version") == "STUB claude CLAUDE_CONFIG_DIR=$ROOT/.claude_home ARGS=--version" ]]'
  check "$S: cla to (explicit session)"  '[[ $(run $S "CLA_CHOICE=c cla to home sess-a" 2>/dev/null) == "STUB claude CLAUDE_CONFIG_DIR=$ROOT/.claude_home ARGS=--resume sess-a --fork-session -n handover->home" ]]'
  check "$S: cla to picks next account"  '[[ $(run $S "CLA_CHOICE=c CLA_PICK=sess-b cla to" 2>/dev/null) == *".claude_home ARGS=--resume sess-b --fork-session"* ]]'
  check "$S: cla to compact"             '[[ $(run $S "CLA_CHOICE=k CLA_PICK=sess-a cla to home" 2>/dev/null) == *"handover->home /compact" ]]'
  check "$S: cla to uses hook record"    '[[ $(run $S "echo sess-b >\"\$CLA_ROOT/.claude_shared/last/\$\$\"; CLA_CHOICE=c cla to home" 2>&1) == *"recorded by the SessionStart hook"*"ARGS=--resume sess-b"* ]]'
  check "$S: cla to shows first prompt"  '[[ $(run $S "CLA_CHOICE=q cla to home sess-a" 2>&1) == *"first prompt: first prompt A"*"nothing launched"* ]]'
  check "$S: cla to refuses self"        '! run $S "CLA_CHOICE=c cla to work" 2>/dev/null'
  check "$S: cla _hook records id"       'run $S "echo {\\\"session_id\\\":\\\"hk-1\\\"} | cla _hook; cat \"\$CLA_ROOT/.claude_shared/last/\$\$\"" | grep -qx hk-1'
  check "$S: cdx ls"                     '[[ $(run $S "cdx ls") == *"main"*"base"*"api-key"*"alt"*"overlay"* ]]'
  check "$S: cdx <acct> runs codex"      '[[ $(run $S "cdx alt --version") == "STUB codex CODEX_HOME=$ROOT/.codex_alt ARGS=--version" ]]'
  check "$S: cdx links shared entries"   '[[ -L $ROOT/.codex_alt/config.toml && -L $ROOT/.codex_alt/sessions && ! -L $ROOT/.codex_alt/auth.json ]]'
  check "$S: cdx doctor clean"           '[[ $(run $S "cdx doctor") == *"cdx doctor: clean"* ]]'
  check "$S: cdx use / path"             '[[ $(run $S "cdx use alt >/dev/null; cdx path") == "$ROOT/.codex_alt" ]]'
  check "$S: cdx to next account"        '[[ $(run $S "cdx to --last" 2>/dev/null) == "STUB codex CODEX_HOME=$ROOT/.codex_alt ARGS=resume --last" ]]'
done

# ------------------------------------------------------------ zsh and bash agree
if [[ " ${SHELLS[*]} " == *" zsh "* && " ${SHELLS[*]} " == *" bash "* ]]; then
  for c in "cla ls" "cla doctor" "cla help" "cla path work" "cla use nope" \
           "CLA_CHOICE=q cla to home sess-a" "cla to home x y z" \
           "cdx ls" "cdx doctor" "cdx help" "cdx sync"; do
    a=$(run zsh "$c" 2>&1; echo "rc=$?")
    b=$(run bash "$c" 2>&1; echo "rc=$?")
    if [[ $a == "$b" ]]; then ok "same output: $c"
    else bad "same output: $c"; diff <(printf '%s\n' "$a") <(printf '%s\n' "$b") | sed 's/^/     /' || true; fi
  done
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
