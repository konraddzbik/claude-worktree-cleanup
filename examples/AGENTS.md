## Git worktrees

Before you finish a task, run:

    sh "$HOME/.local/share/worktree-cleanup/worktree-cleanup-check.sh" --check

Remove each worktree listed under "Finished" with `git worktree remove "<path>"` (never
`--force`; if git refuses, leave that worktree), then run `git worktree prune`. Leave the ones
listed under "Kept" alone. Keep worktrees that are still in use (a running server, another
agent) and tell the user which ones you kept.
