#!/bin/sh
# worktree-cleanup-check: a Stop hook for coding agents (Claude Code, Codex CLI, Grok Build)
# that keeps the agent from ending its turn while finished git worktrees are still on disk.
#
# A linked worktree counts as finished when all of these hold:
#   - its directory exists and it is not locked,
#   - `git status --porcelain` is empty (no tracked changes, no untracked files; ignored files
#     such as node_modules are fine),
#   - its HEAD commit is on a remote-tracking branch,
#   - it is not a fresh, untouched worktree (HEAD never moved) younger than the grace period.
#
# Modes:
#   (no args)  hook mode: reads hook JSON on stdin; exit 2 + message on stderr blocks the stop
#   --check    report finished worktrees on stdout; exit 1 if any, 0 if none
#   --help     usage
#
# Environment:
#   WORKTREE_CLEANUP_DISABLE=1           do nothing
#   WORKTREE_CLEANUP_GRACE_MINUTES=60    protect untouched worktrees younger than this
#   WORKTREE_CLEANUP_FETCH=1             `git fetch --prune` first, so remote refs are current
#   WORKTREE_CLEANUP_LANG=en|pl          message language
#
# Requirements: POSIX sh, git >= 2.7, awk, sed, find.

set -u

VERSION=1.1.0
GRACE=${WORKTREE_CLEANUP_GRACE_MINUTES:-60}
LANG_CODE=${WORKTREE_CLEANUP_LANG:-en}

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

input=""
session=""
if [ "$mode" = hook ]; then
  # Hook payload: one JSON object. Claude Code and Codex use snake_case, Grok camelCase.
  input=$(cat | tr -d '\n')
  json_str() {
    printf '%s' "$input" | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1
  }
  # Second round after a block: let the agent stop, never loop.
  printf '%s' "$input" | grep -Eq '"(stop_hook_active|stopHookActive)"[[:space:]]*:[[:space:]]*true' && exit 0
  cwd=$(json_str cwd)
  [ -n "$cwd" ] && [ -d "$cwd" ] && { cd "$cwd" || exit 0; }
  session=$(json_str session_id)
  [ -n "$session" ] || session=$(json_str sessionId)
fi

git rev-parse --git-dir >/dev/null 2>&1 || exit 0

if [ "${WORKTREE_CLEANUP_FETCH:-0}" = 1 ]; then
  GIT_TERMINAL_PROMPT=0 git fetch --all --prune --quiet >/dev/null 2>&1 || true
fi

# HEAD never moved since the worktree was created: every reflog entry is the same commit.
untouched() {
  [ "$(git -C "$1" reflog show --format=%H HEAD 2>/dev/null | sort -u | wc -l | tr -d " ")" -le 1 ]
}

# The worktree's .git file was written less than GRACE minutes ago.
young() {
  [ "$GRACE" -gt 0 ] && [ -n "$(find "$1/.git" -prune -mmin "-$GRACE" 2>/dev/null)" ]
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
finished=""
first=1
while IFS="$tab" read -r flag wt; do
  [ -n "$wt" ] || continue
  if [ "$first" = 1 ]; then first=0; continue; fi
  [ "$flag" = "-" ] || continue
  [ -d "$wt" ] || continue
  status=$(git -C "$wt" status --porcelain 2>/dev/null) || continue
  [ -z "$status" ] || continue
  head=$(git -C "$wt" rev-parse --verify -q HEAD 2>/dev/null) || continue
  [ -n "$(git -C "$wt" for-each-ref --contains "$head" --count=1 --format='%(refname)' refs/remotes 2>/dev/null)" ] || continue
  if untouched "$wt" && young "$wt"; then continue; fi
  finished="$finished  $wt
"
done <<EOF
$list
EOF

if [ -z "$finished" ]; then
  [ "$mode" = check ] && [ "$LANG_CODE" != pl ] && echo "No finished worktrees."
  [ "$mode" = check ] && [ "$LANG_CODE" = pl ] && echo "Brak skończonych worktree."
  exit 0
fi

if [ "$mode" = check ]; then
  printf '%s' "$finished"
  exit 1
fi

# Agents without stop_hook_active (Grok): report the same list only once per session.
if [ -n "$session" ]; then
  state_dir="${TMPDIR:-/tmp}/worktree-cleanup-$(id -u)"
  mkdir -p "$state_dir" 2>/dev/null && chmod 700 "$state_dir" 2>/dev/null
  key=$(printf '%s' "$session" | tr -c 'A-Za-z0-9._-' '_')
  state="$state_dir/$key"
  [ -f "$state" ] && [ "$(cat "$state")" = "$(printf '%s' "$finished")" ] && exit 0
  printf '%s' "$finished" >"$state" 2>/dev/null
fi

if [ "$LANG_CODE" = pl ]; then
  printf 'Skończone worktree (czyste, wypchnięte) wciąż leżą na dysku:\n%s' "$finished" >&2
  cat >&2 <<'MSG'
Usuń je przed zakończeniem: git worktree remove "<ścieżka>" (gałęzie zostają), potem git worktree prune.
Bez --force: jeśli git odmówi, w worktree jest coś nowego, zostaw je. Posprzątaj też ich zasoby
(testowe bazy danych, kontenery, porty). Zostaw worktree, które są w użyciu (np. z uruchomionym
serwerem albo pracą innego agenta) i powiedz o nich użytkownikowi.
MSG
else
  printf 'Finished git worktrees (clean, already pushed) are still on disk:\n%s' "$finished" >&2
  cat >&2 <<'MSG'
Remove them before finishing: git worktree remove "<path>" (branches are kept), then git worktree prune.
Do not use --force: if git refuses, the worktree has new content, so leave it. Also clean up their
per-worktree resources (test databases, containers, ports). Keep any worktree that is still in use
(e.g. a running dev server or another agent working in it) and tell the user which ones you kept.
MSG
fi
exit 2
