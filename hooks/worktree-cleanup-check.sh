#!/bin/sh
# worktree-cleanup-check: a Stop hook for coding agents (Claude Code, Codex CLI, Grok Build)
# that keeps the agent from ending its turn while finished git worktrees are still on disk.
# It only reports; the agent does the removal.
#
# A linked worktree counts as finished when all of these hold:
#   - its directory exists, it is not locked, and it is not the worktree the agent runs in,
#   - no tracked changes and no untracked files, whatever status.showUntrackedFiles says,
#   - every ignored file in it is disposable (node_modules, .venv, dist, ...): a worktree that
#     holds e.g. an ignored .env or a local database is kept,
#   - its HEAD commit is on a remote-tracking branch,
#   - it is not a fresh, untouched worktree (HEAD never moved) younger than the grace period.
#
# Modes:
#   (no args)  hook mode: reads hook JSON on stdin; exit 2 + message on stderr blocks the stop
#   --check    list finished and kept worktrees on stdout; exit 1 if any are finished
#   --help     usage
#
# Environment:
#   WORKTREE_CLEANUP_DISABLE=1           do nothing
#   WORKTREE_CLEANUP_GRACE_MINUTES=60    protect untouched worktrees younger than this
#   WORKTREE_CLEANUP_FETCH=1             `git fetch --prune` first, so remote refs are current
#   WORKTREE_CLEANUP_LANG=en|pl          message language
#   WORKTREE_CLEANUP_DISPOSABLE="..."    ignored names that may be deleted (replaces the default)
#   WORKTREE_CLEANUP_JQ=0                parse the hook input with sed even if jq is installed
#
# Requirements: POSIX sh, git >= 2.16, awk, sed, find. jq is used when present.

set -u
set -f # no globbing: patterns in DISPOSABLE are matched with case, never expanded
export GIT_OPTIONAL_LOCKS=0 # never take index.lock in a worktree another agent may be using

VERSION=1.3.0
GRACE=${WORKTREE_CLEANUP_GRACE_MINUTES:-60}
LANG_CODE=${WORKTREE_CLEANUP_LANG:-en}
DISPOSABLE=${WORKTREE_CLEANUP_DISPOSABLE:-"node_modules .pnpm-store bower_components .venv venv __pycache__ .pytest_cache .mypy_cache .ruff_cache .tox .nox dist build out target .next .nuxt .svelte-kit .turbo .parcel-cache .vite .cache coverage .nyc_output .gradle .DS_Store *.pyc *.log *.tsbuildinfo"}

usage() {
  sed -n '2,/^# Requirements/{s/^# \{0,1\}//;p;}' "$0"
}

mode=hook
case "${1:-}" in
  "") ;;
  --check) mode=check ;;
  --version) echo "$VERSION"; exit 0 ;;
  -h|--help) usage; exit 0 ;;
  *) echo "unknown option: $1 (try --help)" >&2; exit 64 ;;
esac

[ "${WORKTREE_CLEANUP_DISABLE:-0}" = 1 ] && exit 0
case "$GRACE" in ''|*[!0-9]*) GRACE=60 ;; esac

# --- hook input -------------------------------------------------------------------------------
# One JSON object on stdin. Claude Code and Codex use snake_case keys, Grok camelCase.
input=""
# json_get KEY: the top-level string or literal value of KEY, or nothing.
json_get() {
  if [ "${WORKTREE_CLEANUP_JQ:-1}" = 1 ] && command -v jq >/dev/null 2>&1; then
    printf '%s' "$input" | jq -r --arg k "$1" '.[$k] // empty | tostring' 2>/dev/null
  else
    # Fallback without escape decoding: values with \" \\ or \uXXXX come back cut short,
    # which only makes the cd below fail, so the hook then checks the process's own cwd.
    v=$(printf '%s' "$input" | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1)
    [ -n "$v" ] || v=$(printf '%s' "$input" | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\([a-z0-9]*\).*/\1/p" | head -n 1)
    printf '%s' "$v"
  fi
}

session=""
if [ "$mode" = hook ]; then
  input=$(cat | tr -d '\n')
  # Second round after a block: let the agent stop, never loop.
  [ "$(json_get stop_hook_active)" = true ] && exit 0
  [ "$(json_get stopHookActive)" = true ] && exit 0
  cwd=$(json_get cwd)
  [ -n "$cwd" ] && [ -d "$cwd" ] && { cd "$cwd" || exit 0; }
  session=$(json_get session_id)
  [ -n "$session" ] || session=$(json_get sessionId)
fi

git rev-parse --git-dir >/dev/null 2>&1 || exit 0
self=$(git rev-parse --show-toplevel 2>/dev/null || true)

if [ "${WORKTREE_CLEANUP_FETCH:-0}" = 1 ]; then
  GIT_TERMINAL_PROMPT=0 git fetch --all --prune --quiet >/dev/null 2>&1 || true
fi

# --- checks -----------------------------------------------------------------------------------
# HEAD never moved since the worktree was created: every reflog entry is the same commit.
untouched() {
  [ "$(git -C "$1" reflog show --format=%H HEAD 2>/dev/null | sort -u | wc -l | tr -d ' ')" -le 1 ]
}

# The worktree's .git file was written less than GRACE minutes ago.
young() {
  [ "$GRACE" -gt 0 ] && [ -n "$(find "$1/.git" -prune -mmin "-$GRACE" 2>/dev/null)" ]
}

disposable() {
  for pattern in $DISPOSABLE; do
    # shellcheck disable=SC2254 # pattern matching is the point
    case "$1" in $pattern) return 0 ;; esac
  done
  return 1
}

# why_keep WORKTREE: prints why the worktree must be kept, or nothing if it is finished.
why_keep() {
  # --untracked-files=normal overrides status.showUntrackedFiles=no, which would hide new files.
  # --ignored=matching lists each path an ignore rule matched (node_modules/ once, also nested),
  # not every file inside it.
  st=$(git -C "$1" status --porcelain --untracked-files=normal --ignored=matching \
    --ignore-submodules=none 2>/dev/null) || { echo "git status failed"; return; }
  if printf '%s\n' "$st" | grep -q '^[^!]'; then echo "uncommitted or untracked changes"; return; fi
  precious=$(printf '%s\n' "$st" | sed -n 's/^!! //p' | while IFS= read -r p; do
    p=${p#\"}; p=${p%\"}; p=${p%/}
    disposable "${p##*/}" || printf '%s ' "$p"
  done)
  if [ -n "$precious" ]; then echo "ignored files that may matter: ${precious% }"; return; fi
  head=$(git -C "$1" rev-parse --verify -q HEAD 2>/dev/null) || { echo "no HEAD"; return; }
  if [ -z "$(git -C "$1" for-each-ref --contains "$head" --count=1 --format='%(refname)' refs/remotes 2>/dev/null)" ]; then
    echo "HEAD not pushed"; return
  fi
  if untouched "$1" && young "$1"; then echo "fresh, untouched (grace period)"; return; fi
}

# One line per worktree: "<flag>\t<path>"; flag is -, locked, prunable or bare.
# The first line is the main worktree.
list=$(git worktree list --porcelain 2>/dev/null | awk '
  /^worktree /  { if (p != "") print f "\t" p; p = substr($0, 10); f = "-"; next }
  /^bare$/      { f = "bare" }
  /^locked/     { f = "locked" }
  /^prunable/   { f = "prunable" }
  END           { if (p != "") print f "\t" p }')

tab=$(printf '\t')
nl='
'
finished=""
kept=""
first=1
while IFS="$tab" read -r flag wt; do
  [ -n "$wt" ] || continue
  if [ "$first" = 1 ]; then first=0; continue; fi
  case "$flag" in
    locked) reason="locked" ;;
    prunable|bare) continue ;;
    *)
      if [ ! -d "$wt" ]; then continue
      elif [ "$wt" = "$self" ]; then reason="the agent is working in it"
      else reason=$(why_keep "$wt")
      fi ;;
  esac
  if [ -z "$reason" ]; then finished="$finished  $wt$nl"
  else kept="$kept  $wt  ($reason)$nl"
  fi
done <<EOF
$list
EOF

# --- output -----------------------------------------------------------------------------------
if [ "$mode" = check ]; then
  if [ -n "$finished" ]; then printf 'Finished (safe to remove):\n%s' "$finished"; fi
  if [ -n "$kept" ]; then printf 'Kept:\n%s' "$kept"; fi
  if [ -z "$finished$kept" ]; then echo "No linked worktrees."; fi
  [ -z "$finished" ]
  exit $?
fi

[ -z "$finished" ] && exit 0

# Report the same list only once per session, for every agent: Grok sends no stop_hook_active,
# and on later turns an agent that deliberately kept a worktree (e.g. a running server) is not
# nagged again. A changed list is reported again. State lives under the user's own home, never
# in a shared /tmp, and is written with an atomic rename so a planted symlink is replaced,
# not followed.
if [ -n "$session" ]; then
  # Keep in sync with state_ok in plugins/disk-hygiene/hooks/disk-hygiene.sh (both hooks are
  # installed as standalone files, so the check is copied rather than shared).
  state_dir=${XDG_STATE_HOME:-$HOME/.local/state}/worktree-cleanup
  if (umask 077 && mkdir -p "$state_dir") 2>/dev/null &&
     [ -d "$state_dir" ] && [ ! -L "$state_dir" ] &&
     [ -n "$(find "$state_dir" -prune -user "$(id -u)" 2>/dev/null)" ]; then
    find "$state_dir" -type f -mtime +7 -exec rm -f {} + 2>/dev/null
    state="$state_dir/$(printf '%s' "$session" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-128)"
    if [ -f "$state" ] && [ ! -L "$state" ] && [ "$(cat "$state")" = "${finished%"$nl"}" ]; then
      exit 0
    fi
    (umask 077 && printf '%s' "$finished" >"$state.$$" && mv -f "$state.$$" "$state") 2>/dev/null ||
      rm -f "$state.$$"
  fi
fi

if [ "$LANG_CODE" = pl ]; then
  printf 'Skończone worktree (czyste, wypchnięte) wciąż leżą na dysku:\n%s' "$finished" >&2
  cat >&2 <<'MSG'
Usuń je przed zakończeniem: git worktree remove "<ścieżka>" (gałęzie zostają), potem git worktree prune.
Nie używaj --force. Mają tylko pliki do odtworzenia (np. node_modules), które zostaną skasowane.
Posprzątaj też ich zasoby (testowe bazy danych, kontenery, porty). Zostaw worktree, które są
w użyciu (np. z uruchomionym serwerem albo pracą innego agenta) i powiedz o nich użytkownikowi.
MSG
else
  printf 'Finished git worktrees (clean, already pushed) are still on disk:\n%s' "$finished" >&2
  cat >&2 <<'MSG'
Remove them before finishing: git worktree remove "<path>" (branches are kept), then git worktree prune.
Do not use --force. Their only ignored files are regenerable (e.g. node_modules), which get deleted.
Also clean up their per-worktree resources (test databases, containers, ports). Keep any worktree
that is still in use (e.g. a running dev server or another agent working in it) and tell the user
which ones you kept.
MSG
fi
exit 2
