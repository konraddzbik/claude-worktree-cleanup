#!/bin/sh
# Install the worktree-cleanup Stop hooks (worktree cleanup + disk hygiene) for Claude Code,
# Codex CLI and/or Grok Build. Run `sh install.sh --help` for usage.
set -eu

REF=${WORKTREE_CLEANUP_REF:-main}
REPO_RAW=${WORKTREE_CLEANUP_RAW:-https://raw.githubusercontent.com/konraddzbik/claude-worktree-cleanup/$REF}
DEST_DIR=${XDG_DATA_HOME:-$HOME/.local/share}/worktree-cleanup
DEST=$DEST_DIR/worktree-cleanup-check.sh
CMD="sh \"$DEST\""
TIMEOUT=30
DH_DEST=$DEST_DIR/disk-hygiene.sh
DH_CMD="sh \"$DH_DEST\""
DH_TIMEOUT=10

usage() {
  cat <<'EOF'
Install the worktree-cleanup Stop hooks for Claude Code, Codex CLI and/or Grok Build:
worktree-cleanup-check (finished git worktrees) and disk-hygiene (low-space warning,
Docker trim, opt-in safe cleanup).

  sh install.sh                      every agent found on this machine
  sh install.sh --no-disk-hygiene    only the worktree hook (removes disk-hygiene if installed)
  sh install.sh claude codex         only these (claude, codex, grok)
  sh install.sh --uninstall          remove it from every agent, and the script
  sh install.sh --uninstall grok     remove it from these agents only

Piped:  curl -fsSL https://raw.githubusercontent.com/konraddzbik/claude-worktree-cleanup/main/install.sh | sh -s -- claude

Environment:
  WORKTREE_CLEANUP_REF=v1.2.0   git tag/branch to download the hook from when piped (default: main)
EOF
}

say()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '\033[33m !\033[0m  %s\n' "$*" >&2; }
die()  { printf '\033[31m x\033[0m  %s\n' "$*" >&2; exit 1; }

uninstall=0
disk_hygiene=1
agents=""
for a in "$@"; do
  case "$a" in
    claude|codex|grok) agents="$agents $a" ;;
    --uninstall) uninstall=1 ;;
    --no-disk-hygiene) disk_hygiene=0 ;;
    -h|--help) usage; exit 0 ;;
    *) warn "unknown argument: $a"; usage >&2; exit 64 ;;
  esac
done
named_agents=$agents

if [ -z "$agents" ]; then
  { [ -d "$HOME/.claude" ] || command -v claude >/dev/null 2>&1; } && agents="$agents claude"
  { [ -d "${CODEX_HOME:-$HOME/.codex}" ] || command -v codex >/dev/null 2>&1; } && agents="$agents codex"
  { [ -d "$HOME/.grok" ] || command -v grok >/dev/null 2>&1; } && agents="$agents grok"
  [ -n "$agents" ] || [ "$uninstall" = 1 ] ||
    die "no Claude Code, Codex or Grok found; name one: sh install.sh claude|codex|grok"
fi

have_jq() { command -v jq >/dev/null 2>&1; }

# write_through TMP FILE: replace FILE's contents with TMP's. Writes through a symlink
# (dotfiles managers) and keeps FILE's mode, unlike mv.
write_through() {
  cat "$1" >"$2" || { rm -f "$1"; die "could not write $2 (backup: $2.bak)"; }
  rm -f "$1"
}

# json_merge FILE: drop any earlier worktree-cleanup / disk-hygiene Stop hook from FILE, then
# (unless uninstalling) add ours. Keeps every other setting. Fails, leaving FILE untouched, if FILE
# is not valid JSON.
json_merge() {
  file=$1
  if [ ! -e "$file" ]; then
    [ "$uninstall" = 1 ] && { note "$file not found, nothing to do"; return 0; }
    mkdir -p "$(dirname "$file")"
    echo '{}' >"$file"
  fi
  tmp=$(mktemp "${TMPDIR:-/tmp}/worktree-cleanup.XXXXXX")
  if ! jq --argjson ours "$(our_hooks)" --argjson add "$((1 - uninstall))" '
    .hooks = (.hooks // {})
    | .hooks.Stop = ([(.hooks.Stop // [])[]
        | .hooks = [(.hooks // [])[] | select((.command // "")
            | (contains("worktree-cleanup-check") or contains("disk-hygiene")) | not)]
        | select((.hooks | length) > 0)]
      + (if $add == 1 then [{hooks: $ours}] else [] end))
    | if (.hooks.Stop | length) == 0 then del(.hooks.Stop) else . end
    | if (.hooks | length) == 0 then del(.hooks) else . end
  ' "$file" >"$tmp"; then
    rm -f "$tmp"
    die "$file is not valid JSON; left it unchanged. Fix it and run the installer again."
  fi
  if cmp -s "$tmp" "$file"; then
    rm -f "$tmp"; note "$file already up to date"; return 0
  fi
  cp -p "$file" "$file.bak"
  write_through "$tmp" "$file"
  note "updated $file (backup: $file.bak)"
}

# hook_entry CMD TIMEOUT: one JSON hook object, CMD JSON-escaped without jq.
hook_entry() {
  esc=$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')
  printf '{ "type": "command", "command": "%s", "timeout": %s }' "$esc" "$2"
}

# our_hooks: JSON array of the hooks we install.
our_hooks() {
  printf '[ %s' "$(hook_entry "$CMD" "$TIMEOUT")"
  [ "$disk_hygiene" = 1 ] && printf ', %s' "$(hook_entry "$DH_CMD" "$DH_TIMEOUT")"
  printf ' ]'
}

# hook_json: the full Stop hook config.
hook_json() {
  printf '{\n  "hooks": {\n    "Stop": [\n      { "hooks": %s }\n    ]\n  }\n}\n' "$(our_hooks)"
}

# local_source NAME: the hook next to this installer, only when it runs from a file. Piped
# (curl | sh), $0 is the shell and the current directory may be any repo, so always download.
local_source() {
  case $0 in
    install.sh|*/install.sh) ;;
    *) return 1 ;;
  esac
  [ -f "$0" ] || return 1
  src="$(cd "$(dirname "$0")" && pwd)/hooks/$1"
  [ -f "$src" ] && printf '%s' "$src"
}

install_one() { # NAME DEST
  tmp="$2.tmp.$$"
  if src=$(local_source "$1"); then
    cp "$src" "$tmp"
  else
    curl -fsSL --proto '=https' --tlsv1.2 "$REPO_RAW/hooks/$1" -o "$tmp" ||
      { rm -f "$tmp"; die "download failed: $REPO_RAW/hooks/$1"; }
  fi
  # Never replace a working install with a truncated or wrong file.
  if ! sh -n "$tmp" 2>/dev/null || ! version=$(sh "$tmp" --version 2>/dev/null) || [ -z "$version" ]; then
    rm -f "$tmp"; die "$1 failed validation; existing install left unchanged"
  fi
  chmod 755 "$tmp"
  mv -f "$tmp" "$2"
  say "hook script: $2 (v$version)"
}

install_script() {
  mkdir -p "$DEST_DIR"
  install_one worktree-cleanup-check.sh "$DEST"
  if [ "$disk_hygiene" = 1 ]; then
    install_one disk-hygiene.sh "$DH_DEST"
  elif [ -f "$DH_DEST" ]; then
    rm -f "$DH_DEST"; note "removed $DH_DEST (--no-disk-hygiene)"
  fi
}

configure_json_agent() { # NAME FILE
  if have_jq; then
    json_merge "$2"
  elif [ "$uninstall" = 1 ]; then
    warn "jq not found: remove the worktree-cleanup and disk-hygiene Stop hooks from $2 by hand"; return 1
  else
    warn "jq not found: add this to $2 by hand:"; hook_json; return 1
  fi
}

do_claude() {
  say "Claude Code"
  configure_json_agent claude "$HOME/.claude/settings.json" || return 0
  # Older installs put the script here; settings.json no longer points to it.
  legacy=$HOME/.claude/hooks/worktree-cleanup-check.sh
  if [ -f "$legacy" ]; then rm -f "$legacy"; note "removed old $legacy"; fi
}

do_codex() {
  say "Codex CLI"
  configure_json_agent codex "${CODEX_HOME:-$HOME/.codex}/hooks.json" || return 0
  [ "$uninstall" = 1 ] || note "then run /hooks in Codex once to review and trust it"
}

do_grok() {
  file=$HOME/.grok/hooks/worktree-cleanup.json
  say "Grok Build"
  if [ "$uninstall" = 1 ]; then
    rm -f "$file"; note "removed $file"; return 0
  fi
  mkdir -p "$(dirname "$file")"
  hook_json >"$file"
  note "wrote $file"
  note "Grok also reads Claude Code hooks; if it reports twice, keep only one of the two"
}

[ "$uninstall" = 1 ] || install_script
for a in $agents; do "do_$a"; done

if [ "$uninstall" = 1 ]; then
  # Other agents may still run the script: only remove it on a full uninstall.
  if [ -z "$named_agents" ]; then
    rm -rf "$DEST_DIR"
    say "uninstalled"
  else
    say "uninstalled from:$named_agents (script kept for the other agents; run --uninstall with no agent to remove it)"
  fi
else
  say "done. Try it: cd <some repo> && sh \"$DEST\" --check"
fi
