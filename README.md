# claude-worktree-cleanup

A [Claude Code](https://claude.com/claude-code) **Stop hook** that stops git worktrees from piling up on disk.

Agents like to create a worktree per task and then forget about it. Each one can carry
hundreds of MB of `node_modules`, `.venv` and build caches. This hook refuses to let
Claude end its turn while the current repo still has *finished* worktrees, and tells it
to remove them first.

## What counts as "finished"

A worktree (other than the main one) is reported when **all** of these hold:

- its directory still exists,
- it has no changes to tracked files (`git status --porcelain --untracked-files=no` is empty),
- its `HEAD` commit is already on some remote-tracking branch (`git branch -r --contains HEAD`).

So removing it loses no committed work, and the branch itself stays.

## Behaviour

- Exits `0` (no-op) outside a git repo or when nothing is finished.
- Otherwise prints the list to stderr and exits `2`, which makes Claude Code block the stop
  and feed the message back to Claude, asking it to run
  `git worktree remove --force <path>` + `git worktree prune` and drop test databases,
  keeping only worktrees still in use (e.g. with a running server).
- On the second round (`"stop_hook_active": true` in the hook input) it exits `0`, so it
  never loops forever.

Messages are currently in Polish.

## Install

```sh
mkdir -p ~/.claude/hooks
curl -fsSL https://raw.githubusercontent.com/konraddzbik/claude-worktree-cleanup/main/hooks/worktree-cleanup-check.sh \
  -o ~/.claude/hooks/worktree-cleanup-check.sh
chmod +x ~/.claude/hooks/worktree-cleanup-check.sh
```

Then merge [`examples/settings.json`](examples/settings.json) into `~/.claude/settings.json`
(or a project's `.claude/settings.json`).

Requirements: POSIX `sh`, `git`, `awk`, `grep`.

## Known limitations / roadmap

- **Fresh worktrees look finished:** a worktree created a moment ago, with no new commits yet,
  has a `HEAD` that is already on `origin/main`, so it is reported as finished and Claude may
  remove a worktree where work is just starting.
- **Untracked files:** the check ignores untracked files, but the suggested
  `git worktree remove --force` deletes them. Untracked work in a worktree could be lost.
- **Stale remote refs:** "on a remote" is judged from local remote-tracking refs, without `git fetch`.
- **Only the current repo:** worktrees of other repos are not checked.
- **"In use" detection** is left to Claude; the hook does not check for running processes.
- **Paths with spaces** break the `for wt in $(...)` loop.
- Polish-only messages; no tests yet.

## License

MIT, see [LICENSE](LICENSE).
