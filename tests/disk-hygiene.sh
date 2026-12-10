#!/bin/sh
# Tests for hooks/disk-hygiene.sh in a throwaway $HOME, with fake docker and colima on PATH,
# so the real Docker is never touched.
# Usage: sh tests/disk-hygiene.sh
# Assertions are strings evaluated later by check(), so single quotes are intended.
# shellcheck disable=SC2016,SC2034
set -u

here=$(cd "$(dirname "$0")" && pwd)
hook="$here/../hooks/disk-hygiene.sh"
root=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/dh-test.XXXXXX")" && pwd -P)
busy_pid=""
trap '[ -n "$busy_pid" ] && kill "$busy_pid" 2>/dev/null; rm -rf "$root"' EXIT
trap 'exit 130' INT TERM
for v in $(env | sed -n 's/^\(DISK_HYGIENE_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
unset WORKTREE_CLEANUP_LANG
export HOME="$root/home" XDG_STATE_HOME="$root/home/.local/state" SHIM_LOG="$root/shim.log"
mkdir -p "$HOME"
log="$XDG_STATE_HOME/disk-hygiene/disk-hygiene.log"

pass=0 fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# --- fake docker / colima ---------------------------------------------------------------------
OLD=1111111111111111111111111111111111111111111111111111111111111111
YOUNG=2222222222222222222222222222222222222222222222222222222222222222
ZULU=3333333333333333333333333333333333333333333333333333333333333333
export OLD YOUNG ZULU
mkdir -p "$root/bin"
cat >"$root/bin/docker" <<'EOF'
#!/bin/sh
echo "docker $*" >>"$SHIM_LOG"
case "$1 ${2:-}" in
  "info "*) exit 0 ;;
  "volume ls") printf '%s\n' "$OLD" "$YOUNG" "$ZULU" named-old ;;
  "volume inspect")
    case "$5" in
      "$OLD") echo "2020-01-01T10:00:00+01:00" ;;
      "$ZULU") echo "2020-01-01T10:00:00Z" ;;
      named-old) echo "2020-01-01T10:00:00+01:00" ;;
      *) date -u +%Y-%m-%dT%H:%M:%SZ ;;
    esac ;;
  "volume rm") echo "$3" ;;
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
chmod +x "$root/bin/docker" "$root/bin/colima"
PATH="$root/bin:$PATH"; export PATH

reset() { rm -rf "$XDG_STATE_HOME" "$SHIM_LOG"; : >"$SHIM_LOG"; }
now() { sh "$hook" --now >"$root/out" 2>&1; }
dry() { sh "$hook" --dry-run >"$root/out" 2>&1; }
hook_run() { printf '{"session_id":"s","stop_hook_active":false}' | sh "$hook" >"$root/out" 2>"$root/err"; rc=$?; }
wait_bg() { i=0; while [ -d "$XDG_STATE_HOME/disk-hygiene/lock" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done; }
shim_has() { grep -qF -- "$1" "$SHIM_LOG"; }
make_old() { find "$1" -exec touch -t 202001010000 {} +; }

echo "disk-hygiene tests"

check "--version matches plugin.json" '[ "$(sh "$hook" --version)" = "$(sed -n "s/.*\"version\": *\"\([^\"]*\)\".*/\1/p" "$here/../.claude-plugin/plugin.json")" ]'

# --- hook mode ----------------------------------------------------------------------------------
reset
export DISK_HYGIENE_WARN_FREE_GB=999999999
hook_run; wait_bg
check "hook mode exits 0" '[ $rc = 0 ]'
check "low space: systemMessage printed" 'grep -q "\"systemMessage\": \"Low disk space" "$root/out"'
if command -v jq >/dev/null 2>&1; then check "systemMessage is valid JSON" 'jq -e .systemMessage "$root/out" >/dev/null'; fi
export DISK_HYGIENE_LANG=pl; hook_run; unset DISK_HYGIENE_LANG
check "DISK_HYGIENE_LANG=pl" 'grep -q "Mało miejsca" "$root/out"'
export DISK_HYGIENE_WARN_FREE_GB=0; hook_run; unset DISK_HYGIENE_WARN_FREE_GB
check "WARN_FREE_GB=0: no output" '[ ! -s "$root/out" ]'

reset
hook_run; wait_bg
check "first stop starts background maintenance" '[ "$(grep -c " start " "$log")" = 1 ] && grep -q " done " "$log"'
hook_run; wait_bg
check "second stop within the interval does nothing" '[ "$(grep -c " start " "$log")" = 1 ]'
check "lock released after the run" '[ ! -d "$XDG_STATE_HOME/disk-hygiene/lock" ]'
export DISK_HYGIENE_INTERVAL_MINUTES=0; hook_run; wait_bg; unset DISK_HYGIENE_INTERVAL_MINUTES
check "INTERVAL_MINUTES=0 runs every stop" '[ "$(grep -c " start " "$log")" = 2 ]'

reset
mkdir -p "$XDG_STATE_HOME/disk-hygiene/lock"
export DISK_HYGIENE_INTERVAL_MINUTES=0; hook_run; sleep 0.5; unset DISK_HYGIENE_INTERVAL_MINUTES
check "a fresh lock held by another run: skipped" '[ ! -s "$log" ]'
rmdir "$XDG_STATE_HOME/disk-hygiene/lock"

reset
mkdir -p "$root/elsewhere" "$XDG_STATE_HOME"; ln -s "$root/elsewhere" "$XDG_STATE_HOME/disk-hygiene"
hook_run; sleep 0.5
check "symlinked state dir: not trusted, nothing runs" '[ -z "$(find "$root/elsewhere" -type f)" ] && [ ! -s "$SHIM_LOG" ]'
rm "$XDG_STATE_HOME/disk-hygiene"

reset
export DISK_HYGIENE_DISABLE=1; hook_run; sleep 0.3; unset DISK_HYGIENE_DISABLE
check "DISABLE=1: nothing at all" '[ ! -s "$root/out" ] && [ ! -e "$XDG_STATE_HOME/disk-hygiene" ]'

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

# --- volumes ------------------------------------------------------------------------------------
export DISK_HYGIENE_VOLUMES=1
reset; now
check "old anonymous dangling volume (+01:00) removed" 'shim_has "volume rm $OLD"'
check "old anonymous dangling volume (Z) removed" 'shim_has "volume rm $ZULU"'
check "young anonymous volume kept" '! shim_has "volume rm $YOUNG"'
check "named volume never touched" '! shim_has "volume rm named-old" && ! shim_has "inspect -f {{.CreatedAt}} named-old"'
check "only dangling volumes are listed" 'shim_has "volume ls -q --filter dangling=true"'
reset; dry
check "dry-run: volumes only reported" '! shim_has "volume rm" && grep -q "would remove volume $OLD" "$root/out"'
unset DISK_HYGIENE_VOLUMES

# --- build cache --------------------------------------------------------------------------------
reset; DISK_HYGIENE_BUILD_CACHE=1 sh "$hook" --now >/dev/null 2>&1
check "BUILD_CACHE=1: prune with age filter" 'shim_has "builder prune -f --filter until=168h"'

# --- caches -------------------------------------------------------------------------------------
export DISK_HYGIENE_CACHES=1
st="$HOME/Library/Arduino15/staging"; ship="$HOME/Library/Caches/com.microsoft.VSCode.ShipIt"

reset; dry
check "dry-run: old cache kept, reported" '[ -d "$st" ] && grep -q "would run: rm -rf $st" "$root/out"'

mkdir -p "$ship"; echo new >"$ship/update.zip"
reset; now
check "old allow-listed cache removed" '[ ! -e "$st" ]'
check "recently changed cache kept" '[ -d "$ship" ] && grep -q "changed in the last" "$root/out"'

make_old "$ship"
# A process whose command line contains "ShipIt": a shell script waiting on a child sleep
# (a renamed sleep binary is refused by multi-call coreutils such as uutils on Ubuntu).
printf '#!/bin/sh\ntrap '"'"'kill $! 2>/dev/null; exit 0'"'"' TERM\nsleep 30 & wait\n' >"$root/bin/ShipIt"
chmod +x "$root/bin/ShipIt"
"$root/bin/ShipIt" & busy_pid=$!
sleep 0.2
reset; now
check "cache whose owner is running: kept" '[ -d "$ship" ] && grep -q "in use" "$root/out"'
kill "$busy_pid" 2>/dev/null; wait "$busy_pid" 2>/dev/null; busy_pid=""

mkdir -p "$root/precious"; echo keep >"$root/precious/data"; make_old "$root/precious"
rm -rf "$ship"; ln -s "$root/precious" "$ship"
reset; now
check "symlinked cache path: not followed" '[ -f "$root/precious/data" ] && [ -L "$ship" ]'
unset DISK_HYGIENE_CACHES

check "unknown option: exit 64" 'sh "$hook" --bogus >/dev/null 2>&1; [ $? = 64 ]'

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
