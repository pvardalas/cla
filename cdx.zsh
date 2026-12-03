# cdx.zsh -- Codex CLI account switcher (sibling of cla).  Source from ~/.zshrc:
#     source "$HOME/.local/share/cla/cdx.zsh"
#
# Layout:
#     $CDX_ROOT/.codex/          base CODEX_HOME: all shared state + the base account's
#                                own auth.json.  Its account name is in .codex/.cdx-name.
#     $CDX_ROOT/.codex_<name>/   overlay account: real auth.json (and the other private
#                                entries below), every other top-level entry of .codex
#                                symlinked in.  Marker file .cdx-overlay.
# So sessions, history, config.toml, skills, rules, sqlite state are shared; only the
# login (and per-login runtime bits) differ.  Codex writes config.toml through the
# symlink and SQLite follows symlinks (WAL lands next to the real db), both verified.
#
# CDX_ROOT defaults to $HOME.  Sourcing exports CODEX_HOME from the default account
# (only when CODEX_HOME is unset and the default is an overlay) and prints nothing.

# Per-account entries, never linked to the base.  app-server-* keep a separate
# managed daemon per login (a shared daemon would talk with the base account's token).
typeset -ga CDX_PRIVATE=(auth.json auth.json.lock auth.lock app-server-control app-server-daemon
                         installation_id models_cache.json .tmp tmp)

# ---------------------------------------------------------------- helpers

_cdx_err() { print -u2 -r -- "cdx: $*"; }

_cdx_root() { local r=${CDX_ROOT:-$HOME}; [[ $r == / ]] || r=${r%/}; REPLY=$r; }

_cdx_valid_name() { [[ -n ${1-} && $1 != *[^A-Za-z0-9-]* ]]; }
_cdx_reserved()   { [[ ${1-} == (ls|use|default|to|doctor|add|path|sync|help|base) ]]; }

# Entry names (top level) that are private or cdx's own.
_cdx_is_private() { [[ ${1-} == .cdx-* ]] || (( ${CDX_PRIVATE[(Ie)$1]} )); }

# REPLY = name of the base account (.codex/.cdx-name, default "main").
_cdx_base_name() {
  emulate -L zsh
  local root n f
  _cdx_root; root=$REPLY
  f=$root/.codex/.cdx-name
  n=
  local -a lines
  if [[ -r $f ]]; then n=$(<"$f"); lines=("${(@f)n}"); n=${lines[1]//[[:space:]]/}; fi
  _cdx_valid_name "$n" || n=main
  REPLY=$n
}

# reply = sorted account names (base first).
_cdx_accounts() {
  emulate -L zsh
  setopt null_glob
  local LC_COLLATE=C root d n base
  local -a ov
  _cdx_root; root=$REPLY
  reply=()
  [[ -d $root/.codex && ! -L $root/.codex ]] || return 0
  _cdx_base_name; base=$REPLY
  for d in "$root"/.codex_*(N/); do
    [[ -L $d || ! -e $d/.cdx-overlay ]] && continue
    n=${${d:t}#.codex_}
    _cdx_valid_name "$n" && ! _cdx_reserved "$n" && [[ $n != $base ]] || continue
    ov+=("$n")
  done
  reply=("$base" "${(@o)ov}")
}

# REPLY = CODEX_HOME dir for an account name (no existence check).
_cdx_dir_of() {
  emulate -L zsh
  local root base
  _cdx_root; root=$REPLY
  _cdx_base_name; base=$REPLY
  if [[ $1 == $base ]]; then REPLY=$root/.codex; else REPLY=$root/.codex_$1; fi
}

_cdx_resolve() {
  emulate -L zsh
  local name=${1-}
  _cdx_valid_name "$name" || { _cdx_err "'$name' is not an account name"; return 2; }
  _cdx_accounts
  (( ${reply[(Ie)$name]} )) || { _cdx_err "unknown account '$name' (known: ${(j:, :)reply})"; return 1; }
  _cdx_dir_of "$name"
}

# REPLY = account of this shell (CODEX_HOME unset = base).
_cdx_current() {
  emulate -L zsh
  local cur n
  _cdx_accounts
  local -a names=("${reply[@]}")
  (( $#names )) || return 1
  if [[ -z ${CODEX_HOME-} ]]; then REPLY=${names[1]}; return 0; fi
  cur=${CODEX_HOME:A}
  for n in "${names[@]}"; do
    _cdx_dir_of "$n"
    [[ ${REPLY:A} == $cur ]] && { REPLY=$n; return 0; }
  done
  return 1
}

_cdx_default() {
  emulate -L zsh
  local root f n
  _cdx_root; root=$REPLY
  f=$root/.codex/.cdx-default
  [[ -r $f ]] || { _cdx_base_name; return 0; }
  local -a lines
  n=$(<"$f"); lines=("${(@f)n}"); n=${lines[1]//[[:space:]]/}
  _cdx_accounts
  if _cdx_valid_name "$n" && (( ${reply[(Ie)$n]} )); then REPLY=$n; else _cdx_base_name; fi
}

# Login identity of an account dir: email (plan), "api-key", or "no-login".
# Decodes the id_token claims locally; never prints tokens.
_cdx_ident() {
  emulate -L zsh
  local a=$1/auth.json out
  [[ -f $a ]] || { REPLY=no-login; return; }
  (( ${+commands[jq]} )) || { REPLY=logged-in; return; }
  out=$(command jq -r '
    if (.tokens.id_token // "") != "" then
      (.tokens.id_token | split(".")[1] | gsub("-";"+") | gsub("_";"/")
       | . + ("=" * ((4 - length % 4) % 4)) | @base64d | fromjson
       | "\(.email // "?") (\(.["https://api.openai.com/auth"].chatgpt_plan_type // "?"))")
    elif .OPENAI_API_KEY then "api-key" else "no-login" end' -- "$a" 2>/dev/null)
  REPLY=${out:-logged-in}
}

# Link every shareable top-level entry of the base into overlay $1.  Never moves or
# deletes anything.  Prints problems when $2 == report; returns 1 if any.
_cdx_sync() {
  emulate -L zsh
  setopt null_glob glob_dots
  local dir=$1 mode=${2-} root base e n p bad=0
  _cdx_root; root=$REPLY
  base=$root/.codex
  for e in "$base"/*; do
    n=${e:t}
    _cdx_is_private "$n" && continue
    p=$dir/$n
    if [[ -L $p ]]; then
      if [[ ${p:A} != ${e:A} ]]; then
        [[ $mode == report ]] && print -r -- "  PROBLEM $n: symlink to ${p:A}, expected base"
        bad=1
      fi
    elif [[ -e $p ]]; then
      [[ $mode == report ]] && print -r -- "  PROBLEM $n: real file/dir in overlay, base copy is ignored for this account"
      bad=1
    else
      ln -s -- "$e" "$p" || bad=1
    fi
  done
  # Entries codex created inside the overlay that the base lacks (e.g. a new sqlite
  # version after an update): they are not shared until moved into the base.
  for p in "$dir"/*; do
    n=${p:t}
    [[ -L $p ]] && { [[ -e $p ]] || { [[ $mode == report ]] && print -r -- "  PROBLEM $n: broken symlink"; bad=1; }; continue; }
    _cdx_is_private "$n" && continue
    [[ -e $base/$n ]] && continue
    [[ $mode == report ]] && print -r -- "  PROBLEM $n: exists only in this overlay (not shared); move it into $base and re-run 'cdx sync' while codex is closed"
    bad=1
  done
  return $bad
}

# --------------------------------------------------------------- subcommands

_cdx_cmd_help() {
  print -r -- 'usage: cdx [ls]                         list accounts
       cdx <acct> [codex args...]      run codex as <acct> (this invocation only)
       cdx use <acct>                  use <acct> in this shell (exports CODEX_HOME)
       cdx default <acct>              default account for new shells
       cdx to [acct] [session|--last]  resume a conversation of this folder as another account
       cdx add <name> [--device-auth]  create an overlay account and log in
       cdx sync [acct]                 (re)link shared entries into overlay(s)
       cdx doctor                      check the layout (read-only)
       cdx path [acct]                 print an account CODEX_HOME
       cdx help

Shared: everything in ~/.codex (sessions, history, config.toml, skills, rules, state db).
Per account: '"${(j:, :)CDX_PRIVATE}"'.
ls columns: "*" = this shell, "d" = default, login, kind (base | overlay).
Env: CDX_ROOT (default $HOME).'
}

_cdx_cmd_ls() {
  emulate -L zsh
  local cur= def= n c m kind
  _cdx_accounts
  local -a names=("${reply[@]}")
  (( $#names )) || { _cdx_err "no ~/.codex found"; return 1; }
  _cdx_current && cur=$REPLY
  _cdx_default && def=$REPLY
  for n in "${names[@]}"; do
    [[ $n == $cur ]] && c='*' || c=' '
    [[ $n == $def ]] && m='d' || m=' '
    [[ $n == ${names[1]} ]] && kind=base || kind=overlay
    _cdx_dir_of "$n"; _cdx_ident "$REPLY"
    printf '%s%s %-14s %-8s %s\n' "$c" "$m" "$n" "$kind" "$REPLY"
  done
}

_cdx_export() {   # set CODEX_HOME for account $1 (unset for the base)
  emulate -L zsh
  _cdx_accounts
  if [[ $1 == ${reply[1]} ]]; then unset CODEX_HOME; else _cdx_dir_of "$1"; export CODEX_HOME=$REPLY; fi
}

_cdx_cmd_use() {
  emulate -L zsh
  (( $# == 1 )) || { _cdx_err "usage: cdx use <account>"; return 2; }
  _cdx_resolve "$1" || return
  [[ -e $REPLY/.cdx-overlay ]] && _cdx_sync "$REPLY"
  _cdx_export "$1"
  print -r -- "cdx: this shell now uses '$1' (CODEX_HOME=${CODEX_HOME:-unset → ~/.codex})"
}

_cdx_cmd_default() {
  emulate -L zsh
  (( $# == 1 )) || { _cdx_err "usage: cdx default <account>"; return 2; }
  local root
  _cdx_resolve "$1" || return
  _cdx_root; root=$REPLY
  print -r -- "$1" >| "$root/.codex/.cdx-default" || { _cdx_err "cannot write default"; return 1; }
  _cdx_export "$1"
  print -r -- "cdx: default account is '$1'; this shell now uses it"
}

_cdx_cmd_path() {
  emulate -L zsh
  (( $# <= 1 )) || { _cdx_err "usage: cdx path [account]"; return 2; }
  if (( $# )); then _cdx_resolve "$1" || return
  else _cdx_current || { _cdx_err "CODEX_HOME=$CODEX_HOME is not a known account"; return 1; }; _cdx_dir_of "$REPLY"; fi
  print -r -- "$REPLY"
}

_cdx_cmd_run() {
  emulate -L zsh
  local name=$1; shift
  _cdx_resolve "$name" || return
  local dir=$REPLY
  [[ -e $dir/.cdx-overlay ]] && _cdx_sync "$dir"
  CODEX_HOME=$dir command codex "$@"
}

_cdx_cmd_sync() {
  emulate -L zsh
  local n rc=0
  local -a names
  if (( $# )); then names=("$@"); else _cdx_accounts; names=("${reply[@]:1}"); fi
  for n in "${names[@]}"; do
    _cdx_resolve "$n" || return
    [[ -e $REPLY/.cdx-overlay ]] || { _cdx_err "'$n' is the base account; nothing to link"; continue; }
    print -r -- "sync $n"
    _cdx_sync "$REPLY" report || rc=1
  done
  return $rc
}

_cdx_cmd_add() {
  emulate -L zsh
  local name=${1-} root dir base
  local -a extra=("${@:2}")
  _cdx_valid_name "$name" || { _cdx_err "usage: cdx add <name> [--device-auth]  (letters, digits, '-')"; return 2; }
  _cdx_reserved "$name" && { _cdx_err "add: '$name' is reserved"; return 2; }
  _cdx_accounts
  (( ${reply[(Ie)$name]} )) && { _cdx_err "add: account '$name' already exists"; return 1; }
  _cdx_root; root=$REPLY
  base=$root/.codex
  [[ -d $base ]] || { _cdx_err "add: $base missing; log in with plain 'codex login' first (that becomes the base account)"; return 1; }
  dir=$root/.codex_$name
  [[ -e $dir || -L $dir ]] && { _cdx_err "add: $dir already exists"; return 1; }
  mkdir -m 700 -- "$dir" || return 1
  : >| "$dir/.cdx-overlay"
  _cdx_sync "$dir"
  print -r -- "cdx: created $dir; logging in (base account '${reply[1]}' is untouched)"
  CODEX_HOME=$dir command codex login "${extra[@]}" || { _cdx_err "login failed; retry: CODEX_HOME=$dir codex login"; return 1; }
  _cdx_ident "$dir"
  print -r -- "cdx: '$name' logged in as $REPLY"
}

# cdx to [acct] [session-id-or-name | --last]: resume a conversation as another account.
# State is shared, so the same thread continues (no copy).  Without a session the
# codex picker opens (filtered to this folder).  Close the session in the other
# account first; two writers on one thread is asking for trouble.
_cdx_cmd_to() {
  emulate -L zsh
  local target= src i dir
  local -a rest
  _cdx_accounts
  local -a names=("${reply[@]}")
  if [[ -n ${1-} && $1 != -* ]] && (( ${names[(Ie)$1]} )); then target=$1; shift; fi
  rest=("$@")
  _cdx_current || { _cdx_err "to: CODEX_HOME=$CODEX_HOME is not a known account"; return 1; }
  src=$REPLY
  if [[ -z $target ]]; then i=${names[(Ie)$src]}; target=${names[$(( i % $#names + 1 ))]}; fi
  [[ $target == $src ]] && { _cdx_err "to: '$target' is already this shell's account"; return 1; }
  _cdx_dir_of "$target"; dir=$REPLY
  [[ -e $dir/.cdx-overlay ]] && _cdx_sync "$dir"
  print -u2 -r -- "cdx: $src -> $target"
  CODEX_HOME=$dir command codex resume "${rest[@]}"
}

_cdx_cmd_doctor() {
  emulate -L zsh
  (( $# )) && { _cdx_err "doctor takes no arguments"; return 2; }
  local root base n dir perm bad=0
  _cdx_root; root=$REPLY
  base=$root/.codex
  _cdx_accounts
  local -a names=("${reply[@]}")
  (( $#names )) || { print -r -- "PROBLEM $base missing"; return 1; }
  print -r -- "cdx doctor: base $base (account '${names[1]}')"
  for n in "${names[@]}"; do
    _cdx_dir_of "$n"; dir=$REPLY
    _cdx_ident "$dir"
    print -r -- "account $n: $REPLY"
    if [[ -f $dir/auth.json ]]; then
      perm=$(command stat -L -c %a -- "$dir/auth.json" 2>/dev/null)
      [[ $perm == 600 ]] && print -r -- "  ok      auth.json mode 600" || { print -r -- "  PROBLEM auth.json mode $perm, expected 600"; bad=$(( bad + 1 )); }
    fi
    [[ -L $dir/auth.json ]] && { print -r -- "  PROBLEM auth.json is a symlink (must be per-account)"; bad=$(( bad + 1 )); }
    if [[ $n != ${names[1]} ]]; then
      if _cdx_sync "$dir" report; then print -r -- "  ok      shared entries linked"; else bad=$(( bad + 1 )); fi
    fi
  done
  _cdx_default; print -r -- "info    default account: $REPLY"
  (( bad )) && { print -r -- "cdx doctor: $bad problem(s)"; return 1; }
  print -r -- "cdx doctor: clean"
}

# ------------------------------------------------------------------ cdx

cdx() {
  emulate -L zsh
  case ${1-} in
    ''|ls)          _cdx_cmd_ls "${@:2}" ;;
    use)            _cdx_cmd_use "${@:2}" ;;
    default)        _cdx_cmd_default "${@:2}" ;;
    to)             _cdx_cmd_to "${@:2}" ;;
    add)            _cdx_cmd_add "${@:2}" ;;
    sync)           _cdx_cmd_sync "${@:2}" ;;
    doctor)         _cdx_cmd_doctor "${@:2}" ;;
    path)           _cdx_cmd_path "${@:2}" ;;
    help|-h|--help) _cdx_cmd_help ;;
    *)              _cdx_cmd_run "$@" ;;
  esac
}

_cdx_complete() {
  emulate -L zsh
  local -a subs accts
  subs=('ls:list accounts' 'use:use an account in this shell' 'default:set the default account'
        'to:resume a conversation as another account' 'add:create an account and log in'
        'sync:relink shared entries' 'doctor:check the layout' 'path:print an account dir' 'help:show usage')
  _cdx_accounts; accts=("${reply[@]}")
  if (( CURRENT == 2 )); then
    _describe -t subcommands 'cdx subcommand' subs
    _describe -t accounts 'account (runs codex)' accts
    return
  fi
  case ${words[2]} in
    use|default|path|sync|to) (( CURRENT == 3 )) && _describe -t accounts 'account' accts ;;
    ls|doctor|add|help) ;;
    *) _default ;;
  esac
}

_cdx_setup() {
  emulate -L zsh
  if (( ${+functions[compdef]} )); then
    compdef _cdx_complete cdx
  elif autoload -Uz add-zsh-hook 2>/dev/null; then
    _cdx_register_completion() {
      emulate -L zsh
      (( ${+functions[compdef]} )) || return 0
      compdef _cdx_complete cdx
      add-zsh-hook -d precmd _cdx_register_completion
      unfunction _cdx_register_completion
    }
    add-zsh-hook precmd _cdx_register_completion
  fi
  [[ -z ${CODEX_HOME-} ]] || return 0
  _cdx_default || return 0
  local name=$REPLY
  _cdx_accounts
  [[ $name == ${reply[1]} ]] && return 0
  _cdx_dir_of "$name"
  export CODEX_HOME=$REPLY
}
_cdx_setup
unfunction _cdx_setup
