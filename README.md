# claude-code-restore

A [Claude Code](https://docs.claude.com/en/docs/claude-code) skill that
reopens recent sessions you participated in — each in its own terminal
tab, split pane, or workspace.

Type `/restore` in Claude Code, pick how many days back to look, pick
which repos, and confirm. The skill scans `~/.claude/projects/` for the
sessions you actually typed in, groups them by git repo, and reopens each
one with `claude --resume <id>`.

The opener auto-selects:

- **cmux** workspace with split panes when run inside a [cmux](https://github.com/manaflow-ai/cmux) terminal
- **Termius** tab (via AppleScript keystrokes) otherwise
- **print** mode (just emit `cd ... && claude --resume` commands) anywhere

## Install

```sh
git clone https://github.com/decider/claude-code-restore.git
ln -s "$PWD/claude-code-restore" ~/.claude/skills/restore
```

Then type `/restore` in any Claude Code session.

## Requirements

- macOS
- `python3` and `git` on `PATH`
- For the **Termius** opener: grant Accessibility permission to Termius
  in *System Settings → Privacy & Security → Accessibility*, or
  keystroke automation fails with `osascript is not allowed to send
  keystrokes (1002)`.
- For the **cmux** opener: must be run from inside a cmux terminal (the
  cmux CLI talks to the app over a Unix socket that needs caller
  context). Outside cmux, `--opener print` always works.

## What "recent sessions you participated in" means

By default the skill only shows **genuine hand-typed sessions**:

- At least one real user message that isn't an auto-generated
  continuation summary.
- The first user message doesn't look like an automated agent/cron prompt
  (`You are ...`, `test 1`, `config`, `Generate a simple JSON`, etc.).
- The session's working directory still exists (otherwise `--resume`
  can't reopen it in place).

Pass `--all` to include automated runs.

## How it works

1. **Scan** — `restore.sh scan --days N` walks `~/.claude/projects/`,
   resolves each session's `cwd` to its git repo via
   `git --git-common-dir` (so all worktrees of a repo collapse into one
   entry), and prints `<count>\t<repo_label>\t<repo_path>`.
2. **List** — `restore.sh list --days N --repo PATH ...` shows the
   sessions that would reopen, with a `TOTAL: N` footer.
3. **Open** — `restore.sh open --days N --repo PATH ...` opens them.

Per-file parse results are cached in `.scan-cache.json` keyed by mtime,
so repeat scans are sub-second; the first scan after new sessions only
re-reads what changed.

## Subcommands

```
restore.sh scan  --days N
restore.sh list  --days N --repo PATH [--repo PATH ...] [--print]
restore.sh open  --days N [--repo PATH ...] [--max N] [--opener cmux|termius|print]
```

Flags:

- `--repo PATH` — restrict to one or more repos (repeatable). With none,
  acts on all genuine repos in the window.
- `--max N` — cap to the newest N sessions.
- `--all` — include automated agent/cron runs (default: only genuine).
- `--print` — emit `cd ... && claude --resume <id>` lines instead of
  opening anything.
- `--flat` — cmux only: every session becomes a tab in the current
  pane instead of one workspace per repo.

## Tunables (env vars)

| Var | Default | Meaning |
|---|---|---|
| `RESTORE_OPENER` | auto | Force `cmux`, `termius`, or `print` |
| `NEW_TAB_DELAY` | `1.5` | Termius: seconds to wait after Cmd+L before typing |
| `RESTORE_NEW_TAB_KEY` | `l` | Termius "new local terminal" key (used with Cmd) |
| `RESTORE_CLAUDE_FLAGS` | `--dangerously-skip-permissions` | Flags appended to every `claude --resume` |
| `RESTORE_SPLIT_DELAY` | `0.7` | cmux: seconds to wait after a new split before typing into it |
| `RESTORE_CMUX_FLAT` | `0` | cmux: `1` = tabs in current pane (same as `--flat`) |

## License

MIT
