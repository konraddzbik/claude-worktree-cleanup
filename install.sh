#!/bin/sh
# Install the worktree-cleanup Stop hook for Claude Code, Codex CLI and/or Grok Build.
#
#   sh install.sh                 # every agent found on this machine
#   sh install.sh claude codex    # only these
#   sh install.sh --uninstall     # remove it from every agent
#
# Works from a clone or piped from curl:
#   curl -fsSL https://raw.githubusercontent.com/konraddzbik/claude-worktree-cleanup/main/install.sh | sh -s -- claude
set -eu

REPO_RAW=${WORKTREE_CLEANUP_RAW:-https://raw.githubusercontent.com/konraddzbik/claude-worktree-cleanup/main}
DEST_DIR=${XDG_DATA_HOME:-$HOME/.local/share}/worktree-cleanup
DEST=$DEST_DIR/worktree-cleanup-check.sh
CMD="sh \"$DEST\""
TIMEOUT=30

say()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '\033[33m !\033[0m  %s\n' "$*" >&2; }

uninstall=0
agents=""
for a in "$@"; do
  case "$a" in
    claude|codex|grok) agents="$agents $a" ;;
    --uninstall) uninstall=1 ;;
    -h|--help) sed -n '2,10{s/^# \{0,1\}//;p;}' "$0" 2>/dev/null || true; exit 0 ;;
    *) warn "unknown argument: $a"; exit 64 ;;
  esac
done

if [ -z "$agents" ]; then
  { [ -d "$HOME/.claude" ] || command -v claude >/dev/null 2>&1; } && agents="$agents claude"
  { [ -d "${CODEX_HOME:-$HOME/.codex}" ] || command -v codex >/dev/null 2>&1; } && agents="$agents codex"
  { [ -d "$HOME/.grok" ] || command -v grok >/dev/null 2>&1; } && agents="$agents grok"
  if [ -z "$agents" ]; then
    warn "no Claude Code, Codex or Grok found; pass one explicitly: sh install.sh claude|codex|grok"
    exit 1
  fi
fi

have_jq() { command -v jq >/dev/null 2>&1; }

# json_merge FILE: drop any earlier worktree-cleanup Stop hook from FILE, then (unless
# uninstalling) add ours. Keeps every other setting. Needs jq.
json_merge() {
  file=$1
  mkdir -p "$(dirname "$file")"
  [ -s "$file" ] || echo '{}' >"$file"
  cp "$file" "$file.bak"
  tmp=$(mktemp)
  jq --arg cmd "$CMD" --argjson t "$TIMEOUT" --argjson add "$((1 - uninstall))" '
    .hooks = (.hooks // {})
    | .hooks.Stop = ([(.hooks.Stop // [])[]
        | .hooks = [(.hooks // [])[] | select((.command // "") | contains("worktree-cleanup-check") | not)]
        | select((.hooks | length) > 0)]
      + (if $add == 1 then [{hooks: [{type: "command", command: $cmd, timeout: $t}]}] else [] end))
    | if (.hooks.Stop | length) == 0 then del(.hooks.Stop) else . end
    | if (.hooks | length) == 0 then del(.hooks) else . end
  ' "$file" >"$tmp" && mv "$tmp" "$file"
  note "updated $file (backup: $file.bak)"
}

snippet() {
  cat <<EOF
{
  "hooks": {
    "Stop": [
      { "hooks": [ { "type": "command", "command": "sh \\"$DEST\\"", "timeout": $TIMEOUT } ] }
    ]
  }
}
EOF
}

install_script() {
  mkdir -p "$DEST_DIR"
  here=$(cd "$(dirname "$0")" 2>/dev/null && pwd || true)
  if [ -n "$here" ] && [ -f "$here/hooks/worktree-cleanup-check.sh" ]; then
    cp "$here/hooks/worktree-cleanup-check.sh" "$DEST"
  else
    curl -fsSL "$REPO_RAW/hooks/worktree-cleanup-check.sh" -o "$DEST"
  fi
  chmod +x "$DEST"
  say "hook script: $DEST (v$(sh "$DEST" --version))"
}

do_claude() {
  file=$HOME/.claude/settings.json
  say "Claude Code"
  if have_jq; then json_merge "$file"
  elif [ "$uninstall" = 1 ]; then warn "jq not found: remove the worktree-cleanup Stop hook from $file by hand"
  else warn "jq not found: add this to $file by hand:"; snippet
  fi
  # older installs put the script here
  [ -f "$HOME/.claude/hooks/worktree-cleanup-check.sh" ] && rm -f "$HOME/.claude/hooks/worktree-cleanup-check.sh" && note "removed old ~/.claude/hooks/worktree-cleanup-check.sh"
  return 0
}

do_codex() {
  file=${CODEX_HOME:-$HOME/.codex}/hooks.json
  say "Codex CLI"
  if have_jq; then json_merge "$file"
  elif [ "$uninstall" = 1 ]; then warn "jq not found: remove the worktree-cleanup Stop hook from $file by hand"
  else warn "jq not found: add this to $file by hand:"; snippet
  fi
  [ "$uninstall" = 1 ] || note "then run /hooks in Codex once to review and trust it"
}

do_grok() {
  file=$HOME/.grok/hooks/worktree-cleanup.json
  say "Grok Build"
  if [ "$uninstall" = 1 ]; then rm -f "$file"; note "removed $file"; return 0; fi
  mkdir -p "$(dirname "$file")"
  snippet >"$file"
  note "wrote $file"
  note "Grok also reads Claude Code hooks; if it reports twice, keep only one of the two"
}

[ "$uninstall" = 1 ] || install_script
for a in $agents; do "do_$a"; done
if [ "$uninstall" = 1 ]; then
  rm -rf "$DEST_DIR"
  say "uninstalled"
else
  say "done. Try it: cd <some repo> && sh \"$DEST\" --check"
fi
