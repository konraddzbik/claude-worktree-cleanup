<div align="center">

# 🧹 worktree-cleanup

**Your coding agent makes a git worktree for every task and forgets about it.<br>This Stop hook makes it clean up before it says "done".**

[![CI](https://github.com/konraddzbik/claude-worktree-cleanup/actions/workflows/ci.yml/badge.svg)](https://github.com/konraddzbik/claude-worktree-cleanup/actions/workflows/ci.yml)
![POSIX sh](https://img.shields.io/badge/shell-POSIX%20sh-4EAA25?logo=gnubash&logoColor=white)
![Dependencies](https://img.shields.io/badge/dependencies-git%20%2B%20optional%20jq-blue)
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

The same marketplace also has an **optional, separate** plugin, [`disk-hygiene`](#-disk-hygiene-separate-opt-in-plugin),
for Docker and disk-space upkeep. It is only installed if you ask for it.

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

Optional, and separate: `/plugin install disk-hygiene@worktree-cleanup` (see [Disk hygiene](#-disk-hygiene-separate-opt-in-plugin)).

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
sh install.sh                        # all agents found, worktree hook only
sh install.sh grok                   # just one
sh install.sh --with-disk-hygiene    # also the optional disk-hygiene hook (remembered)
sh install.sh --no-disk-hygiene      # remove disk-hygiene again
sh install.sh --uninstall            # everything, including state and logs
sh install.sh --uninstall codex      # one agent; scripts stay for the others
```

Every version that reaches `main` is tagged automatically (`vX.Y.Z`, see `.github/workflows/release.yml`).
To pin a release instead of tracking `main`, use the tag in both places:

```sh
curl -fsSL https://raw.githubusercontent.com/konraddzbik/claude-worktree-cleanup/v1.3.0/install.sh | WORKTREE_CLEANUP_REF=v1.3.0 sh
```

The installer:
- copies the hook scripts to `~/.local/share/worktree-cleanup/`. When piped, it always downloads over HTTPS and never uses files from your current directory. It fetches and validates every script it needs (same version for all) before replacing anything, so a failed download leaves the working install as it was.
- installs disk-hygiene only with `--with-disk-hygiene`, and keeps each agent's choice on later runs. It only ever removes hook entries it installed itself (exact paths), never a look-alike of yours.
- merges the Stop hook into each agent's config with `jq`, keeping all your other settings and writing a `.bak` file first. It writes through symlinked configs (stow, chezmoi), so the link and file mode stay as they were.
- refuses to touch a config that isn't valid JSON, and exits with an error instead.
- is safe to run again, and replaces older installs that lived in `~/.claude/hooks/`.

If `jq` is missing, it prints the snippet for Claude and Codex for you to paste.

## 🤖 Agent support

| Agent | Where the hook goes | Loop guard | Notes |
|---|---|---|---|
| **Claude Code** | plugin, or `~/.claude/settings.json` | `stop_hook_active` | Exit `2` + stderr feeds the message back to Claude. |
| **Codex CLI** | `~/.codex/hooks.json` | `stop_hook_active` | Run **`/hooks`** once to review and trust the new hook. Codex turns the message into a continuation prompt. |
| **Grok Build** | `~/.grok/hooks/worktree-cleanup.json` | one report per session | Grok also reads Claude Code hook files. If you see the message twice, keep only one of the two. Grok's docs don't yet say how Stop hooks block, so treat Grok support as best effort. |
| **Anything else** | [`examples/AGENTS.md`](examples/AGENTS.md) | none | Add the snippet to your `AGENTS.md` / `CLAUDE.md` so the agent runs `--check` itself. |

Manual configs for each agent are in [`examples/`](examples); [`examples/disk-hygiene-hooks.json`](examples/disk-hygiene-hooks.json) adds the optional second hook.
The disk-hygiene warning is a `systemMessage` on stdout with exit `0`: verified in Claude Code; Codex documents
the field, and Grok support is best effort.

## 🔍 How it decides

```mermaid
flowchart LR
    A([Agent tries to stop]) --> B{Inside a git repo?}
    B -- no --> OK([✅ allow stop])
    B -- yes --> C[For each linked worktree]
    C --> D{Locked, gone, or<br/>the agent's own?}
    D -- yes --> SKIP[keep]
    D -- no --> E{git status clean?<br/>tracked + untracked}
    E -- no --> SKIP
    E -- yes --> I{Ignored files all<br/>disposable?}
    I -- no --> SKIP
    I -- yes --> F{HEAD on a<br/>remote branch?}
    F -- no --> SKIP
    F -- yes --> G{Fresh & untouched<br/>&lt; grace period?}
    G -- yes --> SKIP
    G -- no --> FIN[finished]
    FIN --> R([⛔ block stop and list them])
```

A worktree is **finished** only when everything in it is either pushed or regenerable:

| Check | Why |
|---|---|
| ✅ Not the main worktree, not `locked` | `git worktree lock` is the explicit "keep this" signal |
| ✅ Not the worktree the agent is running in | Removing its own working directory would break the session |
| ✅ No tracked edits, **no untracked files** | Checked with `--untracked-files=normal`, so a `status.showUntrackedFiles=no` setting can't hide new files |
| ✅ Every ignored file is **disposable** | `node_modules`, `.venv`, `dist`, `target`, `.next`, `*.log`… may go. An ignored `.env`, local database or `*.local` config keeps the worktree, because `git worktree remove` deletes ignored files without asking |
| ✅ `HEAD` is on a remote-tracking ref | The commits are pushed, and the branch itself stays |
| ✅ Not a fresh, untouched worktree | A worktree created a moment ago at `origin/main` isn't finished, it just started |

The agent is told to use plain `git worktree remove` **without `--force`**, so git refuses if
tracked or untracked content appeared between the check and the removal.

The hook never takes git's `index.lock` (`GIT_OPTIONAL_LOCKS=0`), so it can't collide with
another agent committing in a sibling worktree.

## 💾 Disk hygiene (separate, opt-in plugin)

Agents also fill the disk in ways no worktree check sees: Docker images and build cache, test
databases left in anonymous volumes, re-downloaded toolchains. `disk-hygiene` is a second, independent
Stop hook for that. **It is not installed unless you ask for it:**

```text
/plugin install disk-hygiene@worktree-cleanup        # Claude Code plugin
sh install.sh --with-disk-hygiene                    # installer: Claude Code, Codex, Grok
```

It **never blocks the stop** and returns in milliseconds. On each stop it:

1. warns you (a `systemMessage`, not sent to the agent) when free space drops below `DISK_HYGIENE_WARN_FREE_GB`,
   at most once per `DISK_HYGIENE_WARN_INTERVAL_MINUTES` and never on the extra round after another hook blocked,
2. at most once per `DISK_HYGIENE_INTERVAL_MINUTES`, starts maintenance **in the background** and logs to
   `${XDG_STATE_HOME:-~/.local/state}/disk-hygiene/disk-hygiene.log`.

| Action | Default | What it does | Safety rules |
|---|---|---|---|
| **trim** | **on** | `fstrim` inside the Colima VM | Deletes nothing. It only gives space Docker already freed back to macOS. Without it, the VM disk file only ever grows. |
| **volumes** | off | Removes Docker volumes left behind by tests | Only **anonymous** (64-hex name) **and dangling** (no container, running or stopped) **and** older than `DISK_HYGIENE_VOLUME_MIN_AGE_HOURS` (24). A volume whose creation date can't be parsed is kept. Named volumes are never touched. `docker volume rm` without `-f`. |
| **build-cache** | off | `docker builder prune --filter until=…` | Only unused build cache older than `DISK_HYGIENE_BUILD_CACHE_MIN_AGE_HOURS` (168), on the local daemon's own builder. Images and containers are not touched. |
| **caches** | off | Deletes a fixed allow-list of download caches | Only VS Code's update payload (`ShipIt`) and Arduino's `staging` downloads. Each one only when nothing in it changed for `DISK_HYGIENE_CACHE_MIN_AGE_HOURS` (24) and its owner is **known** not to be running (if `pgrep` is missing or fails, the cache is kept). Symlinks are not followed. |

**Local Docker only.** Docker actions run only against a local daemon (a `unix://` socket from
`DOCKER_HOST` or the current context). A session whose environment points at a server (`ssh://`,
`tcp://`, a remote context) is skipped, and the endpoint is pinned for the whole run and logged.

Not touched, ever: remote Docker hosts, models (Ollama, LM Studio, MLX, Hugging Face), images,
containers, named volumes, your files.

See what it would do right now, without changing anything:

```console
$ DISK_HYGIENE_VOLUMES=1 DISK_HYGIENE_CACHES=1 sh ~/.local/share/worktree-cleanup/disk-hygiene.sh --dry-run
2026-12-10 13:48:24 start (free: 29 GB, dry-run: 1)
2026-12-10 13:48:25 would trim the Colima VM disk (non-destructive)
2026-12-10 13:48:25 volumes: docker endpoint unix:///Users/me/.colima/default/docker.sock
2026-12-10 13:48:26 would remove volume 1d43ada9376e… (created 2026-12-09T10:35:12+01:00)
...
2026-12-10 13:48:28 caches: ~/Library/Arduino15/staging changed in the last 24h, kept
2026-12-10 13:48:28 done (free: 29 -> 29 GB)
```

`--now` runs the same maintenance in the foreground, for real (skipped if a run is in progress).

| Variable | Default | Effect |
|---|---|---|
| `DISK_HYGIENE_WARN_FREE_GB` | `20` | Warn below this many free GB. `0` turns the warning off. |
| `DISK_HYGIENE_WARN_INTERVAL_MINUTES` | `60` | Minimum time between two warnings. `0` warns on every stop. |
| `DISK_HYGIENE_INTERVAL_MINUTES` | `60` | Minimum time between background runs, shared by all agents and sessions |
| `DISK_HYGIENE_TRIM` | `1` | `0` turns the Colima trim off |
| `DISK_HYGIENE_VOLUMES` | `0` | `1` removes old anonymous dangling volumes |
| `DISK_HYGIENE_VOLUME_MIN_AGE_HOURS` | `24` | Minimum volume age before removal (whole hours, up to 6 digits) |
| `DISK_HYGIENE_BUILD_CACHE` | `0` | `1` prunes old unused build cache |
| `DISK_HYGIENE_BUILD_CACHE_MIN_AGE_HOURS` | `168` | Minimum build cache age |
| `DISK_HYGIENE_CACHES` | `0` | `1` deletes the allow-listed download caches |
| `DISK_HYGIENE_CACHE_MIN_AGE_HOURS` | `24` | A cache changed more recently than this is kept |
| `DISK_HYGIENE_DRY_RUN` | `0` | Anything but `0`/empty (`1`, `true`, `yes`…) makes runs only log what they would do |
| `DISK_HYGIENE_TIMEOUT_SECONDS` | `120` | Limit for each docker/colima call (`fstrim` gets 5×, status checks at most 20 s) |
| `DISK_HYGIENE_LANG` | `en` | `pl` for Polish (falls back to `WORKTREE_CLEANUP_LANG`) |
| `DISK_HYGIENE_DISABLE` | `0` | `1` turns the hook off |

Invalid numbers fall back to the default; flags that enable deletion are on only for exactly `1`, and
the dry-run flag is on for anything else than `0`, so a typo never deletes more.

In Claude Code, set these in the `env` block of `~/.claude/settings.json`, e.g.
`"env": {"DISK_HYGIENE_VOLUMES": "1", "DISK_HYGIENE_CACHES": "1"}`.

Only one maintenance run happens at a time: the lock in the state dir records the owner's pid, is
taken over only when that process is gone, and only the owner releases it. Every docker/colima call
has a timeout, so a wedged VM can't hold the lock forever. The state dir is private and not trusted
if it is a symlink.

## 🛠️ Manual check

The same script works as a CLI. That's handy in CI, in git aliases, or for agents without hooks:

```console
$ sh ~/.local/share/worktree-cleanup/worktree-cleanup-check.sh --check
Finished (safe to remove):
  /Users/me/code/app-wt/feature-search
Kept:
  /Users/me/code/app-wt/payments  (ignored files that may matter: .env)
  /Users/me/code/app-wt/spike  (HEAD not pushed)
```

The exit code is `1` when something is finished, `0` when there's nothing to clean.

## ⚙️ Configuration

All configuration is done with environment variables, set wherever your agent picks up its environment:

| Variable | Default | Effect |
|---|---|---|
| `WORKTREE_CLEANUP_GRACE_MINUTES` | `60` | Untouched worktrees younger than this are left alone. `0` turns the protection off. |
| `WORKTREE_CLEANUP_FETCH` | `0` | `1` runs `git fetch --all --prune` first, so "pushed" is judged against current remote refs. This is slower and needs the network. |
| `WORKTREE_CLEANUP_LANG` | `en` | `pl` switches the messages to Polish 🇵🇱 |
| `WORKTREE_CLEANUP_DISPOSABLE` | *built-in list* | Space-separated names or globs of ignored entries that may be deleted, e.g. `"node_modules dist *.log"`. Replaces the default list. |
| `WORKTREE_CLEANUP_DISABLE` | `0` | `1` turns the hook off, e.g. for one session |
| `WORKTREE_CLEANUP_JQ` | `1` | `0` parses the hook input with `sed` even if `jq` is installed |

The hook reports an unchanged list only once per session, so an agent that deliberately kept a
worktree isn't nagged on every turn. That state lives in
`${XDG_STATE_HOME:-~/.local/state}/worktree-cleanup` (private, cleaned after 7 days), never in a
shared `/tmp`.

## 🧪 Development

```sh
sh tests/run.sh           # worktree hook: end-to-end scenarios on throwaway repos
sh tests/disk-hygiene.sh  # disk-hygiene: fake docker/colima/pgrep in a throwaway $HOME
sh tests/install.sh       # installer: opt-in, merge, symlinks, all-or-nothing, uninstall (needs jq)
sh scripts/check-versions.sh   # both hooks and both plugin.json files share one version
shellcheck hooks/*.sh plugins/*/hooks/*.sh install.sh tests/*.sh scripts/*.sh
```

CI runs everything on Ubuntu (sh + dash) and macOS, with read-only permissions and SHA-pinned actions.
`DH_HOOK=/path/to/copy sh tests/disk-hygiene.sh` runs the disk-hygiene suite against a modified copy,
which is how the date, endpoint and fail-safe tests were checked against deliberate mutations.

```text
.
├── hooks/
│   ├── worktree-cleanup-check.sh   # the worktree hook: one POSIX sh file
│   └── hooks.json                  # worktree-cleanup plugin: hook registration
├── plugins/disk-hygiene/           # the separate, opt-in disk-hygiene plugin
│   ├── .claude-plugin/plugin.json
│   └── hooks/                      # disk-hygiene.sh + hooks.json
├── .claude-plugin/                 # worktree-cleanup plugin + marketplace (lists both)
├── install.sh                      # Claude / Codex / Grok installer
├── examples/                       # manual configs + AGENTS.md snippet
├── scripts/check-versions.sh       # one version across hooks and plugins (CI, release)
└── tests/                          # run.sh, disk-hygiene.sh, install.sh
```

## ⚠️ Known limitations

- **Only the current repo** is checked, i.e. the one the agent's `cwd` is in.
- **"In use"** (a running dev server, another agent in the same worktree) is judged by the agent, not detected by the hook.
- **Stale remote refs:** "pushed" comes from local remote-tracking refs unless `WORKTREE_CLEANUP_FETCH=1` is set.
- **Squash-merged and deleted branches:** if the remote branch is gone and the squash commit differs, the worktree no longer looks pushed and is kept. That is safe, but you'll need to remove it yourself.
- **Disposable is judged by name:** an ignored directory called `build/` or `dist/` is treated as regenerable. If yours holds something precious, set `WORKTREE_CLEANUP_DISPOSABLE`.
- **Paths containing newlines** are not supported. Spaces are fine.
- **Disk hygiene trims Colima only.** Docker Desktop reclaims space on its own; plain Lima, OrbStack
  and Podman machines are not handled yet. The cache allow-list is short on purpose.

## 📄 License

[MIT](LICENSE) © Konrad Dzbik
