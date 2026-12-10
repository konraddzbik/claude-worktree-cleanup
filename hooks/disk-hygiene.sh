#!/bin/sh
# disk-hygiene: a Stop hook for coding agents that keeps the disk from silently filling up
# while agents build images, run tests and download caches. It never blocks the stop.
#
# On a stop it does two cheap things and returns at once:
#   - warns the user (systemMessage) when free space drops below DISK_HYGIENE_WARN_FREE_GB,
#   - at most once per DISK_HYGIENE_INTERVAL_MINUTES, starts maintenance in the background.
#
# Maintenance. Only the first action is on by default, and it deletes nothing:
#   trim         give space Docker already freed inside the Colima VM back to macOS (fstrim).
#                Without it the VM disk only grows.
#   volumes      opt-in. Remove Docker volumes that are anonymous (64-hex name, never a named
#                volume), dangling (no container, running or stopped, uses them) and older than
#                DISK_HYGIENE_VOLUME_MIN_AGE_HOURS. `docker volume rm` without -f, so a volume a
#                container picked up in the meantime is refused.
#   build-cache  opt-in. `docker builder prune` for unused build cache older than
#                DISK_HYGIENE_BUILD_CACHE_MIN_AGE_HOURS. Images and containers are not touched.
#   caches       opt-in. Delete a fixed allow-list of download caches that their tools recreate,
#                each only when nothing in it changed for DISK_HYGIENE_CACHE_MIN_AGE_HOURS and
#                the tool that owns it is not running. Nothing outside the list is touched.
#
# Modes:
#   (no args)  hook mode: reads hook JSON on stdin, prints a warning if needed, exits 0
#   --dry-run  print what maintenance would do now, change nothing
#   --now      run maintenance now in the foreground (what the background run does)
#   --version, --help
#
# Environment (all optional):
#   DISK_HYGIENE_DISABLE=1                     do nothing
#   DISK_HYGIENE_WARN_FREE_GB=20               warn below this many free GB (0: never)
#   DISK_HYGIENE_INTERVAL_MINUTES=60           minimum time between maintenance runs
#   DISK_HYGIENE_TRIM=1                        Colima fstrim (0: off)
#   DISK_HYGIENE_VOLUMES=0                     1: remove old anonymous dangling volumes
#   DISK_HYGIENE_VOLUME_MIN_AGE_HOURS=24
#   DISK_HYGIENE_BUILD_CACHE=0                 1: prune old unused Docker build cache
#   DISK_HYGIENE_BUILD_CACHE_MIN_AGE_HOURS=168
#   DISK_HYGIENE_CACHES=0                      1: delete allow-listed download caches
#   DISK_HYGIENE_CACHE_MIN_AGE_HOURS=24
#   DISK_HYGIENE_DRY_RUN=0                     1: background runs only log what they would delete
#   DISK_HYGIENE_LANG=en|pl                    warning language (falls back to WORKTREE_CLEANUP_LANG)
#
# State and log: ${XDG_STATE_HOME:-~/.local/state}/disk-hygiene/ (private to the user).
# Requirements: POSIX sh, df, find, awk. docker and colima only for the Docker actions.

set -u
set -f

VERSION=1.3.0

num() { # num VALUE DEFAULT: VALUE if it is a whole number, else DEFAULT
  case "$1" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac
}
WARN_GB=$(num "${DISK_HYGIENE_WARN_FREE_GB:-}" 20)
INTERVAL=$(num "${DISK_HYGIENE_INTERVAL_MINUTES:-}" 60)
VOLUME_AGE=$(num "${DISK_HYGIENE_VOLUME_MIN_AGE_HOURS:-}" 24)
BUILD_AGE=$(num "${DISK_HYGIENE_BUILD_CACHE_MIN_AGE_HOURS:-}" 168)
CACHE_AGE=$(num "${DISK_HYGIENE_CACHE_MIN_AGE_HOURS:-}" 24)
LANG_CODE=${DISK_HYGIENE_LANG:-${WORKTREE_CLEANUP_LANG:-en}}
DRY_RUN=${DISK_HYGIENE_DRY_RUN:-0}

usage() {
  sed -n '2,/^# Requirements/{s/^# \{0,1\}//;p;}' "$0"
}

mode=hook
case "${1:-}" in
  "") ;;
  --now) mode=now ;;
  --dry-run) mode=now; DRY_RUN=1 ;;
  --version) echo "$VERSION"; exit 0 ;;
  -h|--help) usage; exit 0 ;;
  *) echo "unknown option: $1 (try --help)" >&2; exit 64 ;;
esac

[ "${DISK_HYGIENE_DISABLE:-0}" = 1 ] && exit 0

# --- state dir: private, owned by us, not a symlink -------------------------------------------
STATE_DIR=${XDG_STATE_HOME:-$HOME/.local/state}/disk-hygiene
state_ok() {
  (umask 077 && mkdir -p "$STATE_DIR") 2>/dev/null &&
    [ -d "$STATE_DIR" ] && [ ! -L "$STATE_DIR" ] &&
    [ -n "$(find "$STATE_DIR" -prune -user "$(id -u)" 2>/dev/null)" ]
}

free_gb() { df -Pk "$HOME" 2>/dev/null | awk 'NR == 2 { print int($4 / 1048576) }'; }

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# destructive CMD...: run it, or only log it in dry-run mode
destructive() {
  if [ "$DRY_RUN" = 1 ]; then log "would run: $*"; return 0; fi
  log "run: $*"
  "$@"
}

# epoch ISO8601: seconds since 1970 for e.g. 2026-12-08T19:54:03+01:00 or ...Z (BSD or GNU date)
epoch() {
  base=$(printf '%s' "$1" | cut -c1-19)
  off=$(printf '%s' "$1" | cut -c20- | sed 's/^\.[0-9]*//' | cut -c1-6)
  t=$(date -j -u -f '%Y-%m-%dT%H:%M:%S' "$base" +%s 2>/dev/null ||
      date -u -d "$(printf '%s' "$base" | tr T ' ')" +%s 2>/dev/null) || return 1
  case "$off" in
    [+-][0-9][0-9]:[0-9][0-9])
      h=$(printf '%s' "$off" | cut -c2-3); m=$(printf '%s' "$off" | cut -c5-6)
      s=$(( ${h#0} * 3600 + ${m#0} * 60 ))
      case "$off" in +*) t=$((t - s)) ;; -*) t=$((t + s)) ;; esac ;;
  esac
  printf '%s' "$t"
}

docker_ok() { command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; }

do_trim() {
  [ "${DISK_HYGIENE_TRIM:-1}" = 1 ] || return 0
  command -v colima >/dev/null 2>&1 || return 0
  colima status >/dev/null 2>&1 || { log "trim: colima not running, skipped"; return 0; }
  if [ "$DRY_RUN" = 1 ]; then log "would trim the Colima VM disk (non-destructive)"; return 0; fi
  # Non-destructive: only tells the VM disk which blocks are already free.
  for mnt in /var/lib/docker /; do
    if out=$(colima ssh -- sudo fstrim -v "$mnt" 2>&1); then log "trim: $out"; else log "trim $mnt failed: $out"; fi
  done
}

do_volumes() {
  [ "${DISK_HYGIENE_VOLUMES:-0}" = 1 ] || return 0
  docker_ok || { log "volumes: docker not available, skipped"; return 0; }
  cutoff=$(( $(date +%s) - VOLUME_AGE * 3600 ))
  docker volume ls -q --filter dangling=true 2>/dev/null | grep -E '^[0-9a-f]{64}$' |
  while IFS= read -r v; do
    created=$(docker volume inspect -f '{{.CreatedAt}}' "$v" 2>/dev/null) || continue
    t=$(epoch "$created") || { log "volumes: cannot parse date of $v, kept"; continue; }
    [ "$t" -lt "$cutoff" ] || continue
    if [ "$DRY_RUN" = 1 ]; then log "would remove volume $v (created $created)"
    elif docker volume rm "$v" >/dev/null 2>&1; then log "removed volume $v (created $created)"
    else log "volumes: $v refused (in use?), kept"
    fi
  done
}

do_build_cache() {
  [ "${DISK_HYGIENE_BUILD_CACHE:-0}" = 1 ] || return 0
  docker_ok || { log "build-cache: docker not available, skipped"; return 0; }
  destructive docker builder prune -f --filter "until=${BUILD_AGE}h" | tail -n 1
}

# cache_dir PATH BUSY_PATTERN: delete PATH if the owner (pgrep -f pattern) is not running and
# nothing inside changed for CACHE_AGE hours.
cache_dir() {
  [ -d "$1" ] && [ ! -L "$1" ] || return 0
  if [ -n "$(find "$1" -mmin "-$((CACHE_AGE * 60))" 2>/dev/null | head -n 1)" ]; then
    log "caches: $1 changed in the last ${CACHE_AGE}h, kept"; return 0
  fi
  if [ -n "$2" ] && pgrep -f "$2" >/dev/null 2>&1; then log "caches: $1 in use ($2), kept"; return 0; fi
  destructive rm -rf "$1"
}

do_caches() {
  [ "${DISK_HYGIENE_CACHES:-0}" = 1 ] || return 0
  # Downloaded installers and update payloads; the owning tool downloads them again if needed.
  cache_dir "$HOME/Library/Caches/com.microsoft.VSCode.ShipIt" "ShipIt"
  cache_dir "$HOME/Library/Arduino15/staging" "arduino-cli|Arduino IDE"
  cache_dir "$HOME/.arduino15/staging" "arduino-cli|arduino-ide"
}

maintenance() {
  before=$(free_gb)
  log "start (free: ${before:-?} GB, dry-run: $DRY_RUN)"
  do_trim
  do_volumes
  do_build_cache
  do_caches
  log "done (free: ${before:-?} -> $(free_gb) GB)"
}

if [ "$mode" = now ]; then
  maintenance
  exit 0
fi

# --- hook mode ----------------------------------------------------------------------------------
cat >/dev/null 2>&1 # the hook input is not needed

free=$(free_gb)
if [ "$WARN_GB" -gt 0 ] && [ -n "$free" ] && [ "$free" -lt "$WARN_GB" ]; then
  if [ "$LANG_CODE" = pl ]; then
    msg="Mało miejsca na dysku: zostało $free GB (próg $WARN_GB GB). Co da się bezpiecznie zwolnić: sh \"$0\" --dry-run"
  else
    msg="Low disk space: $free GB free (threshold $WARN_GB GB). What can be freed safely: sh \"$0\" --dry-run"
  fi
  # JSON-escape backslashes and quotes (the path may contain them).
  printf '{"systemMessage": "%s"}\n' "$(printf '%s' "$msg" | sed 's/\\/\\\\/g; s/"/\\"/g')"
fi

state_ok || exit 0
stamp=$STATE_DIR/last-run
if [ -f "$stamp" ] && [ "$INTERVAL" -gt 0 ] && [ -n "$(find "$stamp" -mmin "-$INTERVAL" 2>/dev/null)" ]; then
  exit 0
fi

# One run at a time across all agents and sessions; a lock older than 2 hours is stale.
lock=$STATE_DIR/lock
if ! mkdir "$lock" 2>/dev/null; then
  [ -n "$(find "$lock" -prune -mmin +120 2>/dev/null)" ] && rmdir "$lock" 2>/dev/null && mkdir "$lock" 2>/dev/null || exit 0
fi
: >"$stamp"

logf=$STATE_DIR/disk-hygiene.log
# Keep the log small: past 1 MB, keep only the last 500 lines.
if [ -n "$(find "$logf" -size +2048 2>/dev/null)" ]; then
  tail -n 500 "$logf" >"$logf.tmp" && mv -f "$logf.tmp" "$logf"
fi

# Detach: the agent must not wait for Docker. All fds are redirected so nothing holds the pipe.
# shellcheck disable=SC2016 # $1 and $2 expand in the child shell
DISK_HYGIENE_DRY_RUN=$DRY_RUN nohup sh -c 'sh "$1" --now; rmdir "$2"' sh "$0" "$lock" \
  </dev/null >>"$logf" 2>&1 &
exit 0
