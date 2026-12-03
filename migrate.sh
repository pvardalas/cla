#!/usr/bin/env bash
# migrate.sh -- one-time migration of Claude Code account dirs to the shared
# layout used by cla.zsh / cla.bash.
#
#   migrate.sh            dry run: print every action, change nothing
#   migrate.sh --apply    do it
#
# CLA_ROOT (default $HOME) is the directory holding .claude_<name> account dirs.
# CLA_SHELL (zsh or bash; default: the name of $SHELL) picks the rc file that
# step 6 edits: ~/.zshrc or ~/.bashrc.  Any other shell: step 6 is skipped.
# CLA_SKIP_PROC_CHECK=1 skips the running-claude check (sandbox tests only).
#
# How it runs: a silent rehearsal pass (same code, nothing executed) first.  It
# aborts on precondition problems and tells whether there is anything to do at
# all.  Only then does the visible pass run (printing, or executing with
# --apply).  A second --apply after success finds nothing to do and creates no
# backup directory.
set -euo pipefail
set -o errtrace
export LC_ALL=C
shopt -s nullglob

# Sharing tiers.  Keep these two arrays identical to the ones in cla.zsh and cla.bash.
#   CORE   always shared.
#   CONFIG shared unless the account dir contains the marker file .cla-own-config.
CLA_CORE=(projects file-history)
CLA_CONFIG=(settings.json CLAUDE.md RTK.md skills plugins keybindings.json agents commands rules hooks)

ROOT=${CLA_ROOT:-$HOME}
[[ $ROOT == / ]] || ROOT=${ROOT%/}
SHARED="$ROOT/.claude_shared"

# Shell whose rc file step 6 edits.
RC_SH=${CLA_SHELL:-${SHELL:-}}
RC_SH=${RC_SH##*/}
case $RC_SH in
  zsh)  RC_FILE="$ROOT/.zshrc" ;;
  bash) RC_FILE="$ROOT/.bashrc" ;;
  *)    RC_SH="" RC_FILE="" ;;
esac

APPLY=0
DRY=1          # 1: nothing is executed
QUIET=0        # 1: nothing is printed (rehearsal pass)
PENDING=0      # set after the rehearsal: is there anything to change?
NMUT=0         # number of mutating actions seen in this pass
BACKUP=""      # backup dir of this pass
BACKUP_PATH="" # chosen once in main
LOGFILE=""
EFF="" MT="" CPATH="" FMT=""
PROBLEMS=()
ACCOUNTS=() ORDER=() GROUP=() SUMMARY=() OTHER_STRAYS=()
declare -A VDEST=() ORIGIN=() VDIRS=() VCONF=() OWN=()
T_MOVED=0 T_IDENT=0 T_PREFIX=0 T_CONF=0

trap 'printf "migrate: ERROR at line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

# ------------------------------------------------------------ output / actions

say()  { if (( QUIET )); then return 0; fi
         printf '%s\n' "$*"
         if [[ -n $LOGFILE ]]; then printf '%s\n' "$*" >>"$LOGFILE"; fi; }
warn() { say "WARNING: $*"; }
die()  { printf 'migrate: ERROR: %s\n' "$*" >&2; exit 1; }

fmt() {  # FMT = shell-quoted command line
  local a q
  FMT=""
  for a in "$@"; do printf -v q '%q' "$a"; FMT+="$q "; done
  FMT=${FMT% }
}

# Fail closed: every absolute path handed to a mutating command must live under
# $ROOT and contain no '..' component.  Checked in the rehearsal pass too.
guard_paths() {
  local a
  for a in "$@"; do
    case $a in
      /*)
        case $a in "$ROOT"/*) ;; *) die "refusing to touch $a: outside $ROOT" ;; esac
        case "/$a/" in */../*) die "refusing to touch $a: '..' component" ;; esac
        ;;
    esac
  done
}

# act <cmd...>: every mutation goes through here.  Printed always (unless quiet),
# executed only in the real pass.
act() {
  guard_paths "$@"
  NMUT=$((NMUT + 1))
  if (( ! QUIET )); then fmt "$@"; say "  + $FMT"; fi
  if (( ! DRY )); then "$@"; fi
}

# rmdir that refuses to continue when something is left in the directory.
act_rmdir() {
  guard_paths "$1"
  NMUT=$((NMUT + 1))
  if (( ! QUIET )); then fmt rmdir -- "$1"; say "  + $FMT"; fi
  if (( ! DRY )); then
    rmdir -- "$1" || die "cannot rmdir $1: something is left in it; stopping (nothing was deleted)"
  fi
}

write_default()        { printf '%s\n' "$1" >"$2"; }
rc_comment_out() {
  sed -i --follow-symlinks -E \
    -e 's/^(alias switch_[A-Za-z0-9_-]+=.*CLAUDE_CONFIG_DIR.*)$/# [cla] \1/' \
    -e 's/^(switch_[A-Za-z0-9_-]+[[:space:]]*)$/# [cla] \1/' -- "$1"
}
rc_append_source() {  # rc_append_source <rc file> <zsh|bash>
  if [[ -s $1 && -n $(tail -c 1 -- "$1") ]]; then printf '\n' >>"$1"; fi
  # shellcheck disable=SC2016  # $HOME must stay literal in the rc file
  printf 'source "$HOME/.local/share/cla/cla.%s"\n' "$2" >>"$1"
}

# ensure_dir <path> [mode]: mkdir -p once; a virtual record in dry/rehearsal.
ensure_dir() {
  local p=$1 m=${2:-} q
  if [[ -d $p ]]; then return 0; fi
  if [[ -n ${VDIRS[$p]+x} ]]; then return 0; fi
  if [[ -e $p || -L $p ]]; then die "$p exists but is not a directory"; fi
  if [[ -n $m ]]; then act mkdir -p -m "$m" -- "$p"; else act mkdir -p -- "$p"; fi
  if (( DRY )); then   # record the dir and its parents (below $ROOT) as existing
    q=$p
    while [[ $q != "$ROOT" && $q == "$ROOT"/* ]]; do VDIRS[$q]=1; q=${q%/*}; done
  fi
}

# eff_dest <key> <real path>: EFF = the file/dir that is (or, in a dry run,
# would be) at the destination right now; empty if none.
eff_dest() {
  if [[ -n ${VDEST[$1]+x} ]]; then EFF=${VDEST[$1]}
  elif [[ -e $2 || -L $2 ]]; then EFF=$2
  else EFF=""; fi
}

# conflict_path <origin-account> <item> <relpath>: CPATH, never an existing path.
conflict_path() {
  local base="$SHARED/conflicts/$1/$2/$3" n=0
  CPATH=$base
  while [[ -e $CPATH || -L $CPATH || -n ${VCONF[$CPATH]+x} ]]; do
    n=$((n + 1)); CPATH="$base.$n"
  done
  if (( DRY )); then VCONF[$CPATH]=1; fi
}

mtime_ns() { local t; t=$(stat -c '%.9Y' -- "$1"); MT=${t/./}; }

newest_ns() {  # newest mtime (ns) of anything non-directory under $1; 0 if none
  local t
  t=$(find -P "$1" ! -type d -exec stat -c '%.9Y' -- {} + 2>/dev/null | tr -d . | sort -n | tail -n 1) || true
  printf '%s' "${t:-0}"
}

is_link_to() {  # true if $1 is a symlink that resolves to $2
  [[ -L $1 ]] || return 1
  [[ $(realpath -m -- "$1") == "$(realpath -m -- "$2")" ]]
}

is_file_item() { case $1 in settings.json|CLAUDE.md|RTK.md|keybindings.json) return 0 ;; *) return 1 ;; esac; }

in_accounts() { local x; for x in "${ACCOUNTS[@]}"; do if [[ $x == "$1" ]]; then return 0; fi; done; return 1; }
in_group()    { local x; for x in "${GROUP[@]+"${GROUP[@]}"}"; do if [[ $x == "$1" ]]; then return 0; fi; done; return 1; }

# Identical = same content, same modes, same symlink targets, same names.
entries_identical() {
  local a=$1 b=$2 la lb
  if [[ -L $a || -L $b ]]; then
    [[ -L $a && -L $b ]] || return 1
    [[ $(readlink -- "$a") == "$(readlink -- "$b")" ]]; return
  fi
  if [[ -f $a && -f $b ]]; then
    cmp -s -- "$a" "$b" || return 1
    [[ $(stat -c %a -- "$a") == "$(stat -c %a -- "$b")" ]]; return
  fi
  if [[ -d $a && -d $b ]]; then
    diff -rq -- "$a" "$b" >/dev/null 2>&1 || return 1
    la=$(cd "$a" && find -P . -printf '%P\t%y\t%m\t%l\n' | sort)
    lb=$(cd "$b" && find -P . -printf '%P\t%y\t%m\t%l\n' | sort)
    [[ $la == "$lb" ]]; return
  fi
  return 1
}

# ------------------------------------------------------------------ discovery

discover() {
  local d n
  ACCOUNTS=()
  for d in "$ROOT"/.claude_*; do
    if [[ -L $d || ! -d $d ]]; then continue; fi
    n=${d##*/.claude_}
    if [[ ! $n =~ ^[A-Za-z0-9-]+$ ]]; then continue; fi
    if [[ $n == shared ]]; then continue; fi
    if [[ -e $d/.credentials.json || -e $d/.claude.json ]]; then ACCOUNTS+=("$n"); fi
  done
}

claude_link_acct() {  # prints the account $ROOT/.claude points to
  local l="$ROOT/.claude" t a
  [[ -L $l ]] || return 1
  t=$(realpath -e -- "$l" 2>/dev/null) || return 1
  for a in "${ACCOUNTS[@]}"; do
    if [[ $(realpath -- "$ROOT/.claude_$a") == "$t" ]]; then printf '%s' "$a"; return 0; fi
  done
  return 1
}

compute_order() {  # the account .claude points to goes first, then the rest
  local first="" a
  ORDER=()
  if first=$(claude_link_acct); then ORDER+=("$first"); fi
  for a in "${ACCOUNTS[@]}"; do
    if [[ $a != "$first" ]]; then ORDER+=("$a"); fi
  done
}

# ------------------------------------------------------------- step 0: checks

precheck() {
  local dev_ref d a item p dv
  PROBLEMS=()
  if [[ ${CLA_SKIP_PROC_CHECK:-0} != 1 ]]; then
    if ! command -v pgrep >/dev/null 2>&1; then
      PROBLEMS+=("pgrep not found: cannot verify that no claude process is running")
    elif pgrep -x claude >/dev/null 2>&1; then
      PROBLEMS+=("a 'claude' process is running (pgrep -x claude): quit every Claude Code session first")
    fi
  fi
  dev_ref=$(stat -L -c %d -- "$ROOT")
  if [[ -e $SHARED ]]; then
    if [[ ! -d $SHARED ]]; then PROBLEMS+=("$SHARED exists but is not a directory"); fi
    dv=$(stat -L -c %d -- "$SHARED")
    if [[ $dv != "$dev_ref" ]]; then PROBLEMS+=("$SHARED is on a different filesystem than $ROOT"); fi
  fi
  for a in "${ACCOUNTS[@]}"; do
    d="$ROOT/.claude_$a"
    dv=$(stat -L -c %d -- "$d")
    if [[ $dv != "$dev_ref" ]]; then PROBLEMS+=("$d is not on the same filesystem as $SHARED"); fi
    for item in "${CLA_CORE[@]}" "${CLA_CONFIG[@]}"; do
      p="$d/$item"
      if [[ -e $p && ! -L $p ]]; then
        dv=$(stat -c %d -- "$p")
        if [[ $dv != "$dev_ref" ]]; then PROBLEMS+=("$p is not on the same filesystem as $SHARED"); fi
      fi
    done
  done
}

# Anything other than regular files and directories inside a CORE tree (symlinks,
# sockets, ...) is not handled: stop before changing anything.
prescan() {
  local a item p e bad=0
  for a in "${ACCOUNTS[@]}"; do
    for item in "${CLA_CORE[@]}"; do
      p="$ROOT/.claude_$a/$item"
      if [[ ! -d $p || -L $p ]]; then continue; fi
      while IFS= read -r -d '' e; do
        printf 'migrate: unsupported entry (not a regular file or directory): %s\n' "$e" >&2
        bad=1
      done < <(find -P "$p" -mindepth 1 ! -type f ! -type d -print0)
    done
  done
  if (( bad )); then die "resolve the entries listed above (nothing was changed)"; fi
}

# ------------------------------------------------------------------ 1: backup

step_backup() {
  local a src item p
  if (( ! PENDING )); then return 0; fi
  say "== step 1: backup -> $BACKUP"
  # cp -al makes hardlinks: they protect the backup against the later moves and
  # deletes, NOT against in-place appends to a transcript.  That is why step 0
  # refuses to run while any claude process exists.  Credentials are not copied.
  act mkdir -m 700 -- "$BACKUP"
  if (( ! DRY )); then LOGFILE="$BACKUP/migrate.log"; fi
  for a in "${ACCOUNTS[@]}"; do
    src="$ROOT/.claude_$a"
    act mkdir -p -- "$BACKUP/$a"
    for item in "${CLA_CORE[@]}"; do
      p="$src/$item"
      if [[ -d $p && ! -L $p ]]; then act cp -al -- "$p" "$BACKUP/$a/$item"; fi
    done
    for item in "${CLA_CONFIG[@]}"; do
      p="$src/$item"
      if ! is_file_item "$item"; then continue; fi
      if [[ -f $p ]] && ! is_link_to "$p" "$SHARED/$item"; then act cp -pL -- "$p" "$BACKUP/$a/$item"; fi
    done
  done
  if [[ -n $RC_FILE && -f $RC_FILE ]]; then act cp -pL -- "$RC_FILE" "$BACKUP/${RC_FILE##*/.}"; fi
}

# ----------------------------------------------------- 2, 3: merge CORE trees

# merge_tree <item> <account>
merge_tree() {
  local item=$1 acct=$2
  local src="$ROOT/.claude_$acct/$item" dst="$SHARED/$item"
  local moved=0 ident=0 prefix=0 conf=0
  local f rel key d sf se mt_src mt_eff origin line
  local -a dirs

  if [[ -L $src ]]; then
    if is_link_to "$src" "$dst"; then say "  $item[$acct]: already the right symlink, skipped"
    else warn "$src is a symlink to somewhere else; left alone (cla doctor will flag it)"; fi
    return 0
  fi
  if [[ ! -e $src ]]; then
    ensure_dir "$SHARED" 700
    ensure_dir "$dst" 700
    say "  $item[$acct]: absent, linking"
    act ln -s -T -- "$dst" "$src"
    return 0
  fi
  if [[ ! -d $src ]]; then warn "$src is not a directory; left alone"; return 0; fi

  ensure_dir "$SHARED" 700
  ensure_dir "$dst" 700
  while IFS= read -r -d '' f; do
    rel=${f#"$src"/}
    key="$item:$rel"
    d="$dst/$rel"
    eff_dest "$key" "$d"

    if [[ -z $EFF ]]; then                                  # destination missing: move
      ensure_dir "${d%/*}"
      act mv -T -- "$f" "$d"
      moved=$((moved + 1))
      if (( DRY )); then VDEST[$key]=$f; fi
      ORIGIN[$key]=$acct
      continue
    fi
    if [[ -L $EFF || ! -f $EFF ]]; then                     # type clash: keep what is there
      conflict_path "$acct" "$item" "$rel"
      ensure_dir "${CPATH%/*}"
      say "  CONFLICT $item/$rel [$acct]: destination is not a regular file; incoming copy -> $CPATH"
      act mv -T -- "$f" "$CPATH"
      conf=$((conf + 1))
      continue
    fi
    if cmp -s -- "$f" "$EFF"; then                          # identical: drop the source
      act rm -f -- "$f"
      ident=$((ident + 1))
      continue
    fi
    sf=$(stat -c %s -- "$f")
    se=$(stat -c %s -- "$EFF")
    if (( sf < se )) && cmp -s -n "$sf" -- "$f" "$EFF"; then   # source is a prefix of dest
      act rm -f -- "$f"
      prefix=$((prefix + 1))
      continue
    fi
    if (( se < sf )) && cmp -s -n "$se" -- "$EFF" "$f"; then   # dest is a prefix of source
      act mv -f -T -- "$f" "$d"
      prefix=$((prefix + 1))
      if (( DRY )); then VDEST[$key]=$f; fi
      ORIGIN[$key]=$acct
      continue
    fi
    mtime_ns "$f";    mt_src=$MT                            # real conflict: newer wins
    mtime_ns "$EFF";  mt_eff=$MT
    if (( mt_src > mt_eff )); then
      origin=${ORIGIN[$key]:-shared}
      conflict_path "$origin" "$item" "$rel"
      ensure_dir "${CPATH%/*}"
      say "  CONFLICT $item/$rel: newer copy from $acct kept; older copy (from $origin) -> $CPATH"
      act mv -T -- "$d" "$CPATH"
      act mv -T -- "$f" "$d"
      if (( DRY )); then VDEST[$key]=$f; fi
      ORIGIN[$key]=$acct
    else
      conflict_path "$acct" "$item" "$rel"
      ensure_dir "${CPATH%/*}"
      say "  CONFLICT $item/$rel: copy already at destination is newer or equal; $acct's copy -> $CPATH"
      act mv -T -- "$f" "$CPATH"
    fi
    conf=$((conf + 1))
  done < <(find -P "$src" -type f -print0 | sort -z)

  # The source tree must now be empty: rmdir only, deepest first.
  mapfile -d '' -t dirs < <(find -P "$src" -depth -type d -print0)
  if [[ ${#dirs[@]} -eq 0 || ${dirs[${#dirs[@]}-1]} != "$src" ]]; then die "could not list the directories of $src; stopping"; fi
  for d in "${dirs[@]}"; do act_rmdir "$d"; done
  act ln -s -T -- "$dst" "$src"

  T_MOVED=$((T_MOVED + moved)); T_IDENT=$((T_IDENT + ident))
  T_PREFIX=$((T_PREFIX + prefix)); T_CONF=$((T_CONF + conf))
  printf -v line '%-12s %-10s moved=%d identical=%d prefix-superseded=%d conflicts=%d' \
    "$item" "$acct" "$moved" "$ident" "$prefix" "$conf"
  SUMMARY+=("$line")
  say "  $line"
}

step_merge_core() {
  local n=2 item a
  for item in "${CLA_CORE[@]}"; do
    say "== step $n: merge $item into $SHARED/$item"
    for a in "${ORDER[@]}"; do merge_tree "$item" "$a"; done
    n=$((n + 1))
  done
}

# ----------------------------------------------------------- 4: CONFIG tier

compute_group() {
  local a f h cnt best_hash="" best_count=0
  local -A hash_of=() count_of=()
  GROUP=()
  for a in "${ORDER[@]}"; do
    if [[ -e $ROOT/.claude_$a/.cla-own-config ]]; then OWN[$a]=1; continue; fi
    f="$ROOT/.claude_$a/settings.json"
    if [[ ! -f $f ]]; then
      # An interrupted earlier --apply may have moved this account's settings.json
      # to the shared dir without linking it back yet: count it as the shared copy.
      if [[ -f $SHARED/settings.json ]]; then f="$SHARED/settings.json"; else continue; fi
    fi
    h=$(sha256sum -- "$f" | cut -d' ' -f1)
    hash_of[$a]=$h
    count_of[$h]=$(( ${count_of[$h]:-0} + 1 ))
  done
  # largest identical set; ties -> the set holding the earliest account in ORDER
  # (ORDER starts with the account $ROOT/.claude points to).
  for a in "${ORDER[@]}"; do
    if [[ -z ${hash_of[$a]+x} ]]; then continue; fi
    h=${hash_of[$a]}
    cnt=${count_of[$h]}
    if (( cnt > best_count )); then best_count=$cnt; best_hash=$h; fi
  done
  for a in "${ORDER[@]}"; do
    if [[ -n ${hash_of[$a]+x} && ${hash_of[$a]} == "$best_hash" ]]; then GROUP+=("$a"); fi
  done
}

# Link members that lack the item once the shared copy exists.
link_absent() {  # link_absent <item> <key> <shared path>
  local item=$1 key=$2 s=$3 a p
  eff_dest "$key" "$s"
  if [[ -z $EFF ]]; then return 0; fi
  for a in "${GROUP[@]}"; do
    p="$ROOT/.claude_$a/$item"
    if [[ ! -e $p && ! -L $p ]]; then
      say "  $item[$a]: absent, linking to shared"
      act ln -s -T -- "$s" "$p"
    fi
  done
}

config_file_item() {
  local item=$1 a p s="$SHARED/$item" key="cfg:$item"
  for a in "${GROUP[@]}"; do
    p="$ROOT/.claude_$a/$item"
    if [[ -L $p ]]; then
      if ! is_link_to "$p" "$s"; then warn "$p is a symlink to somewhere else; left alone"; fi
      continue
    fi
    if [[ ! -e $p ]]; then continue; fi
    if [[ ! -f $p ]]; then warn "$p is not a regular file; left alone"; continue; fi
    eff_dest "$key" "$s"
    if [[ -z $EFF ]]; then
      ensure_dir "$SHARED" 700
      say "  $item: $a's copy becomes the shared one"
      act mv -T -- "$p" "$s"
      if (( DRY )); then VDEST[$key]=$p; fi
      act ln -s -T -- "$s" "$p"
    elif cmp -s -- "$p" "$EFF"; then
      say "  $item[$a]: identical to the shared copy, replacing with a link"
      act ln -sf -T -- "$s" "$p"
    else
      warn "$item[$a] differs from the shared copy: kept in place, NOT linked"
    fi
  done
  link_absent "$item" "$key" "$s"
}

config_dir_item() {
  local item=$1 a p s="$SHARED/$item" e name key d mt_src mt_eff origin line
  local moved ident conf
  for a in "${GROUP[@]}"; do
    p="$ROOT/.claude_$a/$item"
    if [[ -L $p ]]; then
      if ! is_link_to "$p" "$s"; then warn "$p is a symlink to somewhere else; left alone"; fi
      continue
    fi
    if [[ ! -e $p ]]; then continue; fi
    if [[ ! -d $p ]]; then warn "$p is not a directory; left alone"; continue; fi
    moved=0; ident=0; conf=0
    ensure_dir "$SHARED" 700
    ensure_dir "$s"
    while IFS= read -r -d '' e; do
      name=${e##*/}
      key="$item:$name"
      d="$s/$name"
      eff_dest "$key" "$d"
      if [[ -z $EFF ]]; then
        act mv -T -- "$e" "$d"
        moved=$((moved + 1))
        if (( DRY )); then VDEST[$key]=$e; fi
        ORIGIN[$key]=$a
      elif entries_identical "$e" "$EFF"; then
        # "drop": parked in the backup dir instead of deleted (no recursive delete here)
        ensure_dir "$BACKUP/$a/dropped/$item"
        act mv -T -- "$e" "$BACKUP/$a/dropped/$item/$name"
        ident=$((ident + 1))
      else
        mt_src=$(newest_ns "$e")
        mt_eff=$(newest_ns "$EFF")
        if (( mt_src > mt_eff )); then
          origin=${ORIGIN[$key]:-shared}
          conflict_path "$origin" "$item" "$name"
          ensure_dir "${CPATH%/*}"
          say "  CONFLICT $item/$name: newer entry from $a kept; older entry (from $origin) -> $CPATH"
          act mv -T -- "$d" "$CPATH"
          act mv -T -- "$e" "$d"
          if (( DRY )); then VDEST[$key]=$e; fi
          ORIGIN[$key]=$a
        else
          conflict_path "$a" "$item" "$name"
          ensure_dir "${CPATH%/*}"
          say "  CONFLICT $item/$name: entry already at destination is newer or equal; $a's entry -> $CPATH"
          act mv -T -- "$e" "$CPATH"
        fi
        conf=$((conf + 1))
      fi
    done < <(find -P "$p" -mindepth 1 -maxdepth 1 -print0 | sort -z)
    act_rmdir "$p"
    act ln -s -T -- "$s" "$p"
    if (( DRY )); then VDEST[$item]=$s; fi    # the shared dir will exist (used by link_absent)
    printf -v line '%-12s %-10s moved=%d identical=%d conflicts=%d' "$item" "$a" "$moved" "$ident" "$conf"
    SUMMARY+=("$line")
    say "  $line"
  done
  link_absent "$item" "$item" "$s"
}

config_plugins() {
  local a p s="$SHARED/plugins" cand g f c m n best="" bestc=-1 bestm=-1 refs=""
  local -a reals=()
  for a in "${GROUP[@]}"; do
    p="$ROOT/.claude_$a/plugins"
    if [[ -L $p ]]; then
      if ! is_link_to "$p" "$s"; then warn "$p is a symlink to somewhere else; left alone"; fi
      continue
    fi
    if [[ ! -e $p ]]; then continue; fi
    if [[ ! -d $p ]]; then warn "$p is not a directory; left alone"; continue; fi
    reals+=("$a")
  done
  if (( ${#reals[@]} )); then
    eff_dest plugins "$s"
    if [[ -z $EFF ]]; then
      # one source account, wholesale: most referenced .claude_<name>/ path in the
      # group's installed_plugins.json; tie or none -> newest installed_plugins.json.
      for cand in "${reals[@]}"; do
        c=0
        for g in "${GROUP[@]}"; do
          f="$ROOT/.claude_$g/plugins/installed_plugins.json"
          if [[ ! -f $f ]]; then continue; fi
          n=$( { grep -oF -- "/.claude_$cand/" "$f" || true; } | wc -l )
          c=$((c + n))
        done
        f="$ROOT/.claude_$cand/plugins/installed_plugins.json"
        m=0
        if [[ -f $f ]]; then mtime_ns "$f"; m=$MT; fi
        refs+=" $cand=$c"
        if (( c > bestc || (c == bestc && m > bestm) )); then best=$cand; bestc=$c; bestm=$m; fi
      done
      say "  plugins: source account is $best (references to .claude_<name>/:$refs)"
      ensure_dir "$SHARED" 700
      act mv -T -- "$ROOT/.claude_$best/plugins" "$s"
      if (( DRY )); then VDEST[plugins]="$ROOT/.claude_$best/plugins"; fi
      act ln -s -T -- "$s" "$ROOT/.claude_$best/plugins"
    fi
    for a in "${reals[@]}"; do
      if [[ $a == "$best" ]]; then continue; fi
      say "  plugins[$a]: not merged; whole dir parked in the backup, linking to shared"
      ensure_dir "$BACKUP/$a"
      act mv -T -- "$ROOT/.claude_$a/plugins" "$BACKUP/$a/plugins"
      act ln -s -T -- "$s" "$ROOT/.claude_$a/plugins"
    done
  fi
  link_absent plugins plugins "$s"
}

step_config() {
  local a item
  say "== step 4: CONFIG tier"
  compute_group
  if (( ${#GROUP[@]} == 0 )); then
    warn "no unmarked account has a settings.json: no canonical group, no CONFIG item will be shared"
  else
    say "  canonical group (identical settings.json): ${GROUP[*]}"
  fi
  for a in "${ORDER[@]}"; do
    if [[ -n ${OWN[$a]+x} ]]; then continue; fi
    if ! in_group "$a"; then
      say "  $a: settings.json differs or is missing -> own-config (marker, CONFIG items untouched)"
      act touch -- "$ROOT/.claude_$a/.cla-own-config"
      OWN[$a]=1
    fi
  done
  if (( ${#GROUP[@]} == 0 )); then return 0; fi
  for item in "${CLA_CONFIG[@]}"; do
    if [[ $item == plugins ]]; then config_plugins
    elif is_file_item "$item"; then config_file_item "$item"
    else config_dir_item "$item"; fi
  done
}

# ------------------------------------------------------------ 5: stray links

step_strays() {
  local a d e name t
  local -A acct_real=()
  say "== step 5: stray symlinks inside account dirs"
  OTHER_STRAYS=()
  for a in "${ACCOUNTS[@]}"; do acct_real["$(realpath -- "$ROOT/.claude_$a")"]=1; done
  for a in "${ACCOUNTS[@]}"; do
    d="$ROOT/.claude_$a"
    while IFS= read -r -d '' e; do
      name=${e##*/}
      t=$(realpath -e -- "$e" 2>/dev/null) || t=""
      if [[ -z $t || -z ${acct_real[$t]+x} ]]; then continue; fi
      if [[ $name == .claude || $name == .claude_* ]]; then
        if [[ -L $e ]]; then
          say "  stray: $e -> $t"
          act rm -- "$e"
        fi
      else
        OTHER_STRAYS+=("$e -> $t")
      fi
    done < <(find -P "$d" -mindepth 1 -maxdepth 1 -type l -print0 | sort -z)
  done
}

# ------------------------------------------------- 6: shell rc file

step_rc() {
  local z=$RC_FILE hits m
  local re1='^alias switch_[A-Za-z0-9_-]+=.*CLAUDE_CONFIG_DIR' re2='^switch_[A-Za-z0-9_-]+[[:space:]]*$'
  if [[ -z $z ]]; then
    say "== step 6: shell rc file"
    say "  login shell is neither zsh nor bash (set CLA_SHELL=zsh|bash to choose); skipped"
    return 0
  fi
  say "== step 6: $z"
  if [[ ! -f $z ]]; then say "  not found, skipped"; return 0; fi
  hits=$(grep -nE -e "$re1" -e "$re2" -- "$z" || true)
  if [[ -n $hits ]]; then
    while IFS= read -r m; do say "  comment out  $m"; done <<<"$hits"
    act rc_comment_out "$z"
  fi
  if ! grep -Eq -- "^[[:space:]]*(source|\\.)[[:space:]]+.*cla/cla\\.$RC_SH" "$z"; then
    say "  append the source line for cla.$RC_SH"
    act rc_append_source "$z" "$RC_SH"
  fi
}

# --------------------------------------------------------------- 7: default

step_default() {
  local f="$SHARED/default" want cur=""
  say "== step 7: default account"
  if ! want=$(claude_link_acct); then want=${ACCOUNTS[0]}; fi
  if [[ -f $f ]]; then cur=$(head -n 1 -- "$f" | tr -d '[:space:]'); fi
  if [[ -n $cur ]] && in_accounts "$cur"; then
    say "  already set to '$cur', left as is"
    return 0
  fi
  ensure_dir "$SHARED" 700
  say "  default = $want"
  act write_default "$want" "$f"
}

# -------------------------------------------------------- 8: report + summary

report_cleanup() {
  local e name n any=0
  say "== manual cleanup candidates (report only; nothing is done to these)"
  for e in "$ROOT"/.claude-*; do any=1; say "  $e   (hyphenated .claude-*)"; done
  if [[ -e $ROOT/.claude.json || -L $ROOT/.claude.json ]]; then
    any=1; say "  $ROOT/.claude.json   (top level, outside any account dir)"
  fi
  for e in "$ROOT"/.claude*; do
    name=${e##*/}
    if [[ -L $e || ! -d $e ]]; then continue; fi
    if [[ $name == .claude-* || $name == .claude_shared || $name == .claude_backup_* ]]; then continue; fi
    if [[ -e $e/.credentials.json || -e $e/.claude.json ]]; then
      n=${name#.claude_}
      if [[ $name != .claude_* || ! $n =~ ^[A-Za-z0-9-]+$ ]]; then
        any=1; say "  $e   (has credentials, but the name is not an account name: ignored by cla)"
      fi
    else
      any=1; say "  $e   (.claude* directory without credentials)"
    fi
  done
  for e in "${OTHER_STRAYS[@]+"${OTHER_STRAYS[@]}"}"; do
    any=1; say "  $e   (symlink to an account dir under another name)"
  done
  if (( ! any )); then say "  none"; fi
}

# ------------------------------------------------------------------- driver

# Print only: the settings.json snippet that wires the SessionStart hook.
print_hook_snippet() {
  local hook hook_json snippet line
  hook="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cla-hook"
  hook_json=${hook//\\/\\\\}; hook_json=${hook_json//\"/\\\"}
  snippet=$(cat <<EOF
{
  "hooks": {
    "SessionStart": [
      { "hooks": [ { "type": "command", "command": "$hook_json" } ] }
    ]
  }
}
EOF
)
  say "== exact-conversation tracking for 'cla to' (printed only; no settings.json is edited)"
  say "  add this under \"hooks\" -> \"SessionStart\" in $SHARED/settings.json (merge into an existing hooks object/array):"
  say "  --- begin snippet ---"
  while IFS= read -r line; do say "    $line"; done <<<"$snippet"
  say "  --- end snippet ---"
  if [[ ! -x $hook ]]; then warn "$hook is missing or not executable"; fi
}

reset_state() {
  NMUT=0; VDEST=(); ORIGIN=(); VDIRS=(); VCONF=(); OWN=(); GROUP=(); SUMMARY=()
  T_MOVED=0; T_IDENT=0; T_PREFIX=0; T_CONF=0
  BACKUP=$BACKUP_PATH; LOGFILE=""
}

run_all() {
  reset_state
  discover
  if (( ${#ACCOUNTS[@]} == 0 )); then die "no accounts found under $ROOT (.claude_<name> with .credentials.json or .claude.json)"; fi
  compute_order
  prescan
  step_backup
  step_merge_core
  step_config
  step_strays
  step_rc
  step_default
}

usage() {
  cat <<'EOF'
usage: migrate.sh [--apply]
  (no flag)  dry run: print every action, change nothing
  --apply    perform the migration (backup first)
env: CLA_ROOT (default $HOME), CLA_SHELL=zsh|bash (rc file to edit; default from $SHELL),
     CLA_SKIP_PROC_CHECK=1 (sandbox tests only)
EOF
}

main() {
  local arg p i
  for arg in "$@"; do
    case $arg in
      --apply) APPLY=1 ;;
      --dry-run) APPLY=0 ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; exit 2 ;;
    esac
  done
  if [[ $ROOT != /* || $ROOT == / ]]; then die "CLA_ROOT must be an absolute path other than /"; fi
  if [[ ! -d $ROOT ]]; then die "$ROOT is not a directory"; fi
  BACKUP_PATH="$ROOT/.claude_backup_$(date +%Y%m%d-%H%M%S)"
  i=1; p=$BACKUP_PATH
  while [[ -e $BACKUP_PATH ]]; do i=$((i + 1)); BACKUP_PATH="$p-$i"; done

  discover
  precheck
  if (( APPLY && ${#PROBLEMS[@]} )); then
    for p in "${PROBLEMS[@]}"; do printf 'migrate: precondition failed: %s\n' "$p" >&2; done
    die "aborting; nothing was changed"
  fi

  # Rehearsal: silent, executes nothing.
  DRY=1; QUIET=1; PENDING=0
  run_all
  QUIET=0
  if (( NMUT == 0 )); then
    PENDING=0
    if (( APPLY )); then say "migrate: --apply on $ROOT"; else say "migrate: dry run on $ROOT"; fi
    say "nothing to do: already migrated (no backup created, nothing changed)"
    print_hook_snippet
    report_cleanup
    exit 0
  fi
  PENDING=1
  if (( APPLY )); then
    DRY=0
    say "migrate: --apply on $ROOT"
  else
    DRY=1
    say "migrate: DRY RUN on $ROOT (nothing will be changed; add --apply to execute)"
    for p in "${PROBLEMS[@]+"${PROBLEMS[@]}"}"; do say "NOTE: --apply would abort: $p"; done
  fi
  run_all
  say "== summary"
  say "  accounts: ${ACCOUNTS[*]}"
  say "  moved=$T_MOVED identical=$T_IDENT prefix-superseded=$T_PREFIX conflicts=$T_CONF"
  if (( APPLY )); then
    say "  backup: $BACKUP   (log: $BACKUP/migrate.log)"
    if (( T_CONF )); then say "  conflicting copies were kept under $SHARED/conflicts/"; fi
    say "  $NMUT actions executed. Open a new shell, then run: cla doctor"
  else
    say "  $NMUT actions would be executed; nothing was changed."
  fi
  print_hook_snippet
  report_cleanup
}

main "$@"
