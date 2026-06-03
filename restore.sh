#!/usr/bin/env bash
#
# restore.sh — engine for the /restore skill.
# Finds recent Claude Code sessions you participated in, grouped by git repo,
# and reopens chosen ones in separate Termius tabs.
#
# Subcommands:
#   restore.sh scan  --days N
#       List repos with sessions you messaged in over the last N days.
#       Output (TSV): <count>\t<repo_label>\t<repo_path>
#
#   restore.sh list  --days N --repo PATH [--repo PATH ...] [--print]
#       Show the sessions that would be reopened for the chosen repos.
#       Without --print: human summary + a final "TOTAL: N" line.
#       With --print:    one `cd ... && claude --resume ...` command per line.
#
#   restore.sh open  --days N [--repo PATH ...] [--max N] [--opener cmux|termius|print]
#       New tab/workspace per session, auto-run `claude --resume`.
#       Opener auto-selects: cmux when run inside a cmux terminal, else Termius.
#       --repo is optional; with none, acts on ALL genuine repos in the window.
#       --max N caps to the newest N sessions (applies to list + open).
#
# By default only GENUINE hand-typed sessions are shown — automated agent/cron
# runs (first message like "You are ...", "test 1", "config", "Generate a simple
# JSON") are filtered out. Pass --all to include them.
#
# Speed: per-file parse results are cached in .scan-cache.json keyed by mtime, so
# repeat scans only re-read changed transcripts (cold ~14s, warm <1s here).
#
# Tunables (env vars):
#   RESTORE_OPENER=cmux|termius|print     force the opener (default: auto)
#   NEW_TAB_DELAY=1.5                      seconds to wait after the new-tab key
#   RESTORE_NEW_TAB_KEY=l                  Termius "new local terminal" key (with Cmd)
#   RESTORE_CLAUDE_FLAGS=--dangerously-skip-permissions   flags appended to claude
#
set -euo pipefail

NEW_TAB_DELAY="${NEW_TAB_DELAY:-1.5}"
RESTORE_NEW_TAB_KEY="${RESTORE_NEW_TAB_KEY:-l}"
RESTORE_CLAUDE_FLAGS="${RESTORE_CLAUDE_FLAGS:---dangerously-skip-permissions}"
SPLIT_DELAY="${RESTORE_SPLIT_DELAY:-0.7}"   # wait after new-split before `send`

SUB="${1:-}"
[ -n "$SUB" ] && shift || true

DAYS=1
PRINT=0
GENUINE=1
MAX=0
FLAT="${RESTORE_CMUX_FLAT:-0}"
OPENER="${RESTORE_OPENER:-}"
REPOS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --days)    DAYS="${2:-1}"; shift 2 ;;
    --repo)    REPOS+=("${2:-}"); shift 2 ;;
    --print)   PRINT=1; shift ;;
    --all)     GENUINE=0; shift ;;
    --genuine) GENUINE=1; shift ;;
    --max)     MAX="${2:-0}"; shift 2 ;;
    --flat)    FLAT=1; shift ;;
    --opener)  OPENER="${2:-}"; shift 2 ;;
    *)         shift ;;
  esac
done

# Opener: cmux (CLI workspaces) | termius (GUI keystrokes) | print (just emit cmds).
# Default to cmux when we're running inside a cmux terminal (its CLI needs that
# context); otherwise fall back to the Termius GUI driver.
if [ -z "$OPENER" ]; then
  if [ -n "${CMUX_WORKSPACE_ID:-}" ]; then OPENER=cmux; else OPENER=termius; fi
fi

cmux_bin() {
  if command -v cmux >/dev/null 2>&1; then
    command -v cmux
  elif [ -x /Applications/cmux.app/Contents/Resources/bin/cmux ]; then
    echo /Applications/cmux.app/Contents/Resources/bin/cmux
  fi
}

usage() {
  echo "usage: restore.sh {scan|list|open} --days N [--repo PATH ...] [--max N] [--print] [--all] [--opener cmux|termius|print]" >&2
  echo "       (list/open with no --repo act on ALL genuine repos in the window; --max caps to the newest N)" >&2
  exit 2
}

# ---- Detection: all qualifying sessions, newest first ----------------------
# Emits TSV: <sid>\t<cwd>\t<repo_path>\t<repo_label>\t<last_iso>\t<description>
detect() {
  python3 - "$DAYS" "$GENUINE" <<'PY'
import concurrent.futures, json, os, subprocess, sys
from datetime import datetime, timedelta, timezone

days = float(sys.argv[1])
genuine = len(sys.argv) > 2 and sys.argv[2] == "1"
projects = os.path.expanduser("~/.claude/projects")
cutoff = datetime.now(timezone.utc) - timedelta(days=days)

def is_agent(first):
    # Automated agent/cron/test runs whose first "user" message is a system-style
    # prompt or a throwaway, not something a human typed in a chat.
    if not first:
        return True
    t = first.strip().lower()
    if t.startswith(("you are ", "you're ", "generate a simple json", "test ")):
        return True
    if t in ("config", "test", "test prompt"):
        return True
    return False

_cache = {}
def resolve_repo(cwd):
    if cwd in _cache:
        return _cache[cwd]
    key = cwd
    label = os.path.basename(cwd.rstrip("/")) or cwd
    if os.path.isdir(cwd):
        try:
            r = subprocess.run(
                ["git", "-C", cwd, "rev-parse",
                 "--path-format=absolute", "--git-common-dir"],
                capture_output=True, text=True)
            if r.returncode == 0 and r.stdout.strip():
                gd = r.stdout.strip()
                root = os.path.dirname(gd) if os.path.basename(gd) == ".git" else gd
                key = root
                label = os.path.basename(root.rstrip("/")) or root
        except Exception:
            pass
    _cache[cwd] = (key, label)
    return key, label

# Per-file extraction cache: a finished transcript never changes, so once parsed
# it is recalled by (path, mtime) instead of re-read. This is what makes repeat
# runs fast — the thousands of done bot files become pure cache hits.
CACHE = os.path.expanduser("~/.claude/skills/restore/.scan-cache.json")
try:
    cache = json.load(open(CACHE))
except Exception:
    cache = {}

def parse_file(args):
    # Returns (fp, entry). entry is cached verbatim and is mode-independent:
    #   {"m":mtime, "bad":True}                              -> unusable
    #   {"m":mtime, "cwd","desc","agent":bool, "last":iso?}  -> usable
    fp, mtime = args
    ent = cache.get(fp)
    if ent and ent.get("m") == mtime:            # unchanged file -> cache hit
        return (fp, ent)

    cwd = first = None
    last_ts = None
    agent = False
    try:
        with open(fp, errors="ignore") as fh:
            for line in fh:
                try:
                    d = json.loads(line)
                except Exception:
                    continue
                if cwd is None and isinstance(d.get("cwd"), str):
                    cwd = d["cwd"]
                if d.get("type") == "user" and not d.get("isMeta"):
                    msg = d.get("message", {}) or {}
                    c = msg.get("content", "")
                    if isinstance(c, list):
                        c = " ".join(x.get("text", "") for x in c
                                      if isinstance(x, dict) and x.get("type") == "text")
                    c = " ".join((c or "").split())
                    if c and not c.startswith("This session is being continued"):
                        if first is None:
                            first = c
                            agent = is_agent(first)
                            if agent:
                                break            # bot: stop without reading the rest
                        last_ts = d.get("timestamp") or last_ts
    except OSError:
        return (fp, {"m": mtime, "bad": True})

    if not cwd or not first:
        return (fp, {"m": mtime, "bad": True})
    return (fp, {"m": mtime, "cwd": cwd, "desc": first[:64],
                 "agent": agent, "last": last_ts})

# Cheap stat-only walk to gather in-window candidate files.
candidates = []
for dirpath, _dirs, files in os.walk(projects):
    if os.sep + "subagents" in dirpath:          # skip subagent transcripts
        continue
    if genuine and dirpath.rstrip(os.sep).endswith("-bots"):  # skip bot namespaces
        continue
    for fn in files:
        if not fn.endswith(".jsonl"):
            continue
        fp = os.path.join(dirpath, fn)
        try:
            mtime = os.path.getmtime(fp)
        except OSError:
            continue
        if datetime.fromtimestamp(mtime, timezone.utc) < cutoff:
            continue
        candidates.append((fp, mtime))

# Read candidates in parallel — the work is I/O-bound (thousands of file opens).
rows = []
fresh = {}
workers = min(32, (os.cpu_count() or 4) * 4)
with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
    for fp, ent in ex.map(parse_file, candidates):
        fresh[fp] = ent
        if ent.get("bad"):
            continue
        if genuine and ent.get("agent"):         # automated run
            continue
        last = ent.get("last")
        if last:
            try:
                last_dt = datetime.fromisoformat(last.replace("Z", "+00:00"))
            except Exception:
                last_dt = datetime.fromtimestamp(ent["m"], timezone.utc)
        else:
            last_dt = datetime.fromtimestamp(ent["m"], timezone.utc)
        if last_dt < cutoff:                      # window on last human message
            continue
        if not os.path.isdir(ent["cwd"]):         # worktree deleted — not resumable
            continue
        rows.append((last_dt, os.path.basename(fp)[:-6], ent["cwd"], ent["desc"]))

cache.update(fresh)                               # persist (merge) for next run
try:
    tmp = CACHE + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(cache, fh)
    os.replace(tmp, CACHE)
except Exception:
    pass

rows.sort(reverse=True)                           # newest first
seen = set()                                      # dedup by session id (copies/worktrees)
for last_dt, sid, cwd, desc in rows:
    if sid in seen:
        continue
    seen.add(sid)
    key, label = resolve_repo(cwd)               # resolve only kept rows (cached)
    print("\t".join([sid, cwd, key, label, last_dt.isoformat(), desc]))
PY
}

case "$SUB" in
  scan)
    detect | awk -F'\t' '
      NF>=5 { c[$3]++; lbl[$3]=$4; if ($5 > recent[$3]) recent[$3]=$5 }
      END   { for (k in c) print recent[k]"\t"c[k]"\t"lbl[k]"\t"k }
    ' | sort -r | cut -f2-
    ;;

  list|open)
    ALL="$(detect)"

    want() {
      [ "${#REPOS[@]:-0}" -gt 0 ] || return 0     # no --repo => all repos
      for r in "${REPOS[@]}"; do [ "$1" = "$r" ] && return 0; done
      return 1
    }

    SELECTED=""
    COUNT=0
    while IFS=$'\t' read -r sid cwd repo label last desc; do
      [ -n "$sid" ] || continue
      want "$repo" || continue
      [ "$MAX" -gt 0 ] && [ "$COUNT" -ge "$MAX" ] && break   # cap to newest --max
      SELECTED="${SELECTED}${sid}	${cwd}	${label}	${desc}
"
      COUNT=$((COUNT + 1))
    done <<EOF
$ALL
EOF

    if [ "$COUNT" -eq 0 ]; then
      echo "No matching sessions in the last ${DAYS} day(s)."
      exit 0
    fi

    if [ "$SUB" = "list" ] && [ "$PRINT" -eq 1 ]; then
      printf '%s' "$SELECTED" | while IFS=$'\t' read -r sid cwd label desc; do
        [ -n "$sid" ] || continue
        printf 'cd "%s" && claude --resume %s %s\n' "$cwd" "$sid" "$RESTORE_CLAUDE_FLAGS"
      done
      exit 0
    fi

    if [ "$SUB" = "list" ]; then
      i=0
      printf '%s' "$SELECTED" | while IFS=$'\t' read -r sid cwd label desc; do
        [ -n "$sid" ] || continue
        i=$((i + 1))
        printf '  %d. [%s] %s\n     %s  ·  resume %s\n' \
          "$i" "$label" "${desc:-(no description)}" "$cwd" "$sid"
      done
      echo
      echo "TOTAL: ${COUNT}"
      exit 0
    fi

    # SUB = open — dispatch to the chosen opener
    case "$OPENER" in
      cmux)
        CMUX_BIN="$(cmux_bin)"
        [ -n "$CMUX_BIN" ] || { echo "cmux not found on PATH or in /Applications/cmux.app" >&2; exit 1; }
        UUID='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
        TAB="$(printf '\t')"
        if [ "$FLAT" = 1 ]; then
          # --flat: every session is a TAB (surface) in the CURRENT pane, repo-ordered.
          printf '%s' "$SELECTED" | sort -t"$TAB" -k3,3 -s | while IFS="$TAB" read -r sid cwd label desc; do
            [ -n "$sid" ] || continue
            name="$(basename "$cwd")"
            surf="$("$CMUX_BIN" new-surface --type terminal --focus false 2>/dev/null \
                    | grep -oiE "surface:[0-9]+|$UUID" | head -1 || true)"
            if [ -z "$surf" ]; then
              echo "  ! [$label] $name ($sid) — cmux refused; run this from inside a cmux terminal" >&2
              continue
            fi
            "$CMUX_BIN" rename-tab --surface "$surf" "$name" >/dev/null 2>&1 || true
            sleep 0.2
            "$CMUX_BIN" send --surface "$surf" "cd \"$cwd\" && claude --resume $sid $RESTORE_CLAUDE_FLAGS"'\n' >/dev/null 2>&1 || true
            echo "  + [$label] $name -> $surf"
          done
          echo
          echo "Done — ${COUNT} tab(s) in this pane."
        else
          # default: one WORKSPACE per repo; each session a SPLIT PANE inside it,
          # tiled so all are visible at once. First session runs in the workspace's
          # initial pane (via --command). Each extra session splits the previous
          # pane (alternating right/down); new-split returns the new surface ref,
          # which we feed the resume command via `send`.
          printf '%s' "$SELECTED" | sort -t"$TAB" -k3,3 -s | (
            prev=""; ws=""; lastsurf=""; n=0
            while IFS="$TAB" read -r sid cwd label desc; do
              [ -n "$sid" ] || continue
              name="$(basename "$cwd")"
              cmd="cd \"$cwd\" && claude --resume $sid $RESTORE_CLAUDE_FLAGS"
              if [ "$label" != "$prev" ]; then
                ws="$("$CMUX_BIN" new-workspace --name "$label" --cwd "$cwd" --command "$cmd" --focus false 2>/dev/null \
                      | grep -oiE "workspace:[0-9]+|$UUID" | head -1 || true)"
                prev="$label"; lastsurf=""; n=1
                if [ -n "$ws" ]; then
                  echo "  + [$label] workspace $ws  (pane 1: $name)"
                else
                  echo "  ! [$label] workspace — cmux refused; run this from inside a cmux terminal" >&2
                fi
              elif [ -n "$ws" ]; then
                n=$((n + 1))
                if [ $((n % 2)) -eq 0 ]; then dir=right; else dir=down; fi
                # Always split via --workspace (proven form; --surface returns no
                # output). --focus true moves the active surface to this new pane so
                # the next split cascades off it instead of re-splitting pane 1.
                out="$("$CMUX_BIN" new-split "$dir" --workspace "$ws" --focus true 2>/dev/null || true)"
                surf="$(printf '%s' "$out" | grep -oiE "surface:[0-9]+|$UUID" | head -1 || true)"
                if [ -n "$surf" ]; then
                  sleep "$SPLIT_DELAY"   # let the new shell come up before typing
                  # NB: surface refs are workspace-scoped — send MUST pass --workspace,
                  # else it resolves the ref in the caller's workspace ("not a terminal").
                  "$CMUX_BIN" send --workspace "$ws" --surface "$surf" "$cmd"'\n' >/dev/null 2>&1 || true
                  echo "      split $dir (pane $n): $name -> $surf"
                else
                  echo "  ! [$label] split $name failed: ${out:-no output}" >&2
                fi
              else
                echo "  ! [$label] $name — no workspace (parent failed)" >&2
              fi
            done
          )
          echo
          echo "Done — ${COUNT} session(s): one workspace per repo, sessions tiled as split panes."
        fi
        ;;

      print)
        printf '%s' "$SELECTED" | while IFS=$'\t' read -r sid cwd label desc; do
          [ -n "$sid" ] || continue
          printf 'cd "%s" && claude --resume %s %s\n' "$cwd" "$sid" "$RESTORE_CLAUDE_FLAGS"
        done
        ;;

      *)  # termius — drive the GUI via osascript keystrokes
        printf '%s' "$SELECTED" | while IFS=$'\t' read -r sid cwd label desc; do
          [ -n "$sid" ] || continue
          cmd="cd \"$cwd\" && claude --resume $sid $RESTORE_CLAUDE_FLAGS"
          osascript - "$cmd" "$NEW_TAB_DELAY" "$RESTORE_NEW_TAB_KEY" <<'OSA'
on run argv
    set theCmd to item 1 of argv
    set tabDelay to (item 2 of argv) as real
    set tabKey to item 3 of argv
    tell application "Termius" to activate
    delay 0.5
    tell application "System Events"
        keystroke tabKey using command down   -- new local terminal tab
        delay tabDelay
        keystroke theCmd
        key code 36                           -- Return
    end tell
end run
OSA
          sleep 1
        done
        echo
        echo "Done — opened ${COUNT} Termius tab(s)."
        ;;
    esac
    ;;

  *)
    usage
    ;;
esac
