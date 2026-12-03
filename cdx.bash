# cdx.bash -- Codex CLI account switcher, bash port of cdx.zsh.  Source it
# from ~/.bashrc:
#     source "$HOME/.local/share/cla/cdx.bash"
#
# Same commands, layout and behaviour as cdx.zsh (see that file and README.md).
# Needs bash 4.4+ and GNU coreutils/findutils.
#
# Layout:
#     $CDX_ROOT/.codex/          base CODEX_HOME: all shared state + the base account's
#                                own auth.json.  Its account name is in .codex/.cdx-name.
#     $CDX_ROOT/.codex_<name>/   overlay account: real auth.json (and the other private
#                                entries below), every other top-level entry of .codex
#                                symlinked in.  Marker file .cdx-overlay.
# CDX_ROOT defaults to $HOME.  Sourcing exports CODEX_HOME from the default account
# (only when CODEX_HOME is unset and the default is an overlay) and prints nothing.

if [[ -z ${BASH_VERSINFO-} ]] || (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
  printf 'cdx: bash 4.4 or newer is required (this is %s)\n' "${BASH_VERSION:-not bash}" >&2
  return 1 2>/dev/null || exit 1
fi

# Per-account entries, never linked to the base.  app-server-* keep a separate
# managed daemon per login (a shared daemon would talk with the base account's token).
declare -ga CDX_PRIVATE=(auth.json auth.json.lock auth.lock app-server-control app-server-daemon
                         installation_id models_cache.json .tmp tmp)

# ---------------------------------------------------------------- helpers
# Results come back in REPLY (scalar) and _cdx_reply (array); cdx() declares both local.

_cdx_err() { printf 'cdx: %s\n' "$*" >&2; }

_cdx_root() { local r=${CDX_ROOT:-$HOME}; [[ $r == / ]] || r=${r%/}; REPLY=$r; }

_cdx_valid_name() { [[ -n ${1-} && $1 != *[!A-Za-z0-9-]* ]]; }
_cdx_reserved() {
  case ${1-} in ls|use|default|to|doctor|add|path|sync|help|base) return 0 ;; esac
  return 1
}

_cdx_in() {
  local x=$1 e
  shift
  for e in "$@"; do [[ $e == "$x" ]] && return 0; done
  return 1
}

_cdx_abs() { REPLY=$(command realpath -m -- "$1" 2>/dev/null) || REPLY=$1; }

_cdx_join() {
  local out=
  (( $# )) && printf -v out '%s, ' "$@"
  REPLY=${out%, }
}

# Entry names (top level) that are private or cdx's own.
_cdx_is_private() { [[ ${1-} == .cdx-* ]] || _cdx_in "${1-}" "${CDX_PRIVATE[@]}"; }

# REPLY = name of the base account (.codex/.cdx-name, default "main").
_cdx_base_name() {
  local root n= f
  _cdx_root; root=$REPLY
  f=$root/.codex/.cdx-name
  if [[ -r $f ]]; then n=$(<"$f"); n=${n%%$'\n'*}; n=${n//[[:space:]]/}; fi
  _cdx_valid_name "$n" || n=main
  REPLY=$n
}

# _cdx_reply = account names (base first, then overlays sorted).
_cdx_accounts() {
  local root d n base
  local -a ov=()
  _cdx_root; root=$REPLY
  _cdx_reply=()
  [[ -d $root/.codex && ! -L $root/.codex ]] || return 0
  _cdx_base_name; base=$REPLY
  while IFS= read -r -d '' d; do
    [[ -e $d/.cdx-overlay ]] || continue
    n=${d##*/}; n=${n#.codex_}
    _cdx_valid_name "$n" && ! _cdx_reserved "$n" && [[ $n != "$base" ]] || continue
    ov+=("$n")
  done < <(command find "$root" -mindepth 1 -maxdepth 1 -type d -name '.codex_*' -print0 2>/dev/null | LC_ALL=C command sort -z)
  _cdx_reply=("$base" "${ov[@]}")
}

# REPLY = CODEX_HOME dir for an account name (no existence check).
_cdx_dir_of() {
  local root base
  _cdx_root; root=$REPLY
  _cdx_base_name; base=$REPLY
  if [[ $1 == "$base" ]]; then REPLY=$root/.codex; else REPLY=$root/.codex_$1; fi
}

_cdx_resolve() {
  local name=${1-}
  _cdx_valid_name "$name" || { _cdx_err "'$name' is not an account name"; return 2; }
  _cdx_accounts
  if ! _cdx_in "$name" "${_cdx_reply[@]}"; then
    _cdx_join "${_cdx_reply[@]}"
    _cdx_err "unknown account '$name' (known: $REPLY)"
    return 1
  fi
  _cdx_dir_of "$name"
}

# REPLY = account of this shell (CODEX_HOME unset = base).
_cdx_current() {
  local cur n
  local -a names
  _cdx_accounts
  names=("${_cdx_reply[@]}")
  (( ${#names[@]} )) || return 1
  if [[ -z ${CODEX_HOME-} ]]; then REPLY=${names[0]}; return 0; fi
  _cdx_abs "$CODEX_HOME"; cur=$REPLY
  for n in "${names[@]}"; do
    _cdx_dir_of "$n"
    _cdx_abs "$REPLY"
    [[ $REPLY == "$cur" ]] && { REPLY=$n; return 0; }
  done
  return 1
}

_cdx_default() {
  local root f n
  _cdx_root; root=$REPLY
  f=$root/.codex/.cdx-default
  [[ -r $f ]] || { _cdx_base_name; return 0; }
  n=$(<"$f"); n=${n%%$'\n'*}; n=${n//[[:space:]]/}
  _cdx_accounts
  if _cdx_valid_name "$n" && _cdx_in "$n" "${_cdx_reply[@]}"; then REPLY=$n; else _cdx_base_name; fi
}

# Login identity of an account dir: email (plan), "api-key", or "no-login".
# Decodes the id_token claims locally; never prints tokens.
_cdx_ident() {
  local a=$1/auth.json out
  [[ -f $a ]] || { REPLY=no-login; return; }
  command -v jq >/dev/null 2>&1 || { REPLY=logged-in; return; }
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
  local dir=$1 mode=${2-} root base e n p pa bad=0
  _cdx_root; root=$REPLY
  base=$root/.codex
  while IFS= read -r -d '' e; do
    n=${e##*/}
    _cdx_is_private "$n" && continue
    p=$dir/$n
    if [[ -L $p ]]; then
      _cdx_abs "$p"; pa=$REPLY
      _cdx_abs "$e"
      if [[ $pa != "$REPLY" ]]; then
        [[ $mode == report ]] && printf '%s\n' "  PROBLEM $n: symlink to $pa, expected base"
        bad=1
      fi
    elif [[ -e $p ]]; then
      [[ $mode == report ]] && printf '%s\n' "  PROBLEM $n: real file/dir in overlay, base copy is ignored for this account"
      bad=1
    else
      command ln -s -- "$e" "$p" || bad=1
    fi
  done < <(command find "$base" -mindepth 1 -maxdepth 1 -print0 2>/dev/null | LC_ALL=C command sort -z)
  # Entries codex created inside the overlay that the base lacks (e.g. a new sqlite
  # version after an update): they are not shared until moved into the base.
  while IFS= read -r -d '' p; do
    n=${p##*/}
    if [[ -L $p ]]; then
      if [[ ! -e $p ]]; then
        [[ $mode == report ]] && printf '%s\n' "  PROBLEM $n: broken symlink"
        bad=1
      fi
      continue
    fi
    _cdx_is_private "$n" && continue
    [[ -e $base/$n ]] && continue
    [[ $mode == report ]] && printf '%s\n' "  PROBLEM $n: exists only in this overlay (not shared); move it into $base and re-run 'cdx sync' while codex is closed"
    bad=1
  done < <(command find "$dir" -mindepth 1 -maxdepth 1 -print0 2>/dev/null | LC_ALL=C command sort -z)
  return $bad
}

# --------------------------------------------------------------- subcommands

_cdx_cmd_help() {
  _cdx_join "${CDX_PRIVATE[@]}"
  printf '%s\n' 'usage: cdx [ls]                         list accounts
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
Per account: '"$REPLY"'.
ls columns: "*" = this shell, "d" = default, login, kind (base | overlay).
Env: CDX_ROOT (default $HOME).'
}

_cdx_cmd_ls() {
  local cur= def= n c m kind
  local -a names
  _cdx_accounts
  names=("${_cdx_reply[@]}")
  (( ${#names[@]} )) || { _cdx_err "no ~/.codex found"; return 1; }
  _cdx_current && cur=$REPLY
  _cdx_default && def=$REPLY
  for n in "${names[@]}"; do
    [[ $n == "$cur" ]] && c='*' || c=' '
    [[ $n == "$def" ]] && m='d' || m=' '
    [[ $n == "${names[0]}" ]] && kind=base || kind=overlay
    _cdx_dir_of "$n"; _cdx_ident "$REPLY"
    printf '%s%s %-14s %-8s %s\n' "$c" "$m" "$n" "$kind" "$REPLY"
  done
}

_cdx_export() {   # set CODEX_HOME for account $1 (unset for the base)
  _cdx_accounts
  if [[ $1 == "${_cdx_reply[0]}" ]]; then unset CODEX_HOME; else _cdx_dir_of "$1"; export CODEX_HOME=$REPLY; fi
}

_cdx_cmd_use() {
  (( $# == 1 )) || { _cdx_err "usage: cdx use <account>"; return 2; }
  _cdx_resolve "$1" || return
  [[ -e $REPLY/.cdx-overlay ]] && _cdx_sync "$REPLY"
  _cdx_export "$1"
  printf '%s\n' "cdx: this shell now uses '$1' (CODEX_HOME=${CODEX_HOME:-unset → ~/.codex})"
}

_cdx_cmd_default() {
  (( $# == 1 )) || { _cdx_err "usage: cdx default <account>"; return 2; }
  local root
  _cdx_resolve "$1" || return
  _cdx_root; root=$REPLY
  printf '%s\n' "$1" >| "$root/.codex/.cdx-default" || { _cdx_err "cannot write default"; return 1; }
  _cdx_export "$1"
  printf '%s\n' "cdx: default account is '$1'; this shell now uses it"
}

_cdx_cmd_path() {
  (( $# <= 1 )) || { _cdx_err "usage: cdx path [account]"; return 2; }
  if (( $# )); then _cdx_resolve "$1" || return
  else _cdx_current || { _cdx_err "CODEX_HOME=${CODEX_HOME-} is not a known account"; return 1; }; _cdx_dir_of "$REPLY"; fi
  printf '%s\n' "$REPLY"
}

_cdx_cmd_run() {
  local name=$1 dir
  shift
  _cdx_resolve "$name" || return
  dir=$REPLY
  [[ -e $dir/.cdx-overlay ]] && _cdx_sync "$dir"
  CODEX_HOME=$dir command codex "$@"
}

_cdx_cmd_sync() {
  local n rc=0
  local -a names
  if (( $# )); then names=("$@"); else _cdx_accounts; names=("${_cdx_reply[@]:1}"); fi
  for n in "${names[@]}"; do
    _cdx_resolve "$n" || return
    [[ -e $REPLY/.cdx-overlay ]] || { _cdx_err "'$n' is the base account; nothing to link"; continue; }
    printf '%s\n' "sync $n"
    _cdx_sync "$REPLY" report || rc=1
  done
  return $rc
}

_cdx_cmd_add() {
  local name=${1-} root dir base
  local -a extra=("${@:2}")
  _cdx_valid_name "$name" || { _cdx_err "usage: cdx add <name> [--device-auth]  (letters, digits, '-')"; return 2; }
  _cdx_reserved "$name" && { _cdx_err "add: '$name' is reserved"; return 2; }
  _cdx_accounts
  _cdx_in "$name" "${_cdx_reply[@]}" && { _cdx_err "add: account '$name' already exists"; return 1; }
  _cdx_root; root=$REPLY
  base=$root/.codex
  [[ -d $base ]] || { _cdx_err "add: $base missing; log in with plain 'codex login' first (that becomes the base account)"; return 1; }
  dir=$root/.codex_$name
  [[ -e $dir || -L $dir ]] && { _cdx_err "add: $dir already exists"; return 1; }
  command mkdir -m 700 -- "$dir" || return 1
  : >| "$dir/.cdx-overlay"
  _cdx_sync "$dir"
  _cdx_accounts
  printf '%s\n' "cdx: created $dir; logging in (base account '${_cdx_reply[0]}' is untouched)"
  CODEX_HOME=$dir command codex login "${extra[@]}" || { _cdx_err "login failed; retry: CODEX_HOME=$dir codex login"; return 1; }
  _cdx_ident "$dir"
  printf '%s\n' "cdx: '$name' logged in as $REPLY"
}

# cdx to [acct] [session-id-or-name | --last]: resume a conversation as another account.
# State is shared, so the same thread continues (no copy).  Without a session the
# codex picker opens (filtered to this folder).  Close the session in the other
# account first; two writers on one thread is asking for trouble.
_cdx_cmd_to() {
  local target= src i dir
  local -a names rest
  _cdx_accounts
  names=("${_cdx_reply[@]}")
  if [[ -n ${1-} && $1 != -* ]] && _cdx_in "$1" "${names[@]}"; then target=$1; shift; fi
  rest=("$@")
  _cdx_current || { _cdx_err "to: CODEX_HOME=${CODEX_HOME-} is not a known account"; return 1; }
  src=$REPLY
  if [[ -z $target ]]; then
    for i in "${!names[@]}"; do [[ ${names[i]} == "$src" ]] && break; done
    target=${names[(i + 1) % ${#names[@]}]}
  fi
  [[ $target == "$src" ]] && { _cdx_err "to: '$target' is already this shell's account"; return 1; }
  _cdx_dir_of "$target"; dir=$REPLY
  [[ -e $dir/.cdx-overlay ]] && _cdx_sync "$dir"
  printf '%s\n' "cdx: $src -> $target" >&2
  CODEX_HOME=$dir command codex resume "${rest[@]}"
}

_cdx_cmd_doctor() {
  (( $# )) && { _cdx_err "doctor takes no arguments"; return 2; }
  local root base n dir perm bad=0
  local -a names
  _cdx_root; root=$REPLY
  base=$root/.codex
  _cdx_accounts
  names=("${_cdx_reply[@]}")
  (( ${#names[@]} )) || { printf '%s\n' "PROBLEM $base missing"; return 1; }
  printf '%s\n' "cdx doctor: base $base (account '${names[0]}')"
  for n in "${names[@]}"; do
    _cdx_dir_of "$n"; dir=$REPLY
    _cdx_ident "$dir"
    printf '%s\n' "account $n: $REPLY"
    if [[ -f $dir/auth.json ]]; then
      perm=$(command stat -L -c %a -- "$dir/auth.json" 2>/dev/null)
      if [[ $perm == 600 ]]; then printf '%s\n' "  ok      auth.json mode 600"
      else printf '%s\n' "  PROBLEM auth.json mode $perm, expected 600"; bad=$(( bad + 1 )); fi
    fi
    [[ -L $dir/auth.json ]] && { printf '%s\n' "  PROBLEM auth.json is a symlink (must be per-account)"; bad=$(( bad + 1 )); }
    if [[ $n != "${names[0]}" ]]; then
      if _cdx_sync "$dir" report; then printf '%s\n' "  ok      shared entries linked"; else bad=$(( bad + 1 )); fi
    fi
  done
  _cdx_default; printf '%s\n' "info    default account: $REPLY"
  (( bad )) && { printf '%s\n' "cdx doctor: $bad problem(s)"; return 1; }
  printf '%s\n' "cdx doctor: clean"
}

# ------------------------------------------------------------------ cdx

cdx() {
  local REPLY
  local -a _cdx_reply=()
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
  local REPLY cur=${COMP_WORDS[COMP_CWORD]}
  local -a _cdx_reply=()
  COMPREPLY=()
  _cdx_accounts
  if (( COMP_CWORD == 1 )); then
    mapfile -t COMPREPLY < <(compgen -W "ls use default to add sync doctor path help ${_cdx_reply[*]}" -- "$cur")
    return 0
  fi
  case ${COMP_WORDS[1]} in
    use|default|path|sync|to)
      (( COMP_CWORD == 2 )) && mapfile -t COMPREPLY < <(compgen -W "${_cdx_reply[*]}" -- "$cur") ;;
    ls|doctor|add|help) ;;
    *) compopt -o default 2>/dev/null ;;
  esac
  return 0
}

_cdx_setup() {
  local REPLY name
  local -a _cdx_reply=()
  complete -F _cdx_complete cdx 2>/dev/null
  [[ -z ${CODEX_HOME-} ]] || return 0
  _cdx_default || return 0
  name=$REPLY
  _cdx_accounts
  [[ $name == "${_cdx_reply[0]}" ]] && return 0
  _cdx_dir_of "$name"
  export CODEX_HOME=$REPLY
}
_cdx_setup
unset -f _cdx_setup
