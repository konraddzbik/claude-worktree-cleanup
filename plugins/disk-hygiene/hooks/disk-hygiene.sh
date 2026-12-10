#!/bin/sh
# disk-hygiene: a Stop hook for coding agents that keeps the disk from silently filling up
# while agents build images, run tests and download caches. It never blocks the stop.
#
# On a stop it does two cheap things and returns at once:
#   - warns the user (systemMessage) when free space drops below DISK_HYGIENE_WARN_FREE_GB,
#     at most once per DISK_HYGIENE_WARN_INTERVAL_MINUTES and never on a stop_hook_active round,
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
#                the tool that owns it is known not to be running. Nothing outside the list.
# Docker actions only ever talk to a local daemon (unix:// socket); a remote DOCKER_HOST or
# context is skipped, so a session pointed at a server can never clean that server.
#
# Modes:
#   (no args)  hook mode: reads hook JSON on stdin, prints a warning if needed, exits 0
#   --dry-run  print what maintenance would do now, change nothing
#   --now      run maintenance now in the foreground (skipped if a run is in progress)
#   --version, --help
#
# Environment (all optional):
#   DISK_HYGIENE_DISABLE=1                     do nothing
#   DISK_HYGIENE_WARN_FREE_GB=20               warn below this many free GB (0: never)
#   DISK_HYGIENE_WARN_INTERVAL_MINUTES=60      minimum time between two warnings (0: every stop)
#   DISK_HYGIENE_INTERVAL_MINUTES=60           minimum time between maintenance runs
#   DISK_HYGIENE_TRIM=1                        Colima fstrim (0: off)
#   DISK_HYGIENE_VOLUMES=0                     1: remove old anonymous dangling volumes
#   DISK_HYGIENE_VOLUME_MIN_AGE_HOURS=24
#   DISK_HYGIENE_BUILD_CACHE=0                 1: prune old unused Docker build cache
#   DISK_HYGIENE_BUILD_CACHE_MIN_AGE_HOURS=168
#   DISK_HYGIENE_CACHES=0                      1: delete allow-listed download caches
#   DISK_HYGIENE_CACHE_MIN_AGE_HOURS=24
#   DISK_HYGIENE_DRY_RUN=0                     anything but 0/empty: only log what would happen
#   DISK_HYGIENE_TIMEOUT_SECONDS=120           limit for each docker/colima call (fstrim: 5x,
#                                              status checks: at most 20 s)
#   DISK_HYGIENE_LANG=en|pl                    warning language (falls back to WORKTREE_CLEANUP_LANG)
#
# State and log: ${XDG_STATE_HOME:-~/.local/state}/disk-hygiene/ (private to the user).
# Requirements: POSIX sh, df, find, awk. docker and colima only for the Docker actions.

set -u
set -f

VERSION=1.3.0

# num VALUE DEFAULT: VALUE as a decimal whole number of at most 6 digits, else DEFAULT.
# Leading zeros are stripped (sh arithmetic would read 010 as octal), and long values are
# refused because they overflow arithmetic and turn "never" into "everything is old".
num() {
  case "$1" in ''|*[!0-9]*|???????*) printf '%s' "$2"; return ;; esac
  v=${1#"${1%%[!0]*}"}
  printf '%s' "${v:-0}"
}
WARN_GB=$(num "${DISK_HYGIENE_WARN_FREE_GB:-}" 20)
WARN_INTERVAL=$(num "${DISK_HYGIENE_WARN_INTERVAL_MINUTES:-}" 60)
INTERVAL=$(num "${DISK_HYGIENE_INTERVAL_MINUTES:-}" 60)
VOLUME_AGE=$(num "${DISK_HYGIENE_VOLUME_MIN_AGE_HOURS:-}" 24)
BUILD_AGE=$(num "${DISK_HYGIENE_BUILD_CACHE_MIN_AGE_HOURS:-}" 168)
CACHE_AGE=$(num "${DISK_HYGIENE_CACHE_MIN_AGE_HOURS:-}" 24)
TIMEOUT=$(num "${DISK_HYGIENE_TIMEOUT_SECONDS:-}" 120)
[ "$TIMEOUT" -gt 0 ] || TIMEOUT=120
QUICK=$(( TIMEOUT < 20 ? TIMEOUT : 20 )) # for status checks: docker info, colima status
LANG_CODE=${DISK_HYGIENE_LANG:-${WORKTREE_CLEANUP_LANG:-en}}
# Fail safe: a mistyped value (true, yes, on) means dry-run, never "delete for real".
case "${DISK_HYGIENE_DRY_RUN:-0}" in 0|'') DRY_RUN=0 ;; *) DRY_RUN=1 ;; esac

usage() {
  sed -n '2,/^# Requirements/{s/^# \{0,1\}//;p;}' "$0"
}

mode=hook
lock_held=""
case "${1:-}" in
  "") ;;
  --now) mode=now ;;
  --dry-run) mode=now; DRY_RUN=1 ;;
  --locked-run) mode=now; lock_held=${2:-} ;; # internal: background run that owns the lock
  --version) echo "$VERSION"; exit 0 ;;
  -h|--help) usage; exit 0 ;;
  *) echo "unknown option: $1 (try --help)" >&2; exit 64 ;;
esac

[ "${DISK_HYGIENE_DISABLE:-0}" = 1 ] && exit 0

# --- state dir: private, owned by us, not a symlink -------------------------------------------
# Keep in sync with the same check in hooks/worktree-cleanup-check.sh (each hook is installed
# as a standalone file, so the few lines are copied rather than shared).
STATE_DIR=${XDG_STATE_HOME:-$HOME/.local/state}/disk-hygiene
LOCK=$STATE_DIR/lock
state_ok() {
  (umask 077 && mkdir -p "$STATE_DIR") 2>/dev/null &&
    [ -d "$STATE_DIR" ] && [ ! -L "$STATE_DIR" ] &&
    [ -n "$(find "$STATE_DIR" -prune -user "$(id -u)" 2>/dev/null)" ]
}

free_gb() { df -Pk "$HOME" 2>/dev/null | awk 'NR == 2 { print int($4 / 1048576) }'; }

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# older_than FILE MINUTES: FILE exists and was modified more than MINUTES ago.
older_than() { [ -n "$(find "$1" -prune -mmin "+$2" 2>/dev/null)" ]; }

# tmo SECONDS CMD...: run CMD, kill it after SECONDS. A wedged VM or a docker socket that never
# answers must not hang a run (and hold the lock) forever.
tmo() {
  s=$1; shift
  if command -v timeout >/dev/null 2>&1; then timeout "$s" "$@"; return; fi
  "$@" &
  p=$!
  (sleep "$s"; kill "$p" 2>/dev/null) </dev/null >/dev/null 2>&1 &
  w=$!
  wait "$p"; r=$?
  kill "$w" 2>/dev/null
  return "$r"
}

# --- lock: one maintenance run at a time, owned by a pid --------------------------------------
# The lock dir holds the owner's pid. It is stale only when that process is gone, so a slow run
# is never overlapped, and only the owner may release it.
lock_owner() { cat "$LOCK/pid" 2>/dev/null; }

lock_take() { # prints nothing; succeeds if we now hold the lock
  if mkdir "$LOCK" 2>/dev/null; then return 0; fi
  pid=$(lock_owner)
  if [ -n "$pid" ]; then
    kill -0 "$pid" 2>/dev/null && return 1 # owner still running
  else
    older_than "$LOCK" 10 || return 1 # just created, owner about to write its pid
  fi
  # Stale: move it aside atomically, so of two racing takers only one wins.
  mv "$LOCK" "$LOCK.stale.$$" 2>/dev/null || return 1
  rm -rf "$LOCK.stale.$$"
  mkdir "$LOCK" 2>/dev/null
}

lock_set_owner() { printf '%s\n' "$1" >"$LOCK/pid"; }

# shellcheck disable=SC2329 # called from EXIT traps
lock_release() { # PID: release only if we still own it
  [ "$(lock_owner)" = "$1" ] || return 0
  rm -f "$LOCK/pid" && rmdir "$LOCK" 2>/dev/null
}

# --- maintenance ------------------------------------------------------------------------------
# destructive CMD...: run it with a timeout, or only log it in dry-run mode
destructive() {
  if [ "$DRY_RUN" = 1 ]; then log "would run: $*"; return 0; fi
  log "run: $*"
  tmo "$TIMEOUT" "$@"
}

# epoch ISO8601: seconds since 1970 for e.g. 2026-12-08T19:54:03+01:00, ...Z or
# ...T19:54:03.123456789Z (BSD or GNU date). Anything else fails, so the caller keeps the volume.
epoch() {
  case "$1" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]*) ;;
    *) return 1 ;;
  esac
  base=$(printf '%s' "$1" | cut -c1-19)
  off=$(printf '%s' "$1" | cut -c20- | sed 's/^\.[0-9]*//')
  case "$off" in
    Z|'') s=0 ;;
    [+-][0-9][0-9]:[0-9][0-9])
      h=$(printf '%s' "$off" | cut -c2-3); m=$(printf '%s' "$off" | cut -c5-6)
      s=$(( ${h#0} * 3600 + ${m#0} * 60 ))
      case "$off" in -*) s=$((0 - s)) ;; esac ;;
    *) return 1 ;;
  esac
  t=$(date -j -u -f '%Y-%m-%dT%H:%M:%S' "$base" +%s 2>/dev/null ||
      date -u -d "$(printf '%s' "$base" | tr T ' ')" +%s 2>/dev/null) || return 1
  case "$t" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$((t - s))"
}

# docker_local: pin every later docker call to the local daemon, or fail. The endpoint comes
# from DOCKER_HOST or the current context; anything but a unix socket (ssh://, tcp://) is
# refused. DOCKER_HOST is then fixed for the run, and the buildx builder pinned to the
# daemon's own, so neither a context switch nor `docker buildx use remote` can redirect us.
docker_local() {
  command -v docker >/dev/null 2>&1 || { log "$1: docker not installed, skipped"; return 1; }
  ep=${DOCKER_HOST:-$(tmo "$QUICK" docker context inspect -f '{{.Endpoints.docker.Host}}' 2>/dev/null)}
  case "$ep" in
    unix://*) ;;
    *) log "$1: docker endpoint '${ep:-unknown}' is not a local socket, skipped"; return 1 ;;
  esac
  DOCKER_HOST=$ep BUILDX_BUILDER=default
  export DOCKER_HOST BUILDX_BUILDER
  unset DOCKER_CONTEXT
  tmo "$QUICK" docker info >/dev/null 2>&1 || { log "$1: docker at $ep not responding, skipped"; return 1; }
  log "$1: docker endpoint $ep"
}

do_trim() {
  [ "${DISK_HYGIENE_TRIM:-1}" = 1 ] || return 0
  command -v colima >/dev/null 2>&1 || return 0
  tmo "$QUICK" colima status >/dev/null 2>&1 || { log "trim: colima not running, skipped"; return 0; }
  if [ "$DRY_RUN" = 1 ]; then log "would trim the Colima VM disk (non-destructive)"; return 0; fi
  # Non-destructive: only tells the VM disk which blocks are already free.
  for mnt in /var/lib/docker /; do
    if out=$(tmo "$((TIMEOUT * 5))" colima ssh -- sudo fstrim -v "$mnt" 2>&1); then
      log "trim: $out"
    else
      log "trim $mnt failed: $out"
    fi
  done
}

do_volumes() {
  [ "${DISK_HYGIENE_VOLUMES:-0}" = 1 ] || return 0
  docker_local volumes || return 0
  cutoff=$(( $(date +%s) - VOLUME_AGE * 3600 ))
  tmo "$TIMEOUT" docker volume ls -q --filter dangling=true 2>/dev/null | grep -E '^[0-9a-f]{64}$' |
  while IFS= read -r v; do
    created=$(tmo "$TIMEOUT" docker volume inspect -f '{{.CreatedAt}}' "$v" 2>/dev/null) ||
      { log "volumes: cannot inspect $v, kept"; continue; }
    t=$(epoch "$created") || { log "volumes: cannot parse date '$created' of $v, kept"; continue; }
    [ "$t" -lt "$cutoff" ] || continue
    if [ "$DRY_RUN" = 1 ]; then log "would remove volume $v (created $created)"
    elif tmo "$TIMEOUT" docker volume rm "$v" >/dev/null 2>&1; then log "removed volume $v (created $created)"
    else log "volumes: $v refused (in use?), kept"
    fi
  done
}

do_build_cache() {
  [ "${DISK_HYGIENE_BUILD_CACHE:-0}" = 1 ] || return 0
  docker_local build-cache || return 0
  set -- docker builder prune -f --filter "until=${BUILD_AGE}h"
  if [ "$DRY_RUN" = 1 ]; then log "would run: $*"; return 0; fi
  log "run: $*"
  if out=$(tmo "$TIMEOUT" "$@" 2>&1); then
    log "build-cache: $(printf '%s\n' "$out" | tail -n 1)"
  else
    log "build-cache: prune failed: $(printf '%s\n' "$out" | tail -n 1)"
  fi
}

# cache_dir PATH BUSY_PATTERN: delete PATH if nothing inside changed for CACHE_AGE hours and the
# owner (pgrep -f pattern) is known not to be running. If that can't be checked, keep it.
cache_dir() {
  [ -d "$1" ] && [ ! -L "$1" ] || return 0
  if [ -n "$(find "$1" -mmin "-$((CACHE_AGE * 60))" 2>/dev/null | head -n 1)" ]; then
    log "caches: $1 changed in the last ${CACHE_AGE}h, kept"; return 0
  fi
  if [ -n "$2" ]; then
    command -v pgrep >/dev/null 2>&1 || { log "caches: pgrep missing, cannot check owner, $1 kept"; return 0; }
    pgrep -f "$2" >/dev/null 2>&1; rc=$?
    case "$rc" in
      1) ;; # no such process
      0) log "caches: $1 in use ($2), kept"; return 0 ;;
      *) log "caches: cannot check owner of $1 (pgrep exit $rc), kept"; return 0 ;;
    esac
  fi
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
  if [ -n "$lock_held" ]; then
    # Background run started by the hook: it owns the lock; release it however we exit.
    trap 'lock_release "$lock_held"' EXIT
    trap 'exit 143' INT TERM HUP
    maintenance
  elif [ "$DRY_RUN" = 1 ]; then
    maintenance # changes nothing, needs no lock
  else
    if ! state_ok || ! lock_take; then
      echo "another disk-hygiene run is in progress (or the state dir is not usable); try again later" >&2
      exit 0
    fi
    lock_set_owner "$$"
    trap 'lock_release "$$"' EXIT
    trap 'exit 143' INT TERM HUP
    maintenance
  fi
  exit 0
fi

# --- hook mode ----------------------------------------------------------------------------------
input=$(cat 2>/dev/null | tr -d '\n')
# Second round after another Stop hook blocked: the user has already seen this turn's warning.
printf '%s' "$input" | grep -Eq '"(stop_hook_active|stopHookActive)"[[:space:]]*:[[:space:]]*true' && exit 0

sok=0
state_ok && sok=1

free=$(free_gb)
warned=$STATE_DIR/last-warning
# Without a trusted state dir there is nowhere to remember the last warning: warn every time.
if [ "$WARN_GB" -gt 0 ] && [ -n "$free" ] && [ "$free" -lt "$WARN_GB" ] &&
   { [ "$sok" = 0 ] || [ "$WARN_INTERVAL" = 0 ] || [ ! -f "$warned" ] ||
     older_than "$warned" "$WARN_INTERVAL"; }; then
  [ "$sok" = 1 ] && : >"$warned"
  if [ "$LANG_CODE" = pl ]; then
    msg="Mało miejsca na dysku: zostało $free GB (próg $WARN_GB GB). Co da się bezpiecznie zwolnić: sh \"$0\" --dry-run"
  else
    msg="Low disk space: $free GB free (threshold $WARN_GB GB). What can be freed safely: sh \"$0\" --dry-run"
  fi
  # JSON string: control characters become spaces, then backslashes and quotes are escaped.
  # Keep in sync with hook_entry in install.sh.
  printf '{"systemMessage": "%s"}\n' "$(printf '%s' "$msg" | tr '\t\r\n' '   ' | sed 's/\\/\\\\/g; s/"/\\"/g')"
fi

[ "$sok" = 1 ] || exit 0
stamp=$STATE_DIR/last-run
if [ -f "$stamp" ] && [ "$INTERVAL" -gt 0 ] && ! older_than "$stamp" "$INTERVAL"; then
  exit 0
fi

lock_take || exit 0
: >"$stamp"

logf=$STATE_DIR/disk-hygiene.log
# Keep the log small: past 1 MB, keep only the last 500 lines.
if [ -n "$(find "$logf" -size +2048 2>/dev/null)" ]; then
  tail -n 500 "$logf" >"$logf.tmp" && mv -f "$logf.tmp" "$logf"
fi

# Detach: the agent must not wait for Docker. All fds are redirected so nothing holds the pipe.
# The child records its own pid as the lock owner before doing anything else.
# shellcheck disable=SC2016 # $1, $2 and $$ expand in the child shell
DISK_HYGIENE_DRY_RUN=$DRY_RUN nohup sh -c 'printf "%s\n" "$$" >"$2/pid" && exec sh "$1" --locked-run "$$"' \
  sh "$0" "$LOCK" </dev/null >>"$logf" 2>&1 &
exit 0
