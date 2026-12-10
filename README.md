<div align="center">

# 🧹 worktree-cleanup

**Your coding agent makes a git worktree for every task and forgets about it.<br>This Stop hook makes it clean up before it says "done".**

[![CI](https://github.com/konraddzbik/claude-worktree-cleanup/actions/workflows/ci.yml/badge.svg)](https://github.com/konraddzbik/claude-worktree-cleanup/actions/workflows/ci.yml)
![POSIX sh](https://img.shields.io/badge/shell-POSIX%20sh-4EAA25?logo=gnubash&logoColor=white)
![Zero deps](https://img.shields.io/badge/dependencies-git%20only-blue)
[![License: MIT](https://img.shields.io/badge/license-MIT-yellow.svg)](LICENSE)

![Claude Code](https://img.shields.io/badge/Claude%20Code-supported-D97757?logo=anthropic&logoColor=white)
![Codex CLI](https://img.shields.io/badge/Codex%20CLI-supported-412991?logo=openai&logoColor=white)
![Grok Build](https://img.shields.io/badge/Grok%20Build-supported-000000?logo=x&logoColor=white)

</div>

---

Each forgotten worktree can carry **hundreds of MB** of `node_modules`, `.venv` and build caches, plus
stray test databases and dev servers. After a week of agent work you have twenty of them.

`worktree-cleanup` is a single POSIX shell script that runs when the agent tries to finish its turn.
If the repo still has worktrees whose work is **safely pushed**, it blocks the stop and tells the agent
to remove them first. It never deletes anything itself. It only reports, and the agent does the cleanup.

```text
Finished git worktrees (clean, already pushed) are still on disk:
  /Users/me/code/app/.claude/worktrees/fix-login
  /Users/me/code/app-wt/feature-search
Remove them before finishing: git worktree remove "<path>" (branches are kept), then git worktree prune.
...
```

## ⚡ Quick start

### Claude Code: plugin (recommended)

```text
/plugin install worktree-cleanup --marketplace konraddzbik/claude-worktree-cleanup
```

On older Claude Code versions, do it in two steps:

```text
/plugin marketplace add konraddzbik/claude-worktree-cleanup
/plugin install worktree-cleanup@worktree-cleanup
```

### Any agent: installer

```sh
curl -fsSL https://raw.githubusercontent.com/konraddzbik/claude-worktree-cleanup/main/install.sh | sh
```

With no arguments, the installer sets the hook up for every agent it finds (`~/.claude`, `~/.codex`, `~/.grok`).
To install for specific agents only, name them:

```sh
curl -fsSL https://raw.githubusercontent.com/konraddzbik/claude-worktree-cleanup/main/install.sh | sh -s -- claude codex
```

Or from a clone:

```sh
git clone https://github.com/konraddzbik/claude-worktree-cleanup && cd claude-worktree-cleanup
sh install.sh            # all agents found
sh install.sh grok       # just one
sh install.sh --uninstall
```

The installer:
- copies the script to `~/.local/share/worktree-cleanup/`,
- merges the Stop hook into each agent's config with `jq`, keeping all your other settings and writing a `.bak` file first,
- is safe to run again, and replaces older installs that lived in `~/.claude/hooks/`.

If `jq` is missing, it prints the snippet for you to paste.

## 🤖 Agent support

| Agent | Where the hook goes | Loop guard | Notes |
|---|---|---|---|
| **Claude Code** | plugin, or `~/.claude/settings.json` | `stop_hook_active` | Exit `2` + stderr feeds the message back to Claude. |
| **Codex CLI** | `~/.codex/hooks.json` | `stop_hook_active` | Run **`/hooks`** once to review and trust the new hook. Codex turns the message into a continuation prompt. |
| **Grok Build** | `~/.grok/hooks/worktree-cleanup.json` | one report per session | Grok also reads Claude Code hook files. If you see the message twice, keep only one of the two. Grok's docs don't yet say how Stop hooks block, so treat Grok support as best effort. |
| **Anything else** | [`examples/AGENTS.md`](examples/AGENTS.md) | none | Add the snippet to your `AGENTS.md` / `CLAUDE.md` so the agent runs `--check` itself. |

Manual configs for each agent are in [`examples/`](examples).

## 🔍 How it decides

```mermaid
flowchart LR
    A([Agent tries to stop]) --> B{Inside a git repo?}
    B -- no --> OK([✅ allow stop])
    B -- yes --> C[For each linked worktree]
    C --> D{Locked or<br/>directory gone?}
    D -- yes --> SKIP[keep]
    D -- no --> E{git status clean?<br/>tracked + untracked}
    E -- no --> SKIP
    E -- yes --> F{HEAD on a<br/>remote branch?}
    F -- no --> SKIP
    F -- yes --> G{Fresh & untouched<br/>&lt; grace period?}
    G -- yes --> SKIP
    G -- no --> FIN[finished]
    FIN --> R([⛔ block stop and list them])
```

A worktree is **finished** only when removing it cannot lose anything:

| Check | Why |
|---|---|
| ✅ Not the main worktree, not `locked` | `git worktree lock` is the explicit "keep this" signal |
| ✅ `git status --porcelain` is empty | No tracked edits and **no untracked files**. Ignored files (`node_modules`, `.venv`) don't count. |
| ✅ `HEAD` is on a remote-tracking ref | The commits are pushed, and the branch itself stays |
| ✅ Not a fresh, untouched worktree | A worktree created a moment ago at `origin/main` isn't finished, it just started |

The agent is told to use plain `git worktree remove` **without `--force`**, so git itself refuses if
anything changed between the check and the removal.

## 🛠️ Manual check

The same script works as a CLI. That's handy in CI, in git aliases, or for agents without hooks:

```sh
sh ~/.local/share/worktree-cleanup/worktree-cleanup-check.sh --check
#   /Users/me/code/app-wt/feature-search
# exit code 1 = something to clean, 0 = all clean
```

## ⚙️ Configuration

All configuration is done with environment variables, set wherever your agent picks up its environment:

| Variable | Default | Effect |
|---|---|---|
| `WORKTREE_CLEANUP_GRACE_MINUTES` | `60` | Untouched worktrees younger than this are left alone. `0` turns the protection off. |
| `WORKTREE_CLEANUP_FETCH` | `0` | `1` runs `git fetch --all --prune` first, so "pushed" is judged against current remote refs. This is slower and needs the network. |
| `WORKTREE_CLEANUP_LANG` | `en` | `pl` switches the messages to Polish 🇵🇱 |
| `WORKTREE_CLEANUP_DISABLE` | `0` | `1` turns the hook off, e.g. for one session |

## 🧪 Development

```sh
sh tests/run.sh        # 20 end-to-end scenarios on throwaway repos
shellcheck hooks/*.sh install.sh tests/run.sh
```

CI runs the tests on Ubuntu (sh + dash) and macOS.

```text
.
├── hooks/
│   ├── worktree-cleanup-check.sh   # the hook: one POSIX sh file
│   └── hooks.json                  # Claude Code plugin hook registration
├── .claude-plugin/                 # plugin + marketplace manifests
├── install.sh                      # Claude / Codex / Grok installer
├── examples/                       # manual configs + AGENTS.md snippet
└── tests/run.sh
```

## ⚠️ Known limitations

- **Only the current repo** is checked, i.e. the one the agent's `cwd` is in.
- **"In use"** (a running dev server, another agent in the same worktree) is judged by the agent, not detected by the hook.
- **Stale remote refs:** "pushed" comes from local remote-tracking refs unless `WORKTREE_CLEANUP_FETCH=1` is set.
- **Squash-merged and deleted branches:** if the remote branch is gone and the squash commit differs, the worktree no longer looks pushed and is kept. That is safe, but you'll need to remove it yourself.
- **Paths containing newlines** are not supported. Spaces are fine.

## 📄 License

[MIT](LICENSE) © Konrad Dzbik
