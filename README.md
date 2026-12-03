# cla

Run several Claude Code accounts from one machine and share everything except the login.

Each account keeps its own credentials. Transcripts, file history, settings, `CLAUDE.md`, skills, plugins, agents, commands, rules and hooks are shared between accounts. When one account hits its usage limit, you can carry on the same conversation in another one with `cla to`.

`cdx` does the same for the OpenAI Codex CLI. It is optional.

Both tools work in zsh and in bash. `cla.zsh`/`cdx.zsh` and `cla.bash`/`cdx.bash` have the same commands, output and on-disk layout, so you can use one account from a zsh shell and another from a bash shell.

```
$ cla
*d work             creds     shared
   home             creds     shared
   client-x         creds     own-config

$ cla home                    # run claude as "home" (this invocation only)
$ cla use home                # switch this shell to "home"
$ cla to                      # fork this folder's conversation into the next account
```

## Requirements

- zsh, or bash 4.4+ (`cla` and `cdx` are shell functions)
- Linux with GNU coreutils, findutils and sed. `stat -c`, `find -printf` and `sed -i` are used, so stock macOS will not work.
- `jq` for `cla to` previews and the SessionStart hook
- `fzf` (optional) for the session picker; without it, zsh `select` is used
- Claude Code (`claude`) on `PATH`

## Install

```sh
git clone <this repo> ~/src/cla
cd ~/src/cla
./install.sh               # copies into ~/.local/share/cla and adds the source line
                           # to ~/.zshrc or ~/.bashrc, whichever matches $SHELL
./install.sh --shell bash  # pick the rc file yourself: zsh, bash or both
./install.sh --cdx         # also enables cdx
./install.sh --link        # symlink instead of copy, so a git pull updates it
./install.sh --no-rc       # print the source lines instead of adding them
```

Or by hand, in `~/.zshrc`:

```sh
source "$HOME/.local/share/cla/cla.zsh"
source "$HOME/.local/share/cla/cdx.zsh"    # optional
```

or in `~/.bashrc`:

```sh
source "$HOME/.local/share/cla/cla.bash"
source "$HOME/.local/share/cla/cdx.bash"   # optional
```

Installing does not touch any account directory.

## Layout

```
~/.claude_<name>/        one directory per account, used as CLAUDE_CONFIG_DIR
                         real: .credentials.json, .claude.json, sessions, history, caches
                         symlinks into ~/.claude_shared for everything shared
~/.claude_shared/        shared state
    default              name of the default account
    last/<shell pid>     session id recorded by cla-hook (used by `cla to`)
~/.claude -> ~/.claude_<default>
```

An account is any real directory `~/.claude_<name>` (letters, digits, `-`) that contains `.credentials.json` or `.claude.json`.

There are two sharing tiers. They are defined in `cla.zsh`, `cla.bash` and `migrate.sh`, and all three copies must match:

| Tier   | Items                                                                                                           | Shared                                                       |
|--------|-----------------------------------------------------------------------------------------------------------------|--------------------------------------------------------------|
| CORE   | `projects`, `file-history`                                                                                      | always                                                       |
| CONFIG | `settings.json`, `CLAUDE.md`, `RTK.md`, `skills`, `plugins`, `keybindings.json`, `agents`, `commands`, `rules`, `hooks` | unless the account dir contains a `.cla-own-config` marker |

## Migrating existing accounts

If you already have several `~/.claude_<name>` dirs, `migrate.sh` moves them to the shared layout:

```sh
~/.local/share/cla/migrate.sh            # dry run: prints every action, changes nothing
~/.local/share/cla/migrate.sh --apply    # does it
```

What it does:

- It refuses to run while any `claude` process is running, or when the dirs are on different filesystems.
- It makes a hardlink backup in `~/.claude_backup_<timestamp>/`. Credentials are not copied.
- It merges `projects/` and `file-history/` into `~/.claude_shared`. Identical files are dropped. When one file is a prefix of the other (an appended transcript), the longer one is kept. In a real conflict, the newer copy wins and the older one goes to `~/.claude_shared/conflicts/`.
- Accounts with the same `settings.json` share their CONFIG items. Any other account gets `.cla-own-config` and keeps its own.
- It removes stray `.claude*` symlinks inside account dirs.
- In your shell's rc file (`~/.zshrc` or `~/.bashrc`, chosen from `$SHELL`, or set `CLA_SHELL=zsh|bash`), it comments out old `alias switch_*` lines and adds the `source` line if it is missing.
- It sets the default account to the one `~/.claude` points at.
- A second `--apply` does nothing.

Every mutation goes through one function, which only touches paths under `CLA_ROOT`. Nothing is deleted recursively.

## Commands

```
cla [ls]                       list accounts (* = this shell, d = default)
cla <acct> [claude args...]    run claude as <acct> for one invocation
cla use <acct>                 use <acct> in this shell (exports CLAUDE_CONFIG_DIR)
cla default <acct>             default for new shells; re-points ~/.claude
cla to [acct] [session] [-p]   fork a conversation of this folder into another account
cla doctor                     read-only check of the layout
cla add <name>                 create an account, link it to the shared state, log in
cla path [acct]                print an account dir
```

### `cla to`

This command hands the current folder's conversation to another account (by default, the next one in `cla ls`). It always launches `claude --resume <id> --fork-session`, so the original transcript is never written to by two accounts.

It chooses the session in this order:

1. the session given as an argument
2. the session the SessionStart hook recorded for this terminal
3. a picker (`-p` skips straight to it)

Before launching, it asks: `[c]` continue with the full context, `[k]` compact first, `[q]` quit.

To track the exact session per terminal, add the hook to `~/.claude_shared/settings.json`. `migrate.sh` prints this snippet with the right path:

```json
{
  "hooks": {
    "SessionStart": [
      { "hooks": [ { "type": "command", "command": "/home/YOU/.local/share/cla/cla-hook" } ] }
    ]
  }
}
```

## cdx (Codex)

```
cdx [ls] | <acct> [codex args] | use | default | to [acct] [session|--last]
cdx add <name> [--device-auth] | sync [acct] | doctor | path [acct]
```

`~/.codex` is the base account. Each `~/.codex_<name>` is an overlay that holds its own `auth.json` and a few per-login runtime files. Every other entry is a symlink to `~/.codex`, so sessions, history, config and the state DB are shared. `cdx to` resumes the same thread under another login. Close the session in the first account before you do.

## Environment

| Variable             | Default    | Purpose                                              |
|----------------------|------------|------------------------------------------------------|
| `CLA_ROOT`           | `$HOME`    | directory holding the `.claude_*` dirs (useful for sandboxes) |
| `CLA_CHOICE`         | (unset)    | `c`, `k` or `q`: skip the keypress in `cla to`       |
| `CLA_COMPACT_PROMPT` | `/compact` | prompt sent for `[k]`                                |
| `CLA_PICK`           | (unset)    | session id that skips the picker (for tests)         |
| `CLA_SHELL`          | from `$SHELL` | `zsh` or `bash`: which rc file `migrate.sh` edits |
| `CLA_SKIP_PROC_CHECK`| (unset)    | `1` skips the running-claude check in `migrate.sh` (for tests) |
| `CDX_ROOT`           | `$HOME`    | same as `CLA_ROOT`, for cdx                          |

## Tests

```sh
tests/smoke.sh          # every installed shell
tests/smoke.sh bash     # one shell only
```

The test builds fake Claude and Codex accounts in a temp dir and runs `migrate.sh` (both the dry run and `--apply`, for a zsh and a bash rc file). It then runs `cla` and `cdx` in each shell, with stub `claude` and `codex` binaries that print what they were called with. Last, it checks that the zsh and bash versions print the same output for the same commands. Nothing outside the temp dir is touched, and the real `claude` and `codex` are never run.

## License

MIT
