# cla.zsh -- Claude Code account switcher.  Source it from ~/.zshrc:
#     source "$HOME/.local/share/cla/cla.zsh"
#
# Layout (see migrate.sh for the one-time migration):
#     $CLA_ROOT/.claude_<name>/   one real directory per account (CLAUDE_CONFIG_DIR)
#     $CLA_ROOT/.claude_shared/   shared state; accounts hold symlinks into it
# CLA_ROOT defaults to $HOME; it exists so the whole thing can run in a sandbox.
#
# Sourcing exports CLAUDE_CONFIG_DIR from .claude_shared/default (only when it is
# unset), registers completion, and touches no symlink and prints nothing.

# Sharing tiers.  Keep these two arrays identical to the ones in cla.bash and migrate.sh.
#   CORE   always shared.
#   CONFIG shared unless the account dir contains the marker file .cla-own-config.
# Never shared: .credentials.json, .claude.json, sessions, history.jsonl, daemon
# files, caches, and everything else.
typeset -ga CLA_CORE=(projects file-history)
typeset -ga CLA_CONFIG=(settings.json CLAUDE.md RTK.md skills plugins keybindings.json agents commands rules hooks)

# ---------------------------------------------------------------- helpers

_cla_err() { print -u2 -r -- "cla: $*"; }

# REPLY = root directory that holds the account dirs.
_cla_root() {
  local r=${CLA_ROOT:-$HOME}
  [[ $r == / ]] || r=${r%/}
  REPLY=$r
}

# Account names: letters, digits and hyphen only.
_cla_valid_name() { [[ -n ${1-} && $1 != *[^A-Za-z0-9-]* ]]; }

# Subcommand names; an account cannot be created under one of these.
_cla_reserved() { [[ ${1-} == (ls|use|default|to|doctor|add|path|help|shared) ]]; }

# reply = sorted names of all accounts under the root.  An account is a real
# directory (not a symlink) named .claude_<name> holding .credentials.json or
# .claude.json.  Only existence is tested; credential contents are never read.
_cla_accounts() {
  emulate -L zsh
  setopt null_glob
  local LC_COLLATE=C
  local root d n
  _cla_root; root=$REPLY
  reply=()
  for d in "$root"/.claude_*(N/); do
    [[ -L $d ]] && continue
    n=${d:t}; n=${n#.claude_}
    _cla_valid_name "$n" || continue
    _cla_reserved "$n" && continue
    [[ -e $d/.credentials.json || -e $d/.claude.json ]] || continue
    reply+=("$n")
  done
  reply=("${(@o)reply}")
}

# REPLY = account dir for a valid, existing account name.  Prints the error.
_cla_resolve() {
  emulate -L zsh
  local name=${1-} root
  if ! _cla_valid_name "$name"; then
    _cla_err "'$name' is not an account name (letters, digits, '-' only); see 'cla help'"
    return 2
  fi
  _cla_root; root=$REPLY
  _cla_accounts
  if (( ${reply[(Ie)$name]} )); then
    REPLY=$root/.claude_$name
    return 0
  fi
  _cla_err "unknown account '$name' (known: ${(j:, :)reply})"
  return 1
}

# REPLY = account of the current shell, from $CLAUDE_CONFIG_DIR.
_cla_current() {
  emulate -L zsh
  [[ -n ${CLAUDE_CONFIG_DIR-} ]] || return 1
  local cur=${CLAUDE_CONFIG_DIR:A} root n p
  _cla_root; root=$REPLY
  _cla_accounts
  for n in "${reply[@]}"; do
    p=$root/.claude_$n
    if [[ ${p:A} == $cur ]]; then REPLY=$n; return 0; fi
  done
  return 1
}

# REPLY = default account, if .claude_shared/default names an existing account.
_cla_default() {
  emulate -L zsh
  local root f n
  local -a lines
  _cla_root; root=$REPLY
  f=$root/.claude_shared/default
  [[ -f $f && -r $f ]] || return 1
  n=$(<"$f") || return 1
  lines=("${(@f)n}")          # first line only (a [1] subscript on a scalar would take one character)
  n=${lines[1]}
  n=${n//[[:space:]]/}
  _cla_valid_name "$n" || return 1
  _cla_accounts
  (( ${reply[(Ie)$n]} )) || return 1
  REPLY=$n
}

# Print a byte count as B/K/M/G.
_cla_hsize() {
  emulate -L zsh
  local n=${1:-0}
  if   (( n >= 1073741824 )); then printf '%.1fG' $(( n / 1073741824.0 ))
  elif (( n >= 1048576 ));    then printf '%.1fM' $(( n / 1048576.0 ))
  elif (( n >= 1024 ));       then printf '%.1fK' $(( n / 1024.0 ))
  else printf '%dB' $n
  fi
}

# Best-effort first user prompt of a transcript, one line, at most 80 chars.
# Reads at most 4 MiB / 100 lines; skips unparsable lines.  Fails if jq is absent
# or nothing usable is found.
_cla_first_prompt() {
  emulate -L zsh
  local out
  (( ${+commands[jq]} )) || return 1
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
  print -r -- "${out[1,80]}"
}

# Choose one transcript from the arguments (newest first).  Prints its path.
# fzf if available, otherwise a numbered zsh select.
_cla_pick() {
  emulate -L zsh
  local f sid st mt sz prompt sel
  local -a lines menu
  if [[ -n ${CLA_PICK-} ]]; then   # test override: choose this session id without asking
    for f in "$@"; do
      if [[ ${${f:t}%.jsonl} == $CLA_PICK ]]; then print -r -- "$f"; return 0; fi
    done
    return 1
  fi
  for f in "$@"; do
    sid=${${f:t}%.jsonl}
    st=$(command stat -c '%y|%s' -- "$f" 2>/dev/null) || st='?|0'
    mt=${${st%%|*}[1,16]}
    sz=$(_cla_hsize "${st##*|}")
    prompt=$(_cla_first_prompt "$f") || prompt=$sid
    lines+=("$f"$'\t'"$mt  $sz  $prompt")
    menu+=("$mt  $sz  $prompt")
  done
  if (( ${+commands[fzf]} )); then
    sel=$(print -rl -- "${lines[@]}" |
      command fzf --delimiter=$'\t' --with-nth=2.. --no-multi \
        --prompt='session> ' --header='modified / size / first prompt') || return 1
    [[ -n $sel ]] || return 1
    print -r -- "${sel%%$'\t'*}"
  else
    local PROMPT3='session> ' choice
    select choice in "${menu[@]}"; do
      if [[ -n $choice && $REPLY == <-> ]] && (( REPLY >= 1 && REPLY <= $# )); then
        print -r -- "${@[REPLY]}"
        return 0
      fi
    done
    return 1
  fi
}

# --------------------------------------------------------------- subcommands

_cla_cmd_help() {
  print -r -- 'usage: cla [ls]                       list accounts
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
  emulate -L zsh
  if (( $# )); then _cla_err "ls takes no arguments"; return 2; fi
  local root cur= def= n d c m cr tier
  local -a names
  _cla_root; root=$REPLY
  _cla_accounts; names=("${reply[@]}")
  if (( ! $#names )); then _cla_err "no accounts found under $root"; return 1; fi
  _cla_current && cur=$REPLY
  _cla_default && def=$REPLY
  for n in "${names[@]}"; do
    d=$root/.claude_$n
    [[ $n == $cur ]] && c='*' || c=' '
    [[ $n == $def ]] && m='d' || m=' '
    [[ -e $d/.credentials.json ]] && cr=creds || cr=no-creds
    [[ -e $d/.cla-own-config ]] && tier=own-config || tier=shared
    printf '%s%s %-16s %-9s %s\n' "$c" "$m" "$n" "$cr" "$tier"
  done
}

_cla_cmd_use() {
  emulate -L zsh
  if (( $# != 1 )); then _cla_err "usage: cla use <account>"; return 2; fi
  _cla_resolve "$1" || return
  export CLAUDE_CONFIG_DIR=$REPLY
  print -r -- "cla: this shell now uses '$1' ($CLAUDE_CONFIG_DIR)"
}

_cla_cmd_default() {
  emulate -L zsh
  if (( $# != 1 )); then _cla_err "usage: cla default <account>"; return 2; fi
  local name=$1 dir root shared link
  _cla_resolve "$name" || return
  dir=$REPLY
  _cla_root; root=$REPLY
  shared=$root/.claude_shared
  link=$root/.claude
  if [[ ! -d $shared ]]; then
    mkdir -p -m 700 -- "$shared" || { _cla_err "cannot create $shared"; return 1; }
  fi
  print -r -- "$name" >| "$shared/default" || { _cla_err "cannot write $shared/default"; return 1; }
  export CLAUDE_CONFIG_DIR=$dir
  if [[ -L $link || ! -e $link ]]; then
    ln -sfn -- "$dir" "$link" || { _cla_err "cannot point $link at $dir"; return 1; }
  else
    _cla_err "warning: $link is a real directory (or file), not a symlink; left alone."
    _cla_err "warning: default is recorded and this shell is switched, but $link was not re-pointed."
  fi
  print -r -- "cla: default account is '$name'; this shell now uses it"
}

_cla_cmd_path() {
  emulate -L zsh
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
  print -r -- "$REPLY"
}

_cla_cmd_run() {
  emulate -L zsh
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
  emulate -L zsh
  local pick=0 target= want= arg root src sdir tdir sp tp slug pslug pdir f= sid= choice i how lsid lf st mt sz prompt
  local -a names files cmd pos ll
  for arg in "$@"; do
    case $arg in
      -p) pick=1 ;;
      -*) _cla_err "to: unknown option '$arg'"; return 2 ;;
      *)  pos+=("$arg") ;;
    esac
  done
  if (( $#pos > 2 )); then _cla_err "usage: cla to [account] [session-id-or-name] [-p]"; return 2; fi
  target=${pos[1]-}
  want=${pos[2]-}
  if [[ -n $want ]] && (( pick )); then _cla_err "to: give either a session or -p, not both"; return 2; fi
  _cla_root; root=$REPLY
  _cla_current || {
    _cla_err "to: the current shell is not on a known account (CLAUDE_CONFIG_DIR=${CLAUDE_CONFIG_DIR:-unset}); run 'cla use <account>' first"
    return 1
  }
  src=$REPLY
  _cla_accounts; names=("${reply[@]}")
  if [[ -z $target ]]; then
    i=${names[(Ie)$src]}
    target=${names[$(( i % $#names + 1 ))]}
  else
    _cla_valid_name "$target" || { _cla_err "to: '$target' is not an account name"; return 2; }
    (( ${names[(Ie)$target]} )) || { _cla_err "to: unknown account '$target' (known: ${(j:, :)names})"; return 1; }
  fi
  if [[ $target == $src ]]; then
    _cla_err "to: target '$target' is the account of this shell; nothing to hand over"
    return 1
  fi
  sdir=$root/.claude_$src
  tdir=$root/.claude_$target
  sp=$sdir/projects
  tp=$tdir/projects
  if [[ ${sp:A} != ${tp:A} ]]; then
    _cla_err "to: '$src' and '$target' do not share one projects dir (${sp:A} vs ${tp:A})."
    _cla_err "to: not migrated; run migrate.sh --apply first. Refusing."
    return 1
  fi
  # Slug: absolute working dir with every non-alphanumeric character -> '-'.
  slug=${PWD//[^A-Za-z0-9]/-}
  pdir=$sp/$slug
  if [[ ! -d $pdir ]]; then
    # Claude Code uses the physical cwd; fall back to it when $PWD went through a symlink.
    pslug=${PWD:A}; pslug=${pslug//[^A-Za-z0-9]/-}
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
    files=($pdir/*.jsonl(N.om))
    if (( ! $#files )); then
      _cla_err "to: no top-level *.jsonl sessions in $pdir"
      return 1
    fi
    if (( ! pick )) && [[ -n ${CLA_TERM_ID-} && $CLA_TERM_ID != *[^0-9]* ]]; then   # (b) hook record
      lf=$root/.claude_shared/last/$CLA_TERM_ID
      if [[ -f $lf ]]; then
        lsid=$(<"$lf")
        ll=("${(@f)lsid}")
        lsid=${ll[1]//[[:space:]]/}
        if [[ -n $lsid && $lsid != *[^A-Za-z0-9._-]* && -f $pdir/$lsid.jsonl ]]; then
          f=$pdir/$lsid.jsonl; sid=$lsid; how="recorded by the SessionStart hook for this terminal"
        fi
      fi
    fi
    if [[ -z $f ]]; then                                    # (c) picker
      f=$(_cla_pick "${files[@]}") && [[ -n $f ]] || { _cla_err "to: no session picked"; return 1; }
      sid=${${f:t}%.jsonl}; how="picker"
    fi
  fi
  print -u2 -r -- "cla: handing over $src -> $target  (session chosen by: $how)"
  print -u2 -r -- "cla: session: $sid"
  if [[ -n $f ]]; then
    st=$(command stat -c '%y|%s' -- "$f" 2>/dev/null) || st='?|0'
    mt=${${st%%|*}[1,16]}
    sz=$(_cla_hsize "${st##*|}")
    prompt=$(_cla_first_prompt "$f") || prompt='(not available)'
    print -u2 -r -- "cla:   modified $mt, size $sz"
    print -u2 -r -- "cla:   first prompt: $prompt"
  else
    print -u2 -r -- "cla:   no top-level transcript '$sid.jsonl' in this folder; passing '$sid' to --resume as given"
  fi
  choice=${CLA_CHOICE-}
  if [[ -n $choice ]]; then
    choice=${choice:l}
    [[ $choice == [ckq] ]] || { _cla_err "to: CLA_CHOICE must be c, k or q"; return 2; }
  else
    print -n -u2 -r -- "[c] continue full  [k] compact  [q] quit > "
    while true; do
      read -r -k 1 -u 0 choice || { print -u2; _cla_err "to: no answer, aborting"; return 1; }
      choice=${choice:l}
      [[ $choice == [ckq] ]] && break
    done
    print -u2 -r -- "$choice"
  fi
  if [[ $choice == q ]]; then
    print -u2 -r -- "cla: quit, nothing launched"
    return 0
  fi
  # The one place the launch line is built: --fork-session is unconditional.
  cmd=(claude --resume "$sid" --fork-session -n "handover->$target")
  [[ $choice == k ]] && cmd+=("${CLA_COMPACT_PROMPT:-/compact}")
  CLAUDE_CONFIG_DIR=$tdir command "${cmd[@]}"
}

# cla doctor: read-only; exit status 1 if anything is off.
_cla_cmd_doctor() {
  emulate -L zsh
  setopt null_glob
  if (( $# )); then _cla_err "doctor takes no arguments"; return 2; fi
  local root shared n d item p s e t perm tier st link dflt
  local -a names items acctdirs
  local bad=0
  _cla_root; root=$REPLY
  shared=$root/.claude_shared
  _cla_accounts; names=("${reply[@]}")
  if (( ! $#names )); then _cla_err "no accounts found under $root"; return 1; fi
  print -r -- "cla doctor: root $root"
  if [[ -d $shared && ! -L $shared ]]; then
    print -r -- "ok      $shared"
  else
    print -r -- "PROBLEM $shared is missing (not migrated?)"; bad=$(( bad + 1 ))
  fi
  for n in "${names[@]}"; do d=$root/.claude_$n; acctdirs+=("${d:A}"); done
  for n in "${names[@]}"; do
    d=$root/.claude_$n
    if [[ -e $d/.cla-own-config ]]; then tier=own-config; items=("${CLA_CORE[@]}"); else tier=shared; items=("${CLA_CORE[@]}" "${CLA_CONFIG[@]}"); fi
    print -r -- "account $n ($tier)"
    for item in "${items[@]}"; do
      p=$d/$item
      s=$shared/$item
      if [[ -L $p ]]; then
        if [[ ! -e $p ]]; then
          print -r -- "  PROBLEM $item: broken symlink -> $(readlink -- "$p")"; bad=$(( bad + 1 ))
        elif [[ ${p:A} == ${s:A} ]]; then
          print -r -- "  ok      $item -> .claude_shared"
        else
          print -r -- "  PROBLEM $item: symlink to ${p:A}, expected .claude_shared/$item"; bad=$(( bad + 1 ))
        fi
      elif [[ -e $p ]]; then
        print -r -- "  PROBLEM $item: real file/dir, should be a link into .claude_shared"; bad=$(( bad + 1 ))
      elif [[ -e $s || -L $s ]]; then
        print -r -- "  PROBLEM $item: absent, but .claude_shared/$item exists"; bad=$(( bad + 1 ))
      else
        print -r -- "  ok      $item: absent (also absent in .claude_shared)"
      fi
    done
    # Stray top-level symlinks pointing at an account dir (recursion hazards).
    for e in "$d"/*(ND@); do
      t=${e:A}
      if (( ${acctdirs[(Ie)$t]} )); then
        print -r -- "  PROBLEM stray symlink ${e:t} -> $t (an account dir)"; bad=$(( bad + 1 ))
      fi
    done
    if [[ -e $d/.credentials.json ]]; then
      perm=$(command stat -L -c %a -- "$d/.credentials.json" 2>/dev/null)
      if [[ $perm == 600 ]]; then
        print -r -- "  ok      .credentials.json mode 600"
      else
        print -r -- "  PROBLEM .credentials.json mode is ${perm:-unknown}, expected 600"; bad=$(( bad + 1 ))
      fi
    else
      print -r -- "  info    no .credentials.json (not logged in with a credentials file)"
    fi
    if ! command grep -qs -- 'cla-hook' "$d/settings.json" 2>/dev/null; then
      print -r -- "  note    cla-hook is not referenced in this account's settings; 'cla to' cannot know the exact conversation (see the migrate.sh summary)"
    fi
  done
  link=$root/.claude
  if [[ -L $link ]]; then
    t=${link:A}
    if (( ${acctdirs[(Ie)$t]} )); then
      print -r -- "ok      $link is a symlink -> $t"
    else
      print -r -- "PROBLEM $link is a symlink to $t, which is not an account dir"; bad=$(( bad + 1 ))
    fi
  elif [[ -e $link ]]; then
    print -r -- "PROBLEM $link is not a symlink (real directory/file)"; bad=$(( bad + 1 ))
  else
    print -r -- "info    $link is absent"
  fi
  if [[ -e $shared/default ]]; then
    if _cla_default; then dflt=$REPLY; print -r -- "ok      default account: $dflt"
    else print -r -- "PROBLEM $shared/default does not name an existing account"; bad=$(( bad + 1 )); fi
  else
    print -r -- "info    no default account set"
  fi
  if (( bad )); then
    print -r -- "cla doctor: $bad problem(s)"
    return 1
  fi
  print -r -- "cla doctor: clean"
}

# cla add <name>: new account dir, linked to the shared state, then login.
_cla_cmd_add() {
  emulate -L zsh
  if (( $# != 1 )); then _cla_err "usage: cla add <name>"; return 2; fi
  local name=$1 root dir shared item
  _cla_valid_name "$name" || { _cla_err "add: '$name' is not a valid name (letters, digits, '-' only)"; return 2; }
  _cla_reserved "$name" && { _cla_err "add: '$name' is a reserved word"; return 2; }
  _cla_root; root=$REPLY
  dir=$root/.claude_$name
  shared=$root/.claude_shared
  _cla_accounts
  if (( ${reply[(Ie)$name]} )); then _cla_err "add: account '$name' already exists"; return 1; fi
  if [[ -L $dir || ( -e $dir && ! -d $dir ) ]]; then _cla_err "add: $dir exists and is not a plain directory"; return 1; fi
  [[ -d $shared ]] || _cla_err "warning: $shared does not exist; nothing to link (run migrate.sh --apply first?)"
  if [[ ! -d $dir ]]; then
    mkdir -m 700 -- "$dir" || { _cla_err "add: cannot create $dir"; return 1; }
  fi
  for item in "${CLA_CORE[@]}" "${CLA_CONFIG[@]}"; do
    if [[ ( -e $shared/$item || -L $shared/$item ) && ! -e $dir/$item && ! -L $dir/$item ]]; then
      ln -s -- "$shared/$item" "$dir/$item" || { _cla_err "add: cannot link $item"; return 1; }
    fi
  done
  CLAUDE_CONFIG_DIR=$dir command claude auth login
}

# cla _hook: SessionStart hook entry.  Reads the hook JSON on stdin and records
# its session_id in $CLA_ROOT/.claude_shared/last/$CLA_TERM_ID.  Prints nothing,
# always exits 0 (no jq, garbage input, no CLA_TERM_ID, unwritable dir: all silent).
_cla_cmd_hook() {
  emulate -L zsh
  {
    local input sid root dir
    [[ -t 0 ]] && return 0
    input=$(command cat) || input=
    [[ -n ${CLA_TERM_ID-} && $CLA_TERM_ID != *[^0-9]* ]] || return 0
    (( ${+commands[jq]} )) || return 0
    sid=$(print -r -- "$input" | command jq -r 'if type == "object" then (.session_id // empty | tostring) else empty end') || return 0
    [[ -n $sid && $sid != *[^A-Za-z0-9._-]* ]] || return 0
    _cla_root; root=$REPLY
    dir=$root/.claude_shared/last
    command mkdir -p -- "$dir" || return 0
    print -r -- "$sid" >| "$dir/$CLA_TERM_ID"
  } 2>/dev/null
  return 0
}

# ------------------------------------------------------------------ cla

cla() {
  emulate -L zsh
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
  emulate -L zsh
  local -a subs accts
  subs=(
    'ls:list accounts'
    'use:use an account in this shell'
    'default:set the default account'
    'to:hand this folder'\''s conversation to another account'
    'doctor:check the shared layout'
    'add:create an account and log in'
    'path:print an account dir'
    'help:show usage'
  )
  _cla_accounts; accts=("${reply[@]}")
  if (( CURRENT == 2 )); then
    _describe -t subcommands 'cla subcommand' subs
    _describe -t accounts 'account (runs claude)' accts
    return
  fi
  case ${words[2]} in
    use|default|path) (( CURRENT == 3 )) && _describe -t accounts 'account' accts ;;
    to)               if [[ ${words[CURRENT]} == -* ]]; then compadd -- -p; else _describe -t accounts 'account' accts; fi ;;
    ls|doctor|add|help) ;;
    *)                _default ;;
  esac
}

# Setup at source time, in a function so the caller's shell options (ksharrays,
# nounset, ...) cannot change how it is parsed.
_cla_setup() {
  emulate -L zsh
  export CLA_TERM_ID=$$          # always overwritten: one id per shell, used by cla-hook
  if (( ${+functions[compdef]} )); then
    compdef _cla_complete cla
  elif autoload -Uz add-zsh-hook 2>/dev/null; then
    # compinit has not run yet: register on the first prompt after it did.
    _cla_register_completion() {
      emulate -L zsh
      (( ${+functions[compdef]} )) || return 0
      compdef _cla_complete cla
      add-zsh-hook -d precmd _cla_register_completion
      unfunction _cla_register_completion
    }
    add-zsh-hook precmd _cla_register_completion
  fi
  # Adopt the default account unless the shell already has a config dir.
  [[ -z ${CLAUDE_CONFIG_DIR-} ]] || return 0
  _cla_default || return 0
  local name=$REPLY
  _cla_root
  export CLAUDE_CONFIG_DIR=$REPLY/.claude_$name
}
_cla_setup
unfunction _cla_setup
