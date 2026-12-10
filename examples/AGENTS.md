## Git worktrees

Before you finish a task, run:

    sh "$HOME/.local/share/worktree-cleanup/worktree-cleanup-check.sh" --check

If it lists worktrees, remove each one with `git worktree remove "<path>"` (no `--force`;
if git refuses, leave that worktree), then run `git worktree prune`. Keep worktrees that are
still in use (a running server, another agent) and tell the user which ones you kept.
