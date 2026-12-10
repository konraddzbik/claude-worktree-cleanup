#!/bin/sh
# Installer tests in a throwaway $HOME. Needs jq.
# Usage: sh tests/install.sh
# Assertions are strings evaluated later by check(), so single quotes are intended.
# shellcheck disable=SC2016,SC2034
set -u

repo=$(cd "$(dirname "$0")/.." && pwd)
root=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/wtc-install.XXXXXX")" && pwd -P)
trap 'rm -rf "$root"' EXIT
trap 'exit 130' INT TERM
unset XDG_DATA_HOME CODEX_HOME WORKTREE_CLEANUP_REF WORKTREE_CLEANUP_RAW

pass=0 fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

new_home() {
  H="$root/$1"; mkdir -p "$H/.claude" "$H/.codex" "$H/.grok"
  DEST="$H/.local/share/worktree-cleanup/worktree-cleanup-check.sh"
  DH="$H/.local/share/worktree-cleanup/disk-hygiene.sh"
  BOTH="sh \"$DEST\"|sh \"$DH\""
}
inst() { HOME=$H sh "$repo/install.sh" "$@" >"$root/out" 2>&1; rc=$?; }
hook_cmd_is_dest() { jq -e --arg want "sh \"$DEST\"" '.hooks.Stop[0].hooks[0].command == $want' "$1" >/dev/null; }
stop_cmds() { jq -r '[.hooks.Stop[]?.hooks[]?.command] | join("|")' "$1"; }

echo "install.sh tests"

# Fresh install for every detected agent
new_home fresh
inst
check "fresh install exits 0" '[ $rc = 0 ]'
check "script installed and executable" '[ -x "$DEST" ] && [ "$(sh "$DEST" --version)" = "$(sh "$repo/hooks/worktree-cleanup-check.sh" --version)" ]'
check "disk-hygiene installed and executable" '[ -x "$DH" ] && [ "$(sh "$DH" --version)" = "$(sh "$repo/hooks/disk-hygiene.sh" --version)" ]'
check "both hooks registered, worktree hook first" '[ "$(stop_cmds "$H/.claude/settings.json")" = "$BOTH" ]'
for f in "$H/.claude/settings.json" "$H/.codex/hooks.json" "$H/.grok/hooks/worktree-cleanup.json"; do
  check "valid config: ${f#"$H"/}" "jq -e '.hooks.Stop[0].hooks[0].command | contains(\"worktree-cleanup-check\")' '$f' >/dev/null"
done

# Merge keeps other settings, migrates the legacy entry, and is idempotent
new_home merge
mkdir -p "$H/.claude/hooks"; echo old >"$H/.claude/hooks/worktree-cleanup-check.sh"
cat >"$H/.claude/settings.json" <<'EOF'
{"theme":"dark","hooks":{"Stop":[{"hooks":[{"type":"command","command":"\"$HOME\"/.claude/hooks/worktree-cleanup-check.sh"},{"type":"command","command":"say done"},{"type":"command","command":"sh /old/disk-hygiene.sh"}]}],"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"x"}]}]}}
EOF
inst claude
s="$H/.claude/settings.json"
check "other keys kept" '[ "$(jq -r .theme "$s")" = dark ] && [ "$(jq -r ".hooks.PreToolUse[0].hooks[0].command" "$s")" = x ]'
check "other Stop hook kept, legacy entries replaced" '[ "$(stop_cmds "$s")" = "say done|$BOTH" ]'
check "legacy script removed" '[ ! -e "$H/.claude/hooks/worktree-cleanup-check.sh" ]'
check "backup written" '[ -f "$s.bak" ] && grep -q "say done" "$s.bak"'
before=$(cat "$s")
inst claude
check "re-run is idempotent" '[ "$(cat "$s")" = "$before" ] && grep -q "already up to date" "$root/out"'

# Invalid JSON: fail loudly, change nothing, leave no temp files
new_home invalid
printf '{ "hooks": [1,], }' >"$H/.codex/hooks.json"
inst codex
check "invalid JSON: non-zero exit" '[ $rc != 0 ] && grep -q "not valid JSON" "$root/out"'
check "invalid JSON: file unchanged" '[ "$(cat "$H/.codex/hooks.json")" = "{ \"hooks\": [1,], }" ]'
check "invalid JSON: no 'updated' claim" '! grep -q updated "$root/out"'

# Symlinked settings (dotfiles): link kept, target updated, mode kept
new_home link
mkdir -p "$root/dotfiles"; echo '{"theme":"light"}' >"$root/dotfiles/settings.json"; chmod 644 "$root/dotfiles/settings.json"
ln -s "$root/dotfiles/settings.json" "$H/.claude/settings.json"
inst claude
check "symlink kept" '[ -L "$H/.claude/settings.json" ]'
check "symlink target updated" '[ "$(stop_cmds "$root/dotfiles/settings.json")" = "$BOTH" ] && [ "$(jq -r .theme "$root/dotfiles/settings.json")" = light ]'
check "target mode kept (644)" '[ -n "$(find "$root/dotfiles/settings.json" -perm 644)" ]'

# Piped from curl in a directory with a planted hooks/ script: never use it
new_home piped
mkdir -p "$root/evil/hooks"
printf '#!/bin/sh\necho PLANTED\n' >"$root/evil/hooks/worktree-cleanup-check.sh"
(cd "$root/evil" && HOME=$H WORKTREE_CLEANUP_RAW=https://127.0.0.1:9 sh -s -- claude <"$repo/install.sh" >"$root/out" 2>&1)
check "piped: planted script in cwd is not installed" '! grep -q PLANTED "$root/out" && [ ! -e "$DEST" ]'
check "piped: download failure is reported" 'grep -q "download failed" "$root/out"'
(cd "$root/evil" && sh -s -- --help <"$repo/install.sh" >"$root/out" 2>&1)
check "piped: --help prints usage" 'grep -q "sh install.sh --uninstall" "$root/out"'

# Partial uninstall keeps the script for other agents; full uninstall removes everything
new_home uninst
echo '{"theme":"dark"}' >"$H/.claude/settings.json"
inst
inst --uninstall grok
check "partial uninstall: grok removed" '[ ! -e "$H/.grok/hooks/worktree-cleanup.json" ]'
check "partial uninstall: scripts and claude hooks kept" '[ -f "$DEST" ] && [ -f "$DH" ] && [ "$(stop_cmds "$H/.claude/settings.json")" = "$BOTH" ]'
inst --uninstall
check "full uninstall: scripts removed" '[ ! -e "$DEST" ] && [ ! -e "$DH" ]'
check "full uninstall: settings back to original" '[ "$(jq -c . "$H/.claude/settings.json")" = "{\"theme\":\"dark\"}" ] && [ "$(jq -c . "$H/.codex/hooks.json")" = "{}" ]'

# --no-disk-hygiene: only the worktree hook; a previous disk-hygiene install is removed
new_home nodh
inst claude
inst claude --no-disk-hygiene
check "--no-disk-hygiene: only the worktree hook registered" '[ "$(stop_cmds "$H/.claude/settings.json")" = "sh \"$DEST\"" ]'
check "--no-disk-hygiene: disk-hygiene script removed" '[ -f "$DEST" ] && [ ! -e "$DH" ]'

new_home nofile
rm -rf "$H/.codex"
HOME=$H sh "$repo/install.sh" --uninstall codex >"$root/out" 2>&1
check "uninstall does not create missing config files" '[ ! -e "$H/.codex/hooks.json" ]'

# Paths that need JSON escaping
new_home 'esc"ape'
inst grok
check "path with a quote: valid JSON (jq)" 'hook_cmd_is_dest "$H/.grok/hooks/worktree-cleanup.json"'

# Without jq: grok file still valid, claude/codex get a snippet and are left alone
bin="$root/nojq-bin"; mkdir -p "$bin"
for t in sh cat mkdir dirname rm mv cp chmod cmp sed mktemp curl find tr cut head wc sort grep awk id; do
  p=$(command -v "$t") && ln -s "$p" "$bin/$t"
done
new_home 'nojq"q'
echo '{"theme":"dark"}' >"$H/.claude/settings.json"
HOME=$H PATH=$bin "$bin/sh" "$repo/install.sh" claude grok >"$root/out" 2>&1
check "no jq: grok JSON valid and escaped" 'hook_cmd_is_dest "$H/.grok/hooks/worktree-cleanup.json"'
check "no jq: claude settings untouched, snippet printed" '[ "$(cat "$H/.claude/settings.json")" = "{\"theme\":\"dark\"}" ] && grep -q "add this to" "$root/out"'

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
