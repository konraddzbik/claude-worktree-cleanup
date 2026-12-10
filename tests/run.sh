#!/bin/sh
# End-to-end tests: build throwaway repos with a bare "remote" and check what the hook reports.
# Usage: sh tests/run.sh
set -u

here=$(cd "$(dirname "$0")" && pwd)
hook="$here/../hooks/worktree-cleanup-check.sh"
root=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/wtc-test.XXXXXX")" && pwd -P)
trap 'rm -rf "$root"' EXIT
trap 'exit 130' INT TERM
export TMPDIR="$root/tmp" XDG_STATE_HOME="$root/state"
mkdir -p "$TMPDIR"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
unset WORKTREE_CLEANUP_DISABLE WORKTREE_CLEANUP_FETCH WORKTREE_CLEANUP_LANG WORKTREE_CLEANUP_GRACE_MINUTES \
  WORKTREE_CLEANUP_DISPOSABLE WORKTREE_CLEANUP_JQ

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
command -v jq >/dev/null 2>&1 && have_jq=1 || have_jq=0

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

# State file: a planted symlink is replaced, never followed; state dir is private
sess=symlink-test
mkdir -p "$XDG_STATE_HOME/worktree-cleanup"
echo precious >"$root/victim"
ln -s "$root/victim" "$XDG_STATE_HOME/worktree-cleanup/$sess"
run_hook "$r" '{"session_id":"'"$sess"'","cwd":"'"$r"'"}'
if [ $code = 2 ] && [ "$(cat "$root/victim")" = precious ] && [ ! -L "$XDG_STATE_HOME/worktree-cleanup/$sess" ]; then
  ok "planted symlink in state dir is not followed"; else bad "state symlink (exit $code, victim: $(cat "$root/victim"))"; fi
if [ -n "$(find "$XDG_STATE_HOME/worktree-cleanup/$sess" -perm 600)" ]; then ok "state file is private (0600)"; else bad "state file is not 0600"; fi

# A symlinked state dir is not trusted: no dedupe, so the list is reported every time
mkdir -p "$root/elsewhere"
if (export XDG_STATE_HOME="$root/linked"; mkdir -p "$XDG_STATE_HOME"; ln -s "$root/elsewhere" "$XDG_STATE_HOME/worktree-cleanup"
 j='{"session_id":"x","cwd":"'"$r"'"}'
 a=$(printf '%s' "$j" | sh "$hook" 2>/dev/null; echo $?); b=$(printf '%s' "$j" | sh "$hook" 2>/dev/null; echo $?)
 [ "$a$b" = 22 ] && [ -z "$(find "$root/elsewhere" -type f)" ]); then ok "symlinked state dir is ignored"; else bad "symlinked state dir"; fi

# sed fallback parser (no jq)
export WORKTREE_CLEANUP_JQ=0
run_hook "$r"; c1=$code
run_hook "$r" '{"cwd":"'"$r"'","stop_hook_active": true}'; c2=$code
unset WORKTREE_CLEANUP_JQ
if [ "$c1$c2" = 20 ]; then ok "sed parser (WORKTREE_CLEANUP_JQ=0): cwd + loop guard"; else bad "sed parser ($c1 $c2)"; fi

# git never takes optional locks (GIT_OPTIONAL_LOCKS=0 reaches every git call)
mkdir -p "$root/shim"
real_git=$(command -v git)
# shellcheck disable=SC2016 # $GIT_OPTIONAL_LOCKS and $@ must expand in the shim, not here
printf '#!/bin/sh\necho "${GIT_OPTIONAL_LOCKS:-unset}" >>"%s/locks.log"\nexec "%s" "$@"\n' "$root" "$real_git" >"$root/shim/git"
chmod +x "$root/shim/git"
(PATH="$root/shim:$PATH"; export PATH; run_hook "$r")
if [ -s "$root/locks.log" ] && ! grep -qv '^0$' "$root/locks.log"; then ok "GIT_OPTIONAL_LOCKS=0 on every git call"; else bad "optional locks: $(sort -u "$root/locks.log" | tr '\n' ' ')"; fi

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

# status.showUntrackedFiles=no must not hide untracked files
git -C "$r" config status.showUntrackedFiles no
expect_silent "$r" "untracked file with status.showUntrackedFiles=no: kept"
git -C "$r" config --unset status.showUntrackedFiles

# Disposable ignored files don't count
rm "$root/wt-dirty/notes.txt"
printf 'node_modules/\n*.log\n.env\n' >"$root/wt-dirty/.gitignore"
git -C "$root/wt-dirty" add .gitignore; git -C "$root/wt-dirty" commit -q -m ignore
git -C "$root/wt-dirty" push -q origin dirty 2>/dev/null
mkdir -p "$root/wt-dirty/node_modules" "$root/wt-dirty/pkg/sub/node_modules"
echo x >"$root/wt-dirty/node_modules/pkg"; echo x >"$root/wt-dirty/pkg/sub/node_modules/m"; echo l >"$root/wt-dirty/debug.log"
expect_reported "$r" "$root/wt-dirty" "only disposable ignored files (node_modules, nested node_modules, *.log): reported"

# Non-disposable ignored file (.env) keeps the worktree and says why
echo SECRET=1 >"$root/wt-dirty/.env"
expect_silent "$r" "ignored .env: kept"
out=$(cd "$r" && sh "$hook" --check); code=$?
if [ $code = 0 ] && printf '%s' "$out" | grep -qF 'ignored files that may matter: .env'; then ok "--check explains why it was kept"; else bad "--check kept reason (exit $code: $out)"; fi
export WORKTREE_CLEANUP_DISPOSABLE=".env node_modules *.log"; run_hook "$r"; unset WORKTREE_CLEANUP_DISPOSABLE
if [ $code = 2 ]; then ok "WORKTREE_CLEANUP_DISPOSABLE overrides the list"; else bad "disposable override (exit $code)"; fi
rm "$root/wt-dirty/.env"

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

# Hook run from inside a linked worktree: never reports itself, still sees siblings
git -C "$r" worktree add -q -b sib "$root/wt-sibling" origin/main
git -C "$root/wt-sibling" commit -q --allow-empty -m s
git -C "$root/wt-sibling" push -q origin sib 2>/dev/null
run_hook "$root/wt-detached"
if [ $code = 2 ] && printf '%s' "$err" | grep -qF "$root/wt-sibling" && ! printf '%s' "$err" | grep -qF "$root/wt-detached"; then
  ok "cwd inside a linked worktree: reports siblings, not itself"; else bad "self worktree (exit $code: $err)"; fi
git -C "$r" worktree remove "$root/wt-sibling"

# jq decodes escaped JSON paths (quote in directory name)
if [ "$have_jq" = 1 ]; then
  q="$root/q\"dir"; git -C "$r" worktree add -q -b qq "$q" origin/main
  git -C "$q" commit -q --allow-empty -m q; git -C "$q" push -q origin qq 2>/dev/null
  run_hook "$q" '{"cwd":"'"$root"'/q\"dir"}'
  if [ $code = 2 ] && printf '%s' "$err" | grep -qF "$root/wt-detached" && ! printf '%s' "$err" | grep -qF "$q"; then
    ok "jq decodes escaped cwd"; else bad "escaped cwd (exit $code: $err)"; fi
  git -C "$r" worktree remove "$q"
fi

# Missing directory (prunable) is not reported
rm -rf "$root/wt-detached"
expect_silent "$r" "deleted directory (prunable): not reported"

# Outside git
mkdir "$root/nogit"
expect_silent "$root/nogit" "outside a git repo: silent"

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
