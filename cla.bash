# cla.bash -- Claude Code account switcher, bash port of cla.zsh.  Source it
# from ~/.bashrc:
#     source "$HOME/.local/share/cla/cla.bash"
#
# Same commands, layout and behaviour as cla.zsh (see that file and README.md).
# Needs bash 4.4+ and GNU coreutils/findutils.
#
# Sourcing exports CLAUDE_CONFIG_DIR from .claude_shared/default (only when it is
# unset), registers completion, and touches no symlink and prints nothing.

if [[ -z ${BASH_VERSINFO-} ]] || (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
  printf 'cla: bash 4.4 or newer is required (this is %s)\n' "${BASH_VERSION:-not bash}" >&2
  return 1 2>/dev/null || exit 1
fi

# Sharing tiers.  Keep these two arrays identical to the ones in cla.zsh and migrate.sh.
#   CORE   always shared.
#   CONFIG shared unless the account dir contains the marker file .cla-own-config.
declare -ga CLA_CORE=(projects file-history)
declare -ga CLA_CONFIG=(settings.json CLAUDE.md RTK.md skills plugins keybindings.json agents commands rules hooks)

# ---------------------------------------------------------------- helpers
# Helpers return results in REPLY (scalar) and _cla_reply (array), like the zsh
# version's REPLY/reply.  cla() declares both local, so nothing leaks.

_cla_err() { printf 'cla: %s\n' "$*" >&2; }

_cla_root() {
  local r=${CLA_ROOT:-$HOME}
  [[ $r == / ]] || r=${r%/}
  REPLY=$r
}

# Account names: letters, digits and hyphen only.
_cla_valid_name() { [[ -n ${1-} && $1 != *[!A-Za-z0-9-]* ]]; }

# Subcommand names; an account cannot be created under one of these.
_cla_reserved() {
  case ${1-} in ls|use|default|to|doctor|add|path|help|shared) return 0 ;; esac
  return 1
}

# _cla_in <word> <list...>: true if word is in the list.
_cla_in() {
  local x=$1 e
  shift
  for e in "$@"; do [[ $e == "$x" ]] && return 0; done
  return 1
}

# REPLY = absolute path of $1 with symlinks resolved (zsh ${x:A}).
_cla_abs() { REPLY=$(command realpath -m -- "$1" 2>/dev/null) || REPLY=$1; }

# REPLY = arguments joined with ", ".
_cla_join() {
  local out=
  (( $# )) && printf -v out '%s, ' "$@"
  REPLY=${out%, }
}

# _cla_reply = sorted names of all accounts under the root.  An account is a real
# directory (not a symlink) named .claude_<name> holding .credentials.json or
# .claude.json.  Only existence is tested; credential contents are never read.
_cla_accounts() {
  local root d n
  _cla_root; root=$REPLY
  _cla_reply=()
  while IFS= read -r -d '' d; do
    n=${d##*/}; n=${n#.claude_}
    _cla_valid_name "$n" || continue
    _cla_reserved "$n" && continue
    [[ -e $d/.credentials.json || -e $d/.claude.json ]] || continue
    _cla_reply+=("$n")
  done < <(command find "$root" -mindepth 1 -maxdepth 1 -type d -name '.claude_*' -print0 2>/dev/null | LC_ALL=C command sort -z)
}

# REPLY = account dir for a valid, existing account name.  Prints the error.
_cla_resolve() {
  local name=${1-} root
  if ! _cla_valid_name "$name"; then
    _cla_err "'$name' is not an account name (letters, digits, '-' only); see 'cla help'"
    return 2
  fi
  _cla_root; root=$REPLY
  _cla_accounts
  if _cla_in "$name" "${_cla_reply[@]}"; then
    REPLY=$root/.claude_$name
    return 0
  fi
  _cla_join "${_cla_reply[@]}"
  _cla_err "unknown account '$name' (known: $REPLY)"
  return 1
}

# REPLY = account of the current shell, from $CLAUDE_CONFIG_DIR.
_cla_current() {
  [[ -n ${CLAUDE_CONFIG_DIR-} ]] || return 1
  local cur root n
  _cla_abs "$CLAUDE_CONFIG_DIR"; cur=$REPLY
  _cla_root; root=$REPLY
  _cla_accounts
  for n in "${_cla_reply[@]}"; do
    _cla_abs "$root/.claude_$n"
    if [[ $REPLY == "$cur" ]]; then REPLY=$n; return 0; fi
  done
  return 1
}

# REPLY = default account, if .claude_shared/default names an existing account.
_cla_default() {
  local root f n
  _cla_root; root=$REPLY
  f=$root/.claude_shared/default
  [[ -f $f && -r $f ]] || return 1
  n=$(<"$f") || return 1
  n=${n%%$'\n'*}              # first line only
  n=${n//[[:space:]]/}
  _cla_valid_name "$n" || return 1
  _cla_accounts
  _cla_in "$n" "${_cla_reply[@]}" || return 1
  REPLY=$n
}

# Print a byte count as B/K/M/G.
_cla_hsize() {
  command awk -v n="${1:-0}" 'BEGIN {
    if      (n >= 1073741824) printf "%.1fG", n / 1073741824
    else if (n >= 1048576)    printf "%.1fM", n / 1048576
    else if (n >= 1024)       printf "%.1fK", n / 1024
    else                      printf "%dB", n
  }'
}

# Best-effort first user prompt of a transcript, one line, at most 80 chars.
# Reads at most 4 MiB / 100 lines; skips unparsable lines.  Fails if jq is absent
# or nothing usable is found.
_cla_first_prompt() {
  local out
  command -v jq >/dev/null 2>&1 || return 1
  out=$(command head -c 4194304 -- "$1" 2>/dev/null | command head -n 100 |
    command jq -Rr '
      fromjson?
      | select(type == "object" and .type == "user" and ((.isMeta // false) | not))
      | .message.content
      | if type == "string" then .
        elif type == "array" then ([.[] | select(type == "object" and .type == "text") | .text] | join(" "))
        else empty end
      | select(length > 0 and (startswith("<local-command") | not))' 2>/dev/null |
    command head -n 1) || return 1
  out=${out//[$'\t\r\n']/ }
  [[ -n ${out//[[:space:]]/} ]] || return 1
  printf '%s\n' "${out:0:80}"
}

# Choose one transcript from the arguments (newest first).  Prints its path.
# fzf if available, otherwise a numbered bash select.
_cla_pick() {
  local f sid st mt sz prompt sel
  local -a lines=() menu=()
  if [[ -n ${CLA_PICK-} ]]; then   # test override: choose this session id without asking
    for f in "$@"; do
      sid=${f##*/}; sid=${sid%.jsonl}
      if [[ $sid == "$CLA_PICK" ]]; then printf '%s\n' "$f"; return 0; fi
    done
    return 1
  fi
  for f in "$@"; do
    sid=${f##*/}; sid=${sid%.jsonl}
    st=$(command stat -c '%y|%s' -- "$f" 2>/dev/null) || st='?|0'
    mt=${st%%|*}; mt=${mt:0:16}
    sz=$(_cla_hsize "${st##*|}")
    prompt=$(_cla_first_prompt "$f") || prompt=$sid
    lines+=("$f"$'\t'"$mt  $sz  $prompt")
    menu+=("$mt  $sz  $prompt")
  done
  if command -v fzf >/dev/null 2>&1; then
    sel=$(printf '%s\n' "${lines[@]}" |
      command fzf --delimiter=$'\t' --with-nth=2.. --no-multi \
        --prompt='session> ' --header='modified / size / first prompt') || return 1
    [[ -n $sel ]] || return 1
    printf '%s\n' "${sel%%$'\t'*}"
  else
    local PS3='session> ' choice
    select choice in "${menu[@]}"; do
      if [[ -n $choice && $REPLY =~ ^[0-9]+$ ]] && (( REPLY >= 1 && REPLY <= $# )); then
        printf '%s\n' "${@:REPLY:1}"
        return 0
      fi
    done
    return 1
  fi
}

# --------------------------------------------------------------- subcommands

_cla_cmd_help() {
  printf '%s\n' 'usage: cla [ls]                       list accounts
       cla <acct> [claude args...]   run claude as <acct> (this invocation only)
       cla use <acct>                use <acct> in this shell
       cla default <acct>            make <acct> the default for new shells
       cla to [acct] [session] [-p]  fork a conversation of this folder into another account
       cla doctor                    check the shared layout (read-only)
       cla add <name>                create an account and log in
       cla path [acct]               print an account dir
       cla help

ls columns: "*" = account of this shell, "d" = default account,
credentials present, tier (shared | own-config).
Env: CLA_ROOT (default $HOME), CLA_CHOICE=c|k|q (skip the keypress in "to"),
CLA_COMPACT_PROMPT (default /compact),
CLA_PICK=<session-id> (tests: skip the picker), CLA_TERM_ID (set per shell; see cla-hook).'
}

_cla_cmd_ls() {
  if (( $# )); then _cla_err "ls takes no arguments"; return 2; fi
  local root cur= def= n d c m cr tier
  local -a names
  _cla_root; root=$REPLY
  _cla_accounts; names=("${_cla_reply[@]}")
  if (( ! ${#names[@]} )); then _cla_err "no accounts found under $root"; return 1; fi
  _cla_current && cur=$REPLY
  _cla_default && def=$REPLY
  for n in "${names[@]}"; do
    d=$root/.claude_$n
    [[ $n == "$cur" ]] && c='*' || c=' '
    [[ $n == "$def" ]] && m='d' || m=' '
    [[ -e $d/.credentials.json ]] && cr=creds || cr=no-creds
    [[ -e $d/.cla-own-config ]] && tier=own-config || tier=shared
    printf '%s%s %-16s %-9s %s\n' "$c" "$m" "$n" "$cr" "$tier"
  done
}

_cla_cmd_use() {
  if (( $# != 1 )); then _cla_err "usage: cla use <account>"; return 2; fi
  _cla_resolve "$1" || return
  export CLAUDE_CONFIG_DIR=$REPLY
  printf '%s\n' "cla: this shell now uses '$1' ($CLAUDE_CONFIG_DIR)"
}

_cla_cmd_default() {
  if (( $# != 1 )); then _cla_err "usage: cla default <account>"; return 2; fi
  local name=$1 dir root shared link
  _cla_resolve "$name" || return
  dir=$REPLY
  _cla_root; root=$REPLY
  shared=$root/.claude_shared
  link=$root/.claude
  if [[ ! -d $shared ]]; then
    command mkdir -p -m 700 -- "$shared" || { _cla_err "cannot create $shared"; return 1; }
  fi
  printf '%s\n' "$name" >| "$shared/default" || { _cla_err "cannot write $shared/default"; return 1; }
  export CLAUDE_CONFIG_DIR=$dir
  if [[ -L $link || ! -e $link ]]; then
    command ln -sfn -- "$dir" "$link" || { _cla_err "cannot point $link at $dir"; return 1; }
  else
    _cla_err "warning: $link is a real directory (or file), not a symlink; left alone."
    _cla_err "warning: default is recorded and this shell is switched, but $link was not re-pointed."
  fi
  printf '%s\n' "cla: default account is '$name'; this shell now uses it"
}

_cla_cmd_path() {
  if (( $# > 1 )); then _cla_err "usage: cla path [account]"; return 2; fi
  local root name
  if (( $# == 1 )); then
    _cla_resolve "$1" || return
  else
    _cla_current || { _cla_err "the current shell is not on a known account (CLAUDE_CONFIG_DIR=${CLAUDE_CONFIG_DIR:-unset})"; return 1; }
    name=$REPLY
    _cla_root; root=$REPLY
    REPLY=$root/.claude_$name
  fi
  printf '%s\n' "$REPLY"
}

_cla_cmd_run() {
  local name=$1
  shift
  _cla_resolve "$name" || return
  CLAUDE_CONFIG_DIR=$REPLY command claude "$@"
}

# cla to [acct] [session-id-or-name] [-p]: fork a conversation of this folder into
# another account.  Session choice, in order:
#   (a) explicit second argument, passed straight to --resume;
#   (b) the id the SessionStart hook recorded for this terminal
#       ($CLA_ROOT/.claude_shared/last/$CLA_TERM_ID), if its transcript exists here;
#   (c) the picker (fzf, else select).  -p forces the picker.
# Always --fork-session: the original transcript is never resumed in place.
_cla_cmd_to() {
  local pick=0 target= want= arg root src sdir tdir sp tp spa tpa slug pslug pdir f= sid= choice i how lsid lf st mt sz prompt
  local -a names files cmd pos=()
  for arg in "$@"; do
    case $arg in
      -p) pick=1 ;;
      -*) _cla_err "to: unknown option '$arg'"; return 2 ;;
      *)  pos+=("$arg") ;;
    esac
  done
  if (( ${#pos[@]} > 2 )); then _cla_err "usage: cla to [account] [session-id-or-name] [-p]"; return 2; fi
  target=${pos[0]-}
  want=${pos[1]-}
  if [[ -n $want ]] && (( pick )); then _cla_err "to: give either a session or -p, not both"; return 2; fi
  _cla_root; root=$REPLY
  _cla_current || {
    _cla_err "to: the current shell is not on a known account (CLAUDE_CONFIG_DIR=${CLAUDE_CONFIG_DIR:-unset}); run 'cla use <account>' first"
    return 1
  }
  src=$REPLY
  _cla_accounts; names=("${_cla_reply[@]}")
  if [[ -z $target ]]; then
    for i in "${!names[@]}"; do [[ ${names[i]} == "$src" ]] && break; done
    target=${names[(i + 1) % ${#names[@]}]}
  else
    _cla_valid_name "$target" || { _cla_err "to: '$target' is not an account name"; return 2; }
    if ! _cla_in "$target" "${names[@]}"; then
      _cla_join "${names[@]}"
      _cla_err "to: unknown account '$target' (known: $REPLY)"
      return 1
    fi
  fi
  if [[ $target == "$src" ]]; then
    _cla_err "to: target '$target' is the account of this shell; nothing to hand over"
    return 1
  fi
  sdir=$root/.claude_$src
  tdir=$root/.claude_$target
  sp=$sdir/projects
  tp=$tdir/projects
  _cla_abs "$sp"; spa=$REPLY
  _cla_abs "$tp"; tpa=$REPLY
  if [[ $spa != "$tpa" ]]; then
    _cla_err "to: '$src' and '$target' do not share one projects dir ($spa vs $tpa)."
    _cla_err "to: not migrated; run migrate.sh --apply first. Refusing."
    return 1
  fi
  # Slug: absolute working dir with every non-alphanumeric character -> '-'.
  slug=${PWD//[!A-Za-z0-9]/-}
  pdir=$sp/$slug
  if [[ ! -d $pdir ]]; then
    # Claude Code uses the physical cwd; fall back to it when $PWD went through a symlink.
    pslug=$(pwd -P); pslug=${pslug//[!A-Za-z0-9]/-}
    if [[ -d $sp/$pslug ]]; then slug=$pslug; pdir=$sp/$slug; fi
  fi
  if [[ -n $want ]]; then                                   # (a) explicit
    sid=$want; how="explicit argument"
    if [[ -f $pdir/$sid.jsonl && ! -L $pdir/$sid.jsonl ]]; then f=$pdir/$sid.jsonl; fi
  else
    if [[ ! -d $pdir ]]; then
      _cla_err "to: no conversations for this folder ($pdir does not exist)"
      return 1
    fi
    # Top-level regular *.jsonl files, newest first.
    mapfile -d '' -t files < <(command find "$pdir" -mindepth 1 -maxdepth 1 -type f -name '*.jsonl' ! -name '.*' \
      -printf '%T@\t%p\0' 2>/dev/null | command sort -z -rn | command cut -z -f2-)
    if (( ! ${#files[@]} )); then
      _cla_err "to: no top-level *.jsonl sessions in $pdir"
      return 1
    fi
    if (( ! pick )) && [[ -n ${CLA_TERM_ID-} && $CLA_TERM_ID != *[!0-9]* ]]; then   # (b) hook record
      lf=$root/.claude_shared/last/$CLA_TERM_ID
      if [[ -f $lf ]]; then
        lsid=$(<"$lf")
        lsid=${lsid%%$'\n'*}
        lsid=${lsid//[[:space:]]/}
        if [[ -n $lsid && $lsid != *[!A-Za-z0-9._-]* && -f $pdir/$lsid.jsonl ]]; then
          f=$pdir/$lsid.jsonl; sid=$lsid; how="recorded by the SessionStart hook for this terminal"
        fi
      fi
    fi
    if [[ -z $f ]]; then                                    # (c) picker
      f=$(_cla_pick "${files[@]}") && [[ -n $f ]] || { _cla_err "to: no session picked"; return 1; }
      sid=${f##*/}; sid=${sid%.jsonl}; how="picker"
    fi
  fi
  printf '%s\n' "cla: handing over $src -> $target  (session chosen by: $how)" >&2
  printf '%s\n' "cla: session: $sid" >&2
  if [[ -n $f ]]; then
    st=$(command stat -c '%y|%s' -- "$f" 2>/dev/null) || st='?|0'
    mt=${st%%|*}; mt=${mt:0:16}
    sz=$(_cla_hsize "${st##*|}")
    prompt=$(_cla_first_prompt "$f") || prompt='(not available)'
    printf '%s\n' "cla:   modified $mt, size $sz" >&2
    printf '%s\n' "cla:   first prompt: $prompt" >&2
  else
    printf '%s\n' "cla:   no top-level transcript '$sid.jsonl' in this folder; passing '$sid' to --resume as given" >&2
  fi
  choice=${CLA_CHOICE-}
  if [[ -n $choice ]]; then
    choice=${choice,,}
    [[ $choice == [ckq] ]] || { _cla_err "to: CLA_CHOICE must be c, k or q"; return 2; }
  else
    printf '%s' "[c] continue full  [k] compact  [q] quit > " >&2
    while true; do
      IFS= read -r -s -n 1 choice || { printf '\n' >&2; _cla_err "to: no answer, aborting"; return 1; }
      choice=${choice,,}
      [[ $choice == [ckq] ]] && break
    done
    printf '%s\n' "$choice" >&2
  fi
  if [[ $choice == q ]]; then
    printf '%s\n' "cla: quit, nothing launched" >&2
    return 0
  fi
  # The one place the launch line is built: --fork-session is unconditional.
  cmd=(claude --resume "$sid" --fork-session -n "handover->$target")
  [[ $choice == k ]] && cmd+=("${CLA_COMPACT_PROMPT:-/compact}")
  CLAUDE_CONFIG_DIR=$tdir command "${cmd[@]}"
}

# cla doctor: read-only; exit status 1 if anything is off.
_cla_cmd_doctor() {
  if (( $# )); then _cla_err "doctor takes no arguments"; return 2; fi
  local root shared n d item p s e t pa sa perm tier link dflt
  local -a names items acctdirs=()
  local bad=0
  _cla_root; root=$REPLY
  shared=$root/.claude_shared
  _cla_accounts; names=("${_cla_reply[@]}")
  if (( ! ${#names[@]} )); then _cla_err "no accounts found under $root"; return 1; fi
  printf '%s\n' "cla doctor: root $root"
  if [[ -d $shared && ! -L $shared ]]; then
    printf '%s\n' "ok      $shared"
  else
    printf '%s\n' "PROBLEM $shared is missing (not migrated?)"; bad=$(( bad + 1 ))
  fi
  for n in "${names[@]}"; do _cla_abs "$root/.claude_$n"; acctdirs+=("$REPLY"); done
  for n in "${names[@]}"; do
    d=$root/.claude_$n
    if [[ -e $d/.cla-own-config ]]; then tier=own-config; items=("${CLA_CORE[@]}"); else tier=shared; items=("${CLA_CORE[@]}" "${CLA_CONFIG[@]}"); fi
    printf '%s\n' "account $n ($tier)"
    for item in "${items[@]}"; do
      p=$d/$item
      s=$shared/$item
      if [[ -L $p ]]; then
        _cla_abs "$p"; pa=$REPLY
        _cla_abs "$s"; sa=$REPLY
        if [[ ! -e $p ]]; then
          printf '%s\n' "  PROBLEM $item: broken symlink -> $(command readlink -- "$p")"; bad=$(( bad + 1 ))
        elif [[ $pa == "$sa" ]]; then
          printf '%s\n' "  ok      $item -> .claude_shared"
        else
          printf '%s\n' "  PROBLEM $item: symlink to $pa, expected .claude_shared/$item"; bad=$(( bad + 1 ))
        fi
      elif [[ -e $p ]]; then
        printf '%s\n' "  PROBLEM $item: real file/dir, should be a link into .claude_shared"; bad=$(( bad + 1 ))
      elif [[ -e $s || -L $s ]]; then
        printf '%s\n' "  PROBLEM $item: absent, but .claude_shared/$item exists"; bad=$(( bad + 1 ))
      else
        printf '%s\n' "  ok      $item: absent (also absent in .claude_shared)"
      fi
    done
    # Stray top-level symlinks pointing at an account dir (recursion hazards).
    while IFS= read -r -d '' e; do
      _cla_abs "$e"; t=$REPLY
      if _cla_in "$t" "${acctdirs[@]}"; then
        printf '%s\n' "  PROBLEM stray symlink ${e##*/} -> $t (an account dir)"; bad=$(( bad + 1 ))
      fi
    done < <(command find "$d" -mindepth 1 -maxdepth 1 -type l -print0 2>/dev/null | LC_ALL=C command sort -z)
    if [[ -e $d/.credentials.json ]]; then
      perm=$(command stat -L -c %a -- "$d/.credentials.json" 2>/dev/null)
      if [[ $perm == 600 ]]; then
        printf '%s\n' "  ok      .credentials.json mode 600"
      else
        printf '%s\n' "  PROBLEM .credentials.json mode is ${perm:-unknown}, expected 600"; bad=$(( bad + 1 ))
      fi
    else
      printf '%s\n' "  info    no .credentials.json (not logged in with a credentials file)"
    fi
    if ! command grep -qs -- 'cla-hook' "$d/settings.json" 2>/dev/null; then
      printf '%s\n' "  note    cla-hook is not referenced in this account's settings; 'cla to' cannot know the exact conversation (see the migrate.sh summary)"
    fi
  done
  link=$root/.claude
  if [[ -L $link ]]; then
    _cla_abs "$link"; t=$REPLY
    if _cla_in "$t" "${acctdirs[@]}"; then
      printf '%s\n' "ok      $link is a symlink -> $t"
    else
      printf '%s\n' "PROBLEM $link is a symlink to $t, which is not an account dir"; bad=$(( bad + 1 ))
    fi
  elif [[ -e $link ]]; then
    printf '%s\n' "PROBLEM $link is not a symlink (real directory/file)"; bad=$(( bad + 1 ))
  else
    printf '%s\n' "info    $link is absent"
  fi
  if [[ -e $shared/default ]]; then
    if _cla_default; then dflt=$REPLY; printf '%s\n' "ok      default account: $dflt"
    else printf '%s\n' "PROBLEM $shared/default does not name an existing account"; bad=$(( bad + 1 )); fi
  else
    printf '%s\n' "info    no default account set"
  fi
  if (( bad )); then
    printf '%s\n' "cla doctor: $bad problem(s)"
    return 1
  fi
  printf '%s\n' "cla doctor: clean"
}

# cla add <name>: new account dir, linked to the shared state, then login.
_cla_cmd_add() {
  if (( $# != 1 )); then _cla_err "usage: cla add <name>"; return 2; fi
  local name=$1 root dir shared item
  _cla_valid_name "$name" || { _cla_err "add: '$name' is not a valid name (letters, digits, '-' only)"; return 2; }
  _cla_reserved "$name" && { _cla_err "add: '$name' is a reserved word"; return 2; }
  _cla_root; root=$REPLY
  dir=$root/.claude_$name
  shared=$root/.claude_shared
  _cla_accounts
  if _cla_in "$name" "${_cla_reply[@]}"; then _cla_err "add: account '$name' already exists"; return 1; fi
  if [[ -L $dir || ( -e $dir && ! -d $dir ) ]]; then _cla_err "add: $dir exists and is not a plain directory"; return 1; fi
  [[ -d $shared ]] || _cla_err "warning: $shared does not exist; nothing to link (run migrate.sh --apply first?)"
  if [[ ! -d $dir ]]; then
    command mkdir -m 700 -- "$dir" || { _cla_err "add: cannot create $dir"; return 1; }
  fi
  for item in "${CLA_CORE[@]}" "${CLA_CONFIG[@]}"; do
    if [[ ( -e $shared/$item || -L $shared/$item ) && ! -e $dir/$item && ! -L $dir/$item ]]; then
      command ln -s -- "$shared/$item" "$dir/$item" || { _cla_err "add: cannot link $item"; return 1; }
    fi
  done
  CLAUDE_CONFIG_DIR=$dir command claude auth login
}

# cla _hook: SessionStart hook entry.  Reads the hook JSON on stdin and records
# its session_id in $CLA_ROOT/.claude_shared/last/$CLA_TERM_ID.  Prints nothing,
# always exits 0 (no jq, garbage input, no CLA_TERM_ID, unwritable dir: all silent).
_cla_cmd_hook() {
  {
    local input sid root dir
    [[ -t 0 ]] && return 0
    input=$(command cat) || input=
    [[ -n ${CLA_TERM_ID-} && $CLA_TERM_ID != *[!0-9]* ]] || return 0
    command -v jq >/dev/null || return 0
    sid=$(printf '%s\n' "$input" | command jq -r 'if type == "object" then (.session_id // empty | tostring) else empty end') || return 0
    [[ -n $sid && $sid != *[!A-Za-z0-9._-]* ]] || return 0
    _cla_root; root=$REPLY
    dir=$root/.claude_shared/last
    command mkdir -p -- "$dir" || return 0
    printf '%s\n' "$sid" >| "$dir/$CLA_TERM_ID"
  } 2>/dev/null
  return 0
}

# ------------------------------------------------------------------ cla

cla() {
  local REPLY
  local -a _cla_reply=()
  local sub=${1-}
  case $sub in
    ''|ls)            _cla_cmd_ls "${@:2}" ;;
    use)              _cla_cmd_use "${@:2}" ;;
    default)          _cla_cmd_default "${@:2}" ;;
    to)               _cla_cmd_to "${@:2}" ;;
    doctor)           _cla_cmd_doctor "${@:2}" ;;
    add)              _cla_cmd_add "${@:2}" ;;
    path)             _cla_cmd_path "${@:2}" ;;
    _hook)            _cla_cmd_hook ;;
    help|-h|--help)   _cla_cmd_help ;;
    *)                _cla_cmd_run "$@" ;;
  esac
}

# ------------------------------------------------------------- completion

_cla_complete() {
  local REPLY cur=${COMP_WORDS[COMP_CWORD]}
  local -a _cla_reply=()
  COMPREPLY=()
  _cla_accounts
  if (( COMP_CWORD == 1 )); then
    mapfile -t COMPREPLY < <(compgen -W "ls use default to doctor add path help ${_cla_reply[*]}" -- "$cur")
    return 0
  fi
  case ${COMP_WORDS[1]} in
    use|default|path)
      (( COMP_CWORD == 2 )) && mapfile -t COMPREPLY < <(compgen -W "${_cla_reply[*]}" -- "$cur") ;;
    to)
      if [[ $cur == -* ]]; then mapfile -t COMPREPLY < <(compgen -W "-p" -- "$cur")
      else mapfile -t COMPREPLY < <(compgen -W "${_cla_reply[*]}" -- "$cur"); fi ;;
    ls|doctor|add|help) ;;
    *) compopt -o default 2>/dev/null ;;    # cla <acct> ...: claude args, fall back to files
  esac
  return 0
}

# Setup at source time.
_cla_setup() {
  local REPLY name
  local -a _cla_reply=()
  export CLA_TERM_ID=$$          # always overwritten: one id per shell, used by cla-hook
  complete -F _cla_complete cla 2>/dev/null
  # Adopt the default account unless the shell already has a config dir.
  [[ -z ${CLAUDE_CONFIG_DIR-} ]] || return 0
  _cla_default || return 0
  name=$REPLY
  _cla_root
  export CLAUDE_CONFIG_DIR=$REPLY/.claude_$name
}
_cla_setup
unset -f _cla_setup
