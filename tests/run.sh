#!/bin/sh
# End-to-end tests: build throwaway repos with a bare "remote" and check what the hook reports.
# Usage: sh tests/run.sh
set -u

here=$(cd "$(dirname "$0")" && pwd)
hook="$here/../hooks/worktree-cleanup-check.sh"
root=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/wtc-test.XXXXXX")" && pwd -P)
trap 'rm -rf "$root"' EXIT INT TERM
export TMPDIR="$root/tmp"
mkdir -p "$TMPDIR"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
unset WORKTREE_CLEANUP_DISABLE WORKTREE_CLEANUP_FETCH WORKTREE_CLEANUP_LANG WORKTREE_CLEANUP_GRACE_MINUTES

pass=0 fail=0
ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; }

# new_repo NAME: bare remote + clone with one pushed commit; prints the clone path
new_repo() {
  git init -q --bare "$root/$1.git"
  git clone -q "$root/$1.git" "$root/$1" 2>/dev/null
  git -C "$root/$1" commit -q --allow-empty -m init
  git -C "$root/$1" push -q origin HEAD:main 2>/dev/null
  git -C "$root/$1" fetch -q
  echo "$root/$1"
}

# run_hook DIR [JSON]: runs the hook with cwd taken from JSON; sets $code and $err
n=0
run_hook() {
  n=$((n + 1))
  json=${2:-"{\"session_id\":\"s$$-$(date +%s)-$n\",\"cwd\":\"$1\",\"stop_hook_active\":false}"}
  err=$(cd / && printf '%s' "$json" | sh "$hook" 2>&1 >/dev/null); code=$?
}

expect_reported() { run_hook "$1"; if [ $code = 2 ] && printf '%s' "$err" | grep -qF "$2"; then ok "$3"; else bad "$3 (exit $code: $err)"; fi; }
expect_silent()   { run_hook "$1"; if [ $code = 0 ]; then ok "$2"; else bad "$2 (exit $code: $err)"; fi; }

echo "worktree-cleanup-check tests"

r=$(new_repo plain)
expect_silent "$r" "no linked worktrees: silent"

# Finished: commit on a feature branch, pushed
git -C "$r" worktree add -q -b finished "$root/wt done"
git -C "$root/wt done" commit -q --allow-empty -m work
git -C "$root/wt done" push -q origin finished 2>/dev/null
expect_reported "$r" "$root/wt done" "pushed + clean worktree (path with spaces) is reported"

run_hook "$r" '{"cwd":"'"$r"'","stop_hook_active":true}'
if [ $code = 0 ]; then ok "stop_hook_active=true: lets the agent stop"; else bad "stop_hook_active loop guard (exit $code)"; fi

run_hook "$r" '{"cwd":"'"$r"'","stopHookActive": true}'
if [ $code = 0 ]; then ok "camelCase stopHookActive also honoured"; else bad "camelCase loop guard (exit $code)"; fi

json='{"sessionId":"grok-1","cwd":"'"$r"'"}'
run_hook "$r" "$json"; first=$code
run_hook "$r" "$json"; second=$code
if [ "$first" = 2 ] && [ "$second" = 0 ]; then ok "same list reported once per session (no stop_hook_active)"; else bad "session dedupe ($first then $second)"; fi

out=$(cd "$r" && sh "$hook" --check); code=$?
if [ $code = 1 ] && printf '%s' "$out" | grep -qF "wt done"; then ok "--check lists it and exits 1"; else bad "--check (exit $code)"; fi

export WORKTREE_CLEANUP_DISABLE=1; run_hook "$r"; unset WORKTREE_CLEANUP_DISABLE
if [ $code = 0 ]; then ok "WORKTREE_CLEANUP_DISABLE=1 silences it"; else bad "disable (exit $code)"; fi

export WORKTREE_CLEANUP_LANG=pl; run_hook "$r"; unset WORKTREE_CLEANUP_LANG
if printf '%s' "$err" | grep -q 'Skończone'; then ok "WORKTREE_CLEANUP_LANG=pl"; else bad "polish message"; fi

git -C "$r" worktree remove "$root/wt done"
expect_silent "$r" "after git worktree remove: silent"

# Unpushed commit
git -C "$r" worktree add -q -b local "$root/wt-local"
git -C "$root/wt-local" commit -q --allow-empty -m wip
expect_silent "$r" "unpushed commit: kept"
git -C "$r" worktree remove --force "$root/wt-local"

# Tracked change
git -C "$r" worktree add -q -b dirty "$root/wt-dirty"
echo x >"$root/wt-dirty/f"; git -C "$root/wt-dirty" add f; git -C "$root/wt-dirty" commit -q -m f
git -C "$root/wt-dirty" push -q origin dirty 2>/dev/null
echo y >"$root/wt-dirty/f"
expect_silent "$r" "tracked modification: kept"
git -C "$root/wt-dirty" checkout -q f

# Untracked file
echo new >"$root/wt-dirty/notes.txt"
expect_silent "$r" "untracked file: kept"

# Ignored files don't count
rm "$root/wt-dirty/notes.txt"
printf 'node_modules/\n' >"$root/wt-dirty/.gitignore"
git -C "$root/wt-dirty" add .gitignore; git -C "$root/wt-dirty" commit -q -m ignore
git -C "$root/wt-dirty" push -q origin dirty 2>/dev/null
mkdir "$root/wt-dirty/node_modules"; echo x >"$root/wt-dirty/node_modules/pkg"
expect_reported "$r" "$root/wt-dirty" "ignored files only (node_modules): reported"

# Locked
git -C "$r" worktree lock "$root/wt-dirty"
expect_silent "$r" "locked worktree: kept"
git -C "$r" worktree unlock "$root/wt-dirty"
git -C "$r" worktree remove --force "$root/wt-dirty"

# Fresh worktree, HEAD already on origin/main
git -C "$r" worktree add -q -b fresh "$root/wt-fresh" origin/main
expect_silent "$r" "fresh untouched worktree inside grace period: kept"
export WORKTREE_CLEANUP_GRACE_MINUTES=0; run_hook "$r"; unset WORKTREE_CLEANUP_GRACE_MINUTES
if [ $code = 2 ]; then ok "fresh worktree reported once grace period is 0"; else bad "grace=0 (exit $code)"; fi
git -C "$r" worktree remove --force "$root/wt-fresh"

# Detached worktree on a pushed commit, touched (HEAD moved)
git -C "$r" worktree add -q --detach "$root/wt-detached" origin/main
git -C "$root/wt-detached" commit -q --allow-empty -m d
git -C "$root/wt-detached" push -q origin HEAD:refs/heads/det 2>/dev/null
expect_reported "$r" "$root/wt-detached" "detached HEAD on pushed commit: reported"

# Hook run from inside a linked worktree still sees siblings
expect_reported "$root/wt-detached" "$root/wt-detached" "cwd inside a linked worktree works"

# Missing directory (prunable) is not reported
rm -rf "$root/wt-detached"
expect_silent "$r" "deleted directory (prunable): not reported"

# Outside git
mkdir "$root/nogit"
expect_silent "$root/nogit" "outside a git repo: silent"

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
