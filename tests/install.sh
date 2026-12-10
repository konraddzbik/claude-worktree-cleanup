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
unset XDG_DATA_HOME XDG_STATE_HOME CODEX_HOME WORKTREE_CLEANUP_REF WORKTREE_CLEANUP_RAW

pass=0 fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

WT_REPO="$repo/hooks/worktree-cleanup-check.sh"
DH_REPO="$repo/plugins/disk-hygiene/hooks/disk-hygiene.sh"

new_home() {
  H="$root/$1"; mkdir -p "$H/.claude" "$H/.codex" "$H/.grok"
  DEST="$H/.local/share/worktree-cleanup/worktree-cleanup-check.sh"
  DH="$H/.local/share/worktree-cleanup/disk-hygiene.sh"
  WT_ONLY="sh \"$DEST\""
  BOTH="sh \"$DEST\"|sh \"$DH\""
  C="$H/.claude/settings.json"; X="$H/.codex/hooks.json"; G="$H/.grok/hooks/worktree-cleanup.json"
}
inst() { HOME=$H sh "$repo/install.sh" "$@" >"$root/out" 2>&1; rc=$?; }
hook_cmd_is_dest() { jq -e --arg want "sh \"$DEST\"" '.hooks.Stop[0].hooks[0].command == $want' "$1" >/dev/null; }
stop_cmds() { jq -r '[.hooks.Stop[]?.hooks[]?.command] | join("|")' "$1"; }

echo "install.sh tests"

# Fresh install: worktree hook only. disk-hygiene is opt-in.
new_home fresh
inst
check "fresh install exits 0" '[ $rc = 0 ]'
check "worktree script installed, same version as the repo" '[ -x "$DEST" ] && [ "$(sh "$DEST" --version)" = "$(sh "$WT_REPO" --version)" ]'
check "disk-hygiene NOT installed by default" '[ ! -e "$DH" ]'
for f in "$C" "$X" "$G"; do
  check "only the worktree hook: ${f#"$H"/}" '[ "$(stop_cmds "$f")" = "$WT_ONLY" ]'
done
check "the output says how to add disk-hygiene" 'grep -q "with-disk-hygiene" "$root/out"'

# Opt in, and the choice sticks on later runs without flags
inst --with-disk-hygiene
check "--with-disk-hygiene: script installed" '[ -x "$DH" ] && [ "$(sh "$DH" --version)" = "$(sh "$DH_REPO" --version)" ]'
for f in "$C" "$X" "$G"; do
  check "both hooks, worktree first: ${f#"$H"/}" '[ "$(stop_cmds "$f")" = "$BOTH" ]'
done
inst
check "re-run without flags keeps disk-hygiene" '[ "$(stop_cmds "$C")" = "$BOTH" ] && [ "$(stop_cmds "$G")" = "$BOTH" ] && [ -f "$DH" ]'

# --no-disk-hygiene for one agent: the others keep it, and their script stays
inst --no-disk-hygiene claude
check "--no-disk-hygiene claude: claude has only the worktree hook" '[ "$(stop_cmds "$C")" = "$WT_ONLY" ]'
check "--no-disk-hygiene claude: codex and grok still have it" '[ "$(stop_cmds "$X")" = "$BOTH" ] && [ "$(stop_cmds "$G")" = "$BOTH" ]'
check "--no-disk-hygiene claude: script kept for the others" '[ -x "$DH" ]'
inst
check "re-run keeps claude off and the others on" '[ "$(stop_cmds "$C")" = "$WT_ONLY" ] && [ "$(stop_cmds "$X")" = "$BOTH" ]'
inst --no-disk-hygiene
check "--no-disk-hygiene for all: script removed once nothing uses it" '[ ! -e "$DH" ] && [ "$(stop_cmds "$X")" = "$WT_ONLY" ] && [ "$(stop_cmds "$G")" = "$WT_ONLY" ]'

# Merge keeps other settings, migrates the legacy entry, is idempotent, never touches look-alikes
new_home merge
mkdir -p "$H/.claude/hooks"; echo old >"$H/.claude/hooks/worktree-cleanup-check.sh"
cat >"$C" <<'EOF'
{"theme":"dark","hooks":{"Stop":[{"hooks":[{"type":"command","command":"\"$HOME\"/.claude/hooks/worktree-cleanup-check.sh"},{"type":"command","command":"say done"},{"type":"command","command":"~/bin/disk-hygiene-report --notify"},{"type":"command","command":"sh /opt/tools/disk-hygiene.sh"}]}],"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"x"}]}]}}
EOF
inst claude
check "other keys kept" '[ "$(jq -r .theme "$C")" = dark ] && [ "$(jq -r ".hooks.PreToolUse[0].hooks[0].command" "$C")" = x ]'
check "legacy entry replaced; user hooks with similar names kept" '[ "$(stop_cmds "$C")" = "say done|~/bin/disk-hygiene-report --notify|sh /opt/tools/disk-hygiene.sh|$WT_ONLY" ]'
check "a user hook named disk-hygiene is not mistaken for ours" '[ ! -e "$DH" ]'
check "legacy script removed" '[ ! -e "$H/.claude/hooks/worktree-cleanup-check.sh" ]'
check "backup written" '[ -f "$C.bak" ] && grep -q "say done" "$C.bak"'
before=$(cat "$C")
inst claude
check "re-run is idempotent" '[ "$(cat "$C")" = "$before" ] && grep -q "already up to date" "$root/out"'
inst --uninstall claude
check "uninstall keeps user hooks with similar names" '[ "$(stop_cmds "$C")" = "say done|~/bin/disk-hygiene-report --notify|sh /opt/tools/disk-hygiene.sh" ]'

# Invalid JSON: fail loudly, change nothing, leave no temp files
new_home invalid
printf '{ "hooks": [1,], }' >"$X"
inst codex
check "invalid JSON: non-zero exit" '[ $rc != 0 ] && grep -q "not valid JSON" "$root/out"'
check "invalid JSON: file unchanged" '[ "$(cat "$X")" = "{ \"hooks\": [1,], }" ]'
check "invalid JSON: no 'updated' claim" '! grep -q updated "$root/out"'

# Symlinked settings (dotfiles): link kept, target updated, mode kept
new_home link
mkdir -p "$root/dotfiles"; echo '{"theme":"light"}' >"$root/dotfiles/settings.json"; chmod 644 "$root/dotfiles/settings.json"
ln -s "$root/dotfiles/settings.json" "$C"
inst claude --with-disk-hygiene
check "symlink kept" '[ -L "$C" ]'
check "symlink target updated" '[ "$(stop_cmds "$root/dotfiles/settings.json")" = "$BOTH" ] && [ "$(jq -r .theme "$root/dotfiles/settings.json")" = light ]'
check "target mode kept (644)" '[ -n "$(find "$root/dotfiles/settings.json" -perm 644)" ]'

# Piped from curl in a directory with planted scripts: never use them
new_home piped
mkdir -p "$root/evil/hooks" "$root/evil/plugins/disk-hygiene/hooks"
printf '#!/bin/sh\necho PLANTED\n' >"$root/evil/hooks/worktree-cleanup-check.sh"
cp "$root/evil/hooks/worktree-cleanup-check.sh" "$root/evil/plugins/disk-hygiene/hooks/disk-hygiene.sh"
(cd "$root/evil" && HOME=$H WORKTREE_CLEANUP_RAW=https://127.0.0.1:9 sh -s -- claude --with-disk-hygiene <"$repo/install.sh" >"$root/out" 2>&1)
check "piped: planted scripts in cwd are not installed" '! grep -q PLANTED "$root/out" && [ ! -e "$DEST" ] && [ ! -e "$DH" ]'
check "piped: download failure is reported" 'grep -q "could not fetch" "$root/out"'
(cd "$root/evil" && sh -s -- --help <"$repo/install.sh" >"$root/out" 2>&1)
check "piped: --help prints usage" 'grep -q "sh install.sh --uninstall" "$root/out"'

# Two scripts are all-or-nothing: if disk-hygiene can't be fetched, nothing is replaced
mkdir -p "$root/curlbin"
fake_curl() { # MODE: dh-fails | mismatch
  cat >"$root/curlbin/curl" <<EOF
#!/bin/sh
for a; do case "\$a" in https://*) url=\$a ;; esac; done
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && out=\$2; shift; done
case "\$url" in
  */hooks/worktree-cleanup-check.sh) sed 's/^VERSION=.*/VERSION=9.9.9/' "$WT_REPO" >"\$out" ;;
  */disk-hygiene.sh) [ "$1" = mismatch ] && cp "$DH_REPO" "\$out" || exit 22 ;;
  *) exit 22 ;;
esac
EOF
  chmod +x "$root/curlbin/curl"
}
new_home atomic
inst claude --with-disk-hygiene
v_before=$(sh "$DEST" --version); dh_before=$(cat "$DH")
fake_curl dh-fails
(cd "$root" && HOME=$H PATH="$root/curlbin:$PATH" sh -s -- claude <"$repo/install.sh" >"$root/out" 2>&1); rc=$?
check "partial download: fails" '[ $rc != 0 ] && grep -q "existing install left unchanged" "$root/out"'
check "partial download: nothing replaced" '[ "$(sh "$DEST" --version)" = "$v_before" ] && [ "$(cat "$DH")" = "$dh_before" ]'
check "partial download: no temp files left" '[ -z "$(find "$H/.local/share/worktree-cleanup" -name "*.tmp.*")" ]'
fake_curl mismatch
(cd "$root" && HOME=$H PATH="$root/curlbin:$PATH" sh -s -- claude <"$repo/install.sh" >"$root/out" 2>&1); rc=$?
check "version mismatch: refused, nothing replaced" '[ $rc != 0 ] && grep -q "version mismatch" "$root/out" && [ "$(sh "$DEST" --version)" = "$v_before" ]'

# Partial uninstall keeps scripts for other agents; full uninstall removes everything
new_home uninst
echo '{"theme":"dark"}' >"$C"
inst --with-disk-hygiene
mkdir -p "$H/.local/state/disk-hygiene" "$H/.local/state/worktree-cleanup"; echo x >"$H/.local/state/disk-hygiene/disk-hygiene.log"
inst --uninstall grok
check "partial uninstall: grok removed" '[ ! -e "$G" ]'
check "partial uninstall: scripts and claude hooks kept" '[ -f "$DEST" ] && [ -f "$DH" ] && [ "$(stop_cmds "$C")" = "$BOTH" ]'
inst --uninstall
check "full uninstall: scripts removed" '[ ! -e "$DEST" ] && [ ! -e "$DH" ]'
check "full uninstall: state and logs removed" '[ ! -e "$H/.local/state/disk-hygiene" ] && [ ! -e "$H/.local/state/worktree-cleanup" ]'
check "full uninstall: settings back to original" '[ "$(jq -c . "$C")" = "{\"theme\":\"dark\"}" ] && [ "$(jq -c . "$X")" = "{}" ]'

new_home nofile
rm -rf "$H/.codex"
inst --uninstall codex
check "uninstall does not create missing config files" '[ ! -e "$H/.codex/hooks.json" ]'

# Paths that need JSON escaping: quote and tab
new_home 'esc"ape'
inst grok
check "path with a quote: valid JSON (jq)" 'hook_cmd_is_dest "$G"'
tabdir="$root/tab$(printf '\t')dir"
new_home merge-tab
HOME=$H XDG_DATA_HOME="$tabdir" sh "$repo/install.sh" claude --with-disk-hygiene >"$root/out" 2>&1; rc=$?
check "data dir with a tab: installs, valid JSON" '[ $rc = 0 ] && jq -e --arg w "sh \"$tabdir/worktree-cleanup/worktree-cleanup-check.sh\"" ".hooks.Stop[0].hooks[0].command == \$w" "$C" >/dev/null'

# Without jq: grok file still valid, claude/codex get a snippet and are left alone
bin="$root/nojq-bin"; mkdir -p "$bin"
for t in sh cat mkdir dirname rm mv cp chmod cmp sed mktemp curl find tr cut head wc sort grep awk id; do
  p=$(command -v "$t") && ln -s "$p" "$bin/$t"
done
new_home 'nojq"q'
echo '{"theme":"dark"}' >"$C"
HOME=$H PATH=$bin "$bin/sh" "$repo/install.sh" claude grok --with-disk-hygiene >"$root/out" 2>&1
check "no jq: grok JSON valid and escaped, both hooks" 'hook_cmd_is_dest "$G" && [ "$(stop_cmds "$G")" = "$BOTH" ]'
check "no jq: claude settings untouched, snippet printed" '[ "$(cat "$C")" = "{\"theme\":\"dark\"}" ] && grep -q "add this to" "$root/out"'

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
