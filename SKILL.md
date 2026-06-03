---
name: restore
description: Reopen recent Claude Code sessions (chats you participated in) for chosen git repos, each in its own terminal tab/workspace (cmux or Termius). Use when the user types /restore or asks to reopen, restore, or resume their recent chats/sessions for one or more repos.
---

# /restore — reopen recent sessions in terminal tabs/workspaces

Finds Claude Code sessions the user sent messages in over the last N days,
groups them by git repo, lets the user pick repos, and reopens each session in
its own terminal running `claude --resume`. The opener auto-selects: a **cmux**
workspace when run inside cmux, otherwise a **Termius** tab.

The engine is `restore.sh` (same directory). Run it with `bash`. Never read or
re-implement its logic — just call its subcommands and act on the output.

Only GENUINE hand-typed sessions are shown by default (automated agent/cron runs
are filtered out); pass `--all` to include them. `--repo` is optional — with none,
commands act on all genuine repos in the window.

## Workflow

Follow these steps in order. Do not skip the confirmation step.

1. **Ask the time window.** Use `AskUserQuestion`: "How many days back should I
   look?" with options `1 day` (default — list it first), `3 days`, `7 days`.
   The user can also type a custom number. Call the result `N`.

2. **Scan for repos.** Run:
   `bash ~/.claude/skills/restore/restore.sh scan --days N`
   Output is TSV, one repo per line: `<count>\t<repo_label>\t<repo_path>`.
   If output is empty, tell the user no sessions were found and stop.

3. **Let the user pick repos.** Present the repos via `AskUserQuestion` with
   `multiSelect: true` — one option per line, label `"<repo_label> — <count> chats"`,
   description = the repo path. Keep the user's selected `<repo_path>` values.

4. **List what would reopen.** Run:
   `bash ~/.claude/skills/restore/restore.sh list --days N --repo PATH [--repo PATH ...]`
   (one `--repo` per selected path). It prints a numbered session list ending
   with a `TOTAL: N` line.

5. **Confirm.** Show the user the list. If `TOTAL` is greater than 8, explicitly
   warn that it will open that many tabs. Ask the user to confirm (yes/no).
   If they decline, stop.

6. **Open.** On confirmation, run:
   `bash ~/.claude/skills/restore/restore.sh open --days N --repo PATH [--repo PATH ...]`
   The opener auto-selects (`cmux` inside cmux, else `termius`). Force one with
   `--opener cmux|termius|print`. cmux makes one workspace per session via
   `cmux new-workspace --cwd ... --command "claude --resume <id>"`; Termius drives
   the GUI (Cmd+L new tab, type the command, Return).

## If opening fails

- **cmux: "cmux refused; run this from inside a cmux terminal".** The cmux CLI
  reaches the app over a socket that needs caller context, so `open --opener cmux`
  only works when run from inside a cmux terminal. Either run it there, or use the
  `--print` fallback.
- **Termius: `osascript is not allowed to send keystrokes` (error 1002).**
  Keystroke automation lacks permission. Tell the user to grant **Accessibility**
  permission to **Termius** in System Settings → Privacy & Security →
  Accessibility, then retry.
- **Any terminal:** run the same `list` command with `--print` (or
  `open --opener print`) to get copy-paste `cd ... && claude --resume` commands.

## Tunables (env vars, rarely needed)

- `RESTORE_OPENER` (`cmux|termius|print`) — force the opener; default auto-selects.
- `NEW_TAB_DELAY` (default `1.5`) — Termius: seconds to wait after Cmd+L before typing.
- `RESTORE_NEW_TAB_KEY` (default `l`) — Termius new-local-terminal key (with Cmd).
- `RESTORE_CLAUDE_FLAGS` (default `--dangerously-skip-permissions`) — flags
  appended to every `claude --resume` command.

## Notes

- "Sessions you participated in" = at least one real user message that is not an
  auto-generated continuation summary. Automated agent/cron/test runs (first
  message like "You are ...", "test 1", "config") are filtered out by default;
  pass `--all` to include them.
- Sessions are deduped by id, so the same chat copied into multiple worktree
  namespaces appears once.
- All worktrees of a repo collapse into a single repo entry (resolved via
  `git --git-common-dir`).
- Parse results are cached in `.scan-cache.json` (keyed by file mtime) so repeat
  scans are sub-second; the first scan after new sessions re-reads only changes.
- Openers: `cmux` (one workspace per session; must run inside a cmux terminal),
  `termius` (GUI keystrokes), `print` (emit copy-paste commands — works anywhere).
