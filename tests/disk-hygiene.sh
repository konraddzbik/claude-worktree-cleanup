#!/bin/sh
# Tests for the disk-hygiene hook in a throwaway $HOME, with fake docker, colima and pgrep on
# PATH, so the real Docker, VM and process table are never involved.
# Usage: sh tests/disk-hygiene.sh
# Assertions are strings evaluated later by check(), so single quotes are intended.
# shellcheck disable=SC2016,SC2034
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)
hook=${DH_HOOK:-"$repo/plugins/disk-hygiene/hooks/disk-hygiene.sh"} # DH_HOOK: run against a copy (mutation checks)
root=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/dh-test.XXXXXX")" && pwd -P)
busy_pid=""
trap '[ -n "$busy_pid" ] && kill "$busy_pid" 2>/dev/null; rm -rf "$root"' EXIT
trap 'exit 130' INT TERM
for v in $(env | sed -n 's/^\(DISK_HYGIENE_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
unset WORKTREE_CLEANUP_LANG DOCKER_HOST DOCKER_CONTEXT BUILDX_BUILDER
export HOME="$root/home" XDG_STATE_HOME="$root/home/.local/state" SHIM_LOG="$root/shim.log" FAKE="$root/fake"
mkdir -p "$HOME" "$FAKE"
state="$XDG_STATE_HOME/disk-hygiene"
log="$state/disk-hygiene.log"

pass=0 fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; return 1; fi; }

# --- fakes --------------------------------------------------------------------------------------
# Volumes: 64-hex names. Their CreatedAt comes from $FAKE/created.<name>, so tests control it.
OLD=1111111111111111111111111111111111111111111111111111111111111111
YOUNG=2222222222222222222222222222222222222222222222222222222222222222
ZULU=3333333333333333333333333333333333333333333333333333333333333333
AHEAD=4444444444444444444444444444444444444444444444444444444444444444
FUTURE=5555555555555555555555555555555555555555555555555555555555555555
BADDATE=6666666666666666666666666666666666666666666666666666666666666666
EMPTY=7777777777777777777777777777777777777777777777777777777777777777
NOCOLON=8888888888888888888888888888888888888888888888888888888888888888
STUCK=9999999999999999999999999999999999999999999999999999999999999999
export OLD YOUNG ZULU AHEAD FUTURE BADDATE EMPTY NOCOLON STUCK
mkdir -p "$root/bin"

# docker: logs every call with the endpoint it would use; behaviour from files in $FAKE.
cat >"$root/bin/docker" <<'EOF'
#!/bin/sh
echo "docker $* [host=${DOCKER_HOST:-} builder=${BUILDX_BUILDER:-}]" >>"$SHIM_LOG"
case "$1 ${2:-}" in
  "context inspect") cat "$FAKE/context" 2>/dev/null || echo "unix:///var/run/docker.sock" ;;
  "info "*)
    [ -f "$FAKE/slow" ] && sleep "$(cat "$FAKE/slow")"
    # gate: block here (max 20 s) until the test removes $FAKE/gate; $FAKE/in-info says we arrived
    if [ -f "$FAKE/gate" ]; then
      : >"$FAKE/in-info"; i=0
      while [ -f "$FAKE/gate" ] && [ $i -lt 200 ]; do sleep 0.1; i=$((i + 1)); done
    fi
    exit 0 ;;
  "volume ls") cat "$FAKE/volumes" 2>/dev/null ;;
  "volume inspect") cat "$FAKE/created.$5" 2>/dev/null ;;
  "volume rm") [ -f "$FAKE/rmfail.$3" ] && exit 1; echo "$3" ;;
  "builder prune") echo "Total: 1.2GB" ;;
esac
exit 0
EOF
cat >"$root/bin/colima" <<'EOF'
#!/bin/sh
echo "colima $*" >>"$SHIM_LOG"
case "$1" in
  status) exit 0 ;;
  ssh) shift; [ "$1" = -- ] && shift; echo "$* trimmed" ;;
esac
EOF
# pgrep: exit code from $FAKE/pgrep_rc (default 1, nothing running); never the real table.
cat >"$root/bin/pgrep" <<'EOF'
#!/bin/sh
echo "pgrep $*" >>"$SHIM_LOG"
exit "$(cat "$FAKE/pgrep_rc" 2>/dev/null || echo 1)"
EOF
chmod +x "$root/bin/docker" "$root/bin/colima" "$root/bin/pgrep"
PATH="$root/bin:$PATH"; export PATH

# Docker-style timestamps relative to now, without date arithmetic (portable BSD/GNU).
now_utc=$(date -u +%Y-%m-%dT%H:%M:%S)
created() { printf '%s\n' "$2" >"$FAKE/created.$1"; }
created "$OLD" "2020-01-01T10:00:00+01:00"
created "$ZULU" "2020-01-01T10:00:00Z"
created "$YOUNG" "${now_utc}Z"
created "$AHEAD" "${now_utc}.123456789+05:00"   # local time 5 h ahead of UTC: 5 h old
created "$FUTURE" "${now_utc}-05:00"            # 5 h in the future
created "$BADDATE" "not-a-date"
created "$EMPTY" ""
created "$NOCOLON" "${now_utc}+0500"
created "$STUCK" "2020-01-01T10:00:00Z"
printf '%s\n' "$OLD" "$ZULU" "$YOUNG" "$AHEAD" "$FUTURE" "$BADDATE" "$EMPTY" "$NOCOLON" named-old >"$FAKE/volumes"
created named-old "2020-01-01T10:00:00Z"

reset() { rm -rf "$XDG_STATE_HOME" "$SHIM_LOG" "$FAKE/context" "$FAKE/slow" "$FAKE/gate" "$FAKE/in-info" "$FAKE/pgrep_rc" "$FAKE"/rmfail.*; : >"$SHIM_LOG"; }
# wait_for FILE: poll up to 10 s for FILE to exist
wait_for() { i=0; while [ ! -e "$1" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done; }
# diag: state of the background run, printed when a lock check fails
diag() {
  echo "    lock: $(find "$state/lock" 2>&1 | tr '\n' ' ') pid=$(cat "$state/lock/pid" 2>&1)"
  echo "    log:"; sed 's/^/      /' "$log" 2>/dev/null | tail -n 8
}
now() { sh "$hook" --now >"$root/out" 2>&1; }
dry() { sh "$hook" --dry-run >"$root/out" 2>&1; }
hook_run() { printf '%s' "${1:-{\"session_id\":\"s\",\"stop_hook_active\":false\}}" | sh "$hook" >"$root/out" 2>"$root/err"; rc=$?; }
wait_bg() {
  i=0
  while [ -d "$state/lock" ] && [ $i -lt 150 ]; do sleep 0.1; i=$((i + 1)); done
  [ -d "$state/lock" ] && echo "  (wait_bg: background run still holds the lock after 15 s)"
  return 0
}
shim_has() { grep -qF -- "$1" "$SHIM_LOG"; }
make_old() { find "$1" -exec touch -t 202001010000 {} +; }

echo "disk-hygiene tests"

check "--version matches the plugin's plugin.json" '[ "$(sh "$hook" --version)" = "$(jq -r .version "$repo/plugins/disk-hygiene/.claude-plugin/plugin.json" 2>/dev/null || sed -n "s/.*\"version\": *\"\([^\"]*\)\".*/\1/p" "$repo/plugins/disk-hygiene/.claude-plugin/plugin.json")" ]'
check "unknown option: exit 64" 'sh "$hook" --bogus >/dev/null 2>&1; [ $? = 64 ]'

# --- hook mode: warning ---------------------------------------------------------------------------
reset
export DISK_HYGIENE_WARN_FREE_GB=999999 DISK_HYGIENE_INTERVAL_MINUTES=999
hook_run
check "hook mode exits 0" '[ $rc = 0 ]'
check "low space: systemMessage printed" 'grep -q "\"systemMessage\": \"Low disk space" "$root/out"'
if command -v jq >/dev/null 2>&1; then check "systemMessage is valid JSON" 'jq -e .systemMessage "$root/out" >/dev/null'; fi
hook_run
check "warning not repeated within the warning interval" '[ ! -s "$root/out" ]'
export DISK_HYGIENE_WARN_INTERVAL_MINUTES=0; hook_run; unset DISK_HYGIENE_WARN_INTERVAL_MINUTES
check "WARN_INTERVAL_MINUTES=0: warns every stop" 'grep -q systemMessage "$root/out"'
reset
hook_run '{"session_id":"s","stop_hook_active":true}'
check "stop_hook_active round: no warning, nothing started" '[ ! -s "$root/out" ] && [ ! -e "$state/last-run" ]'
hook_run '{"sessionId":"s","stopHookActive": true}'
check "camelCase stopHookActive honoured" '[ ! -s "$root/out" ]'
reset; export DISK_HYGIENE_LANG=pl; hook_run; unset DISK_HYGIENE_LANG
check "DISK_HYGIENE_LANG=pl" 'grep -q "Mało miejsca" "$root/out"'
reset; export DISK_HYGIENE_WARN_FREE_GB=0; hook_run
check "WARN_FREE_GB=0: no output" '[ ! -s "$root/out" ]'
export DISK_HYGIENE_WARN_FREE_GB=999999

# Control characters in the hook path still give valid JSON
weird="$root/we	ird\"dir"; mkdir -p "$weird"; cp "$hook" "$weird/disk-hygiene.sh"
reset
printf '{}' | sh "$weird/disk-hygiene.sh" >"$root/out" 2>/dev/null
if command -v jq >/dev/null 2>&1; then
  check "path with tab and quote: systemMessage still valid JSON" 'jq -e .systemMessage "$root/out" >/dev/null'
fi
unset DISK_HYGIENE_WARN_FREE_GB DISK_HYGIENE_INTERVAL_MINUTES
export DISK_HYGIENE_WARN_FREE_GB=0

# --- hook mode: background run, interval, lock ----------------------------------------------------
# The fake docker holds the background run inside `docker info` until the test opens the gate,
# so these checks don't depend on how fast the machine schedules the detached process.
reset
: >"$FAKE/gate"
export DISK_HYGIENE_VOLUMES=1
hook_run
check "hook returns before maintenance is done (lock still held)" '[ $rc = 0 ] && [ -d "$state/lock" ] && [ ! -s "$root/out" ] && [ ! -s "$root/err" ]'
wait_for "$FAKE/in-info"
check "the background run is running and owns the lock (pid recorded)" 'pid=$(cat "$state/lock/pid" 2>/dev/null) && [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null' || diag
hook_run
check "a second stop while the run is busy: nothing started" '[ "$(grep -c " start " "$log")" = 1 ]' || diag
rm -f "$FAKE/gate"
wait_bg
check "first stop ran maintenance once, then released the lock" '[ "$(grep -c " start " "$log")" = 1 ] && grep -q " done " "$log" && [ ! -d "$state/lock" ]' || diag
unset DISK_HYGIENE_VOLUMES
hook_run
check "within the interval: no new run (synchronous: stamp unchanged, no lock)" '[ ! -d "$state/lock" ] && [ "$(grep -c " start " "$log")" = 1 ]'
export DISK_HYGIENE_INTERVAL_MINUTES=0; hook_run; wait_bg
check "INTERVAL_MINUTES=0 runs every stop" '[ "$(grep -c " start " "$log")" = 2 ]'

# Lock held by a live process, even an old lock: skipped
reset
sleep 30 & busy_pid=$!
mkdir -p "$state/lock"; echo "$busy_pid" >"$state/lock/pid"; make_old "$state/lock"
hook_run
check "old lock whose owner is alive: skipped (no stamp written)" '[ ! -e "$state/last-run" ] && [ "$(cat "$state/lock/pid")" = "$busy_pid" ]'
now
check "--now while a run is in progress: refused, nothing done" 'grep -q "in progress" "$root/out" && ! shim_has "colima ssh"'
kill "$busy_pid" 2>/dev/null; wait "$busy_pid" 2>/dev/null; busy_pid=""

# Lock whose owner is gone: taken over, run, released
dead=$(sh -c 'echo $$')
echo "$dead" >"$state/lock/pid"
hook_run; wait_bg
check "lock with a dead owner: taken over and released" '[ -e "$state/last-run" ] && [ ! -d "$state/lock" ] && grep -q " done " "$log"'

# Fresh lock without a pid (owner about to write it): skipped; an old one is stale
reset; mkdir -p "$state/lock"
hook_run
check "fresh lock without pid: skipped" '[ ! -e "$state/last-run" ]'
make_old "$state/lock"
hook_run; wait_bg
check "old lock without pid: stale, taken over" '[ -e "$state/last-run" ] && [ ! -d "$state/lock" ]'

# Only the owner may release the lock
reset; mkdir -p "$state/lock"; echo 424242 >"$state/lock/pid"
sh "$hook" --locked-run 99999 >/dev/null 2>&1
check "a run never releases a lock owned by another pid" '[ "$(cat "$state/lock/pid")" = 424242 ]'
rm -rf "$state/lock"
unset DISK_HYGIENE_INTERVAL_MINUTES

reset
mkdir -p "$root/elsewhere" "$XDG_STATE_HOME"; ln -s "$root/elsewhere" "$state"
hook_run
check "symlinked state dir: not trusted, nothing runs" '[ -z "$(find "$root/elsewhere" -type f)" ] && [ ! -s "$SHIM_LOG" ] && [ ! -d "$root/elsewhere/lock" ]'
rm "$state"

reset
export DISK_HYGIENE_DISABLE=1; hook_run; unset DISK_HYGIENE_DISABLE
check "DISABLE=1: nothing at all" '[ ! -s "$root/out" ] && [ ! -e "$state" ]'

# --- trim ---------------------------------------------------------------------------------------
reset; now
check "trim on by default: fstrim via colima ssh" 'shim_has "colima ssh -- sudo fstrim -v /var/lib/docker"'
reset; dry
check "dry-run: trim only reported" '! shim_has "colima ssh" && grep -q "would trim" "$root/out"'
reset; DISK_HYGIENE_TRIM=0 sh "$hook" --now >/dev/null 2>&1
check "TRIM=0: colima not called" '! shim_has "colima ssh"'

# --- defaults delete nothing --------------------------------------------------------------------
reset
mkdir -p "$HOME/Library/Arduino15/staging/pkg"; echo x >"$HOME/Library/Arduino15/staging/pkg/a.tar.bz2"
make_old "$HOME/Library/Arduino15/staging"
now
check "defaults: no volume removed" '! shim_has "volume rm"'
check "defaults: no build cache pruned" '! shim_has "builder prune"'
check "defaults: caches kept" '[ -d "$HOME/Library/Arduino15/staging" ]'
check "defaults: docker not even asked" '! shim_has "docker "'
export DISK_HYGIENE_TRIM=0

# --- volumes: age and date parsing ------------------------------------------------------------------
export DISK_HYGIENE_VOLUMES=1 DISK_HYGIENE_VOLUME_MIN_AGE_HOURS=4
reset; now
check "old volume (+01:00) removed" 'shim_has "volume rm $OLD"'
check "old volume (Z) removed" 'shim_has "volume rm $ZULU"'
check "5 h old by its +05:00 offset (fractional seconds): removed" 'shim_has "volume rm $AHEAD"'
check "young volume kept" '! shim_has "volume rm $YOUNG"'
check "-05:00 offset (in the future): kept" '! shim_has "volume rm $FUTURE"'
check "unparsable date: kept and logged" '! shim_has "volume rm $BADDATE" && grep -q "cannot parse date .not-a-date. of $BADDATE, kept" "$root/out"'
check "empty date: kept" '! shim_has "volume rm $EMPTY"'
check "offset without colon (+0500): kept" '! shim_has "volume rm $NOCOLON"'
check "named volume never touched" '! shim_has "volume rm named-old" && ! shim_has "inspect -f {{.CreatedAt}} named-old"'
check "only dangling volumes are listed" 'shim_has "volume ls -q --filter dangling=true"'
reset; printf '%s\n' "$STUCK" >"$FAKE/volumes.one"; cp "$FAKE/volumes" "$FAKE/volumes.all"; cp "$FAKE/volumes.one" "$FAKE/volumes"
: >"$FAKE/rmfail.$STUCK"; now; cp "$FAKE/volumes.all" "$FAKE/volumes"
check "volume rm refused: kept and logged" 'grep -q "$STUCK refused (in use?), kept" "$root/out"'
reset; dry
check "dry-run: volumes only reported" '! shim_has "volume rm" && grep -q "would remove volume $OLD" "$root/out"'

# Fail-safe settings
for v in true yes on 2; do
  reset; DISK_HYGIENE_DRY_RUN=$v sh "$hook" --now >"$root/out" 2>&1
  check "DRY_RUN=$v is a dry run" '! shim_has "volume rm" && grep -q "would remove volume" "$root/out"'
done
reset; DISK_HYGIENE_VOLUME_MIN_AGE_HOURS=9999999999999999 sh "$hook" --dry-run >"$root/out" 2>&1
check "huge age does not overflow into 'everything is old'" '! grep -q "would remove volume $YOUNG" "$root/out" && ! grep -q "would remove volume $AHEAD" "$root/out"'
reset; DISK_HYGIENE_VOLUME_MIN_AGE_HOURS=08 sh "$hook" --dry-run >"$root/out" 2>&1; rc=$?
check "age 08 (leading zero) is 8 hours, not an error" '[ $rc = 0 ] && ! grep -q "would remove volume $AHEAD" "$root/out" && grep -q "would remove volume $OLD" "$root/out"'
reset; DISK_HYGIENE_VOLUME_MIN_AGE_HOURS=004 sh "$hook" --dry-run >"$root/out" 2>&1
check "age 004 is 4 hours" 'grep -q "would remove volume $AHEAD" "$root/out"'

# --- Docker endpoint: local daemon only ---------------------------------------------------------------
reset; DOCKER_HOST=ssh://deploy@prod.example sh "$hook" --now >"$root/out" 2>&1
check "remote DOCKER_HOST (ssh): skipped, nothing listed or removed" '! shim_has "volume ls" && ! shim_has "volume rm" && grep -q "not a local socket" "$root/out"'
reset; DOCKER_HOST=tcp://10.0.0.5:2376 sh "$hook" --now >"$root/out" 2>&1
check "remote DOCKER_HOST (tcp): skipped" '! shim_has "volume ls"'
reset; echo "ssh://ci@build-host" >"$FAKE/context"; now
check "remote docker context: skipped" '! shim_has "volume ls" && grep -q "ssh://ci@build-host" "$root/out"'
reset; now
check "local context: every docker call pinned to its unix socket" '! grep "docker volume\|docker info\|docker builder" "$SHIM_LOG" | grep -vq "host=unix:///var/run/docker.sock"'
check "endpoint is logged" 'grep -q "docker endpoint unix:///var/run/docker.sock" "$root/out"'
reset; DOCKER_HOST=unix:///tmp/colima.sock DOCKER_CONTEXT=remote sh "$hook" --now >"$root/out" 2>&1
check "DOCKER_HOST wins over DOCKER_CONTEXT, and stays pinned" 'grep "docker volume rm" "$SHIM_LOG" | grep -q "host=unix:///tmp/colima.sock" && ! shim_has "context inspect"'
unset DISK_HYGIENE_VOLUMES DISK_HYGIENE_VOLUME_MIN_AGE_HOURS

# --- timeouts -----------------------------------------------------------------------------------
reset; echo 30 >"$FAKE/slow"
start=$(date +%s)
DISK_HYGIENE_VOLUMES=1 DISK_HYGIENE_TIMEOUT_SECONDS=1 sh "$hook" --now >"$root/out" 2>&1
took=$(( $(date +%s) - start ))
check "hung docker: call times out, run finishes ($took s)" '[ "$took" -lt 10 ] && grep -q "not responding, skipped" "$root/out" && grep -q " done " "$root/out"'
rm -f "$FAKE/slow"

# --- build cache --------------------------------------------------------------------------------
reset; DISK_HYGIENE_BUILD_CACHE=1 sh "$hook" --now >"$root/out" 2>&1
check "BUILD_CACHE=1: prune with age filter" 'shim_has "builder prune -f --filter until=168h"'
check "prune pinned to the local daemon and its default builder" 'grep "builder prune" "$SHIM_LOG" | grep -q "host=unix:///var/run/docker.sock builder=default"'
check "prune: command and result both logged with timestamps" 'grep -q "^[0-9-]* [0-9:]* run: docker builder prune" "$root/out" && grep -q "^[0-9-]* [0-9:]* build-cache: Total: 1.2GB" "$root/out"'

# --- caches -------------------------------------------------------------------------------------
export DISK_HYGIENE_CACHES=1
st="$HOME/Library/Arduino15/staging"; ship="$HOME/Library/Caches/com.microsoft.VSCode.ShipIt"

reset; dry
check "dry-run: old cache kept, reported" '[ -d "$st" ] && grep -q "would run: rm -rf $st" "$root/out"'

reset; echo 3 >"$FAKE/pgrep_rc"; now
check "pgrep error (exit 3): cache kept" '[ -d "$st" ] && grep -q "cannot check owner" "$root/out"'
reset; echo 0 >"$FAKE/pgrep_rc"; now
check "owner running (pgrep 0): cache kept" '[ -d "$st" ] && grep -q "in use" "$root/out"'
check "pgrep asked with the owner pattern" 'shim_has "pgrep -f arduino-cli|Arduino IDE"'

# pgrep missing entirely: PATH with the tools the hook needs, but no pgrep
nopg="$root/nopgrep-bin"; mkdir -p "$nopg"
for t in sh df awk date find cut sed tr grep head tail mkdir id cat rm mv sleep nohup timeout; do
  p=$(command -v "$t" 2>/dev/null) && case "$p" in /*) ln -s "$p" "$nopg/$t" ;; esac
done
reset; PATH="$nopg" "$nopg/sh" "$hook" --now >"$root/out" 2>&1
check "pgrep missing: cache kept" '[ -d "$st" ] && grep -q "pgrep missing" "$root/out"'

mkdir -p "$ship"; echo new >"$ship/update.zip"
reset; now
check "old allow-listed cache removed when its owner is not running" '[ ! -e "$st" ]'
check "recently changed cache kept" '[ -d "$ship" ] && grep -q "changed in the last" "$root/out"'

mkdir -p "$root/precious"; echo keep >"$root/precious/data"; make_old "$root/precious"
rm -rf "$ship"; ln -s "$root/precious" "$ship"
reset; now
check "symlinked cache path: not followed" '[ -f "$root/precious/data" ] && [ -L "$ship" ]'
unset DISK_HYGIENE_CACHES

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
