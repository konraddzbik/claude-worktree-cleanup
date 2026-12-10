#!/bin/sh
# Install the worktree-cleanup Stop hook, and optionally the disk-hygiene hook, for Claude Code,
# Codex CLI and/or Grok Build. Run `sh install.sh --help` for usage.
set -eu

REF=${WORKTREE_CLEANUP_REF:-main}
REPO_RAW=${WORKTREE_CLEANUP_RAW:-https://raw.githubusercontent.com/konraddzbik/claude-worktree-cleanup/$REF}
DEST_DIR=${XDG_DATA_HOME:-$HOME/.local/share}/worktree-cleanup
STATE_HOME=${XDG_STATE_HOME:-$HOME/.local/state}
DEST=$DEST_DIR/worktree-cleanup-check.sh
CMD="sh \"$DEST\""
TIMEOUT=30
DH_DEST=$DEST_DIR/disk-hygiene.sh
DH_CMD="sh \"$DH_DEST\""
DH_TIMEOUT=10
# Paths in this repository (local checkout or download).
WT_SRC=hooks/worktree-cleanup-check.sh
DH_SRC=plugins/disk-hygiene/hooks/disk-hygiene.sh

usage() {
  cat <<'EOF'
Install the worktree-cleanup Stop hook for Claude Code, Codex CLI and/or Grok Build, and,
only if you ask for it, the disk-hygiene hook (low-space warning, Colima trim, opt-in cleanup).

  sh install.sh                          every agent found on this machine
  sh install.sh claude codex             only these (claude, codex, grok)
  sh install.sh --with-disk-hygiene      also add disk-hygiene (kept on later runs)
  sh install.sh --no-disk-hygiene        remove disk-hygiene, keep the worktree hook
  sh install.sh --uninstall              remove everything from every agent
  sh install.sh --uninstall grok         remove both hooks from these agents only

Without --with/--no-disk-hygiene, each agent keeps whatever it has now.

Piped:  curl -fsSL https://raw.githubusercontent.com/konraddzbik/claude-worktree-cleanup/main/install.sh | sh -s -- claude

Environment:
  WORKTREE_CLEANUP_REF=v1.3.0   git tag/branch to download the hooks from when piped (default: main)
EOF
}

say()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '\033[33m !\033[0m  %s\n' "$*" >&2; }
die()  { printf '\033[31m x\033[0m  %s\n' "$*" >&2; exit 1; }

uninstall=0
dh_flag="" # 1: add disk-hygiene, 0: remove it, empty: keep each agent's current choice
agents=""
for a in "$@"; do
  case "$a" in
    claude|codex|grok) agents="$agents $a" ;;
    --uninstall) uninstall=1 ;;
    --with-disk-hygiene) dh_flag=1 ;;
    --no-disk-hygiene) dh_flag=0 ;;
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

config_file() { # AGENT
  case "$1" in
    claude) echo "$HOME/.claude/settings.json" ;;
    codex) echo "${CODEX_HOME:-$HOME/.codex}/hooks.json" ;;
    grok) echo "$HOME/.grok/hooks/worktree-cleanup.json" ;;
  esac
}

# The jq test for "this hook entry is ours". Exact commands, plus earlier installs of ours under
# another data dir. Never a loose substring: a user's own `disk-hygiene-report` stays.
# shellcheck disable=SC2016 # $cmd and $dhcmd are jq variables
JQ_OURS='def ours($cmd; $dhcmd):
  (.command // "") as $c
  | $c == $cmd or $c == $dhcmd
    or ($c | test("worktree-cleanup-check\\.sh\"?$"))
    or ($c | test("/worktree-cleanup/disk-hygiene\\.sh\"?$"));
def is_dh($dhcmd): (.command // "") as $c
  | $c == $dhcmd or ($c | test("/worktree-cleanup/disk-hygiene\\.sh\"?$"));'

# has_dh FILE: FILE currently runs our disk-hygiene hook.
has_dh() {
  [ -f "$1" ] || return 1
  if have_jq; then
    jq -e --arg dhcmd "$DH_CMD" "$JQ_OURS"' [.hooks.Stop[]?.hooks[]? | select(is_dh($dhcmd))] | length > 0' \
      "$1" >/dev/null 2>&1
  else
    grep -qF "worktree-cleanup/disk-hygiene.sh" "$1"
  fi
}

# want_dh AGENT: should this agent end up with disk-hygiene?
want_dh() {
  if [ "$uninstall" = 1 ]; then echo 0
  elif [ -n "$dh_flag" ]; then echo "$dh_flag"
  elif has_dh "$(config_file "$1")"; then echo 1
  else echo 0
  fi
}

# our_hooks WANT_DH: JSON array of the hooks we install, built with jq so any path is escaped.
our_hooks() {
  jq -n --arg cmd "$CMD" --argjson t "$TIMEOUT" --arg dhcmd "$DH_CMD" --argjson dt "$DH_TIMEOUT" \
    --argjson dh "$1" \
    '[{type: "command", command: $cmd, timeout: $t}]
     + (if $dh == 1 then [{type: "command", command: $dhcmd, timeout: $dt}] else [] end)'
}

# json_escape STRING: a JSON string body without jq. Keep in sync with the systemMessage
# escaping in disk-hygiene.sh.
json_escape() { printf '%s' "$1" | tr '\t\r\n' '   ' | sed 's/\\/\\\\/g; s/"/\\"/g'; }

# hook_json WANT_DH: the full Stop hook config for one agent.
hook_json() {
  if have_jq; then
    our_hooks "$1" | jq '{hooks: {Stop: [{hooks: .}]}}'
  else
    entries=$(printf '{ "type": "command", "command": "%s", "timeout": %s }' "$(json_escape "$CMD")" "$TIMEOUT")
    if [ "$1" = 1 ]; then
      entries="$entries, $(printf '{ "type": "command", "command": "%s", "timeout": %s }' "$(json_escape "$DH_CMD")" "$DH_TIMEOUT")"
    fi
    printf '{\n  "hooks": {\n    "Stop": [\n      { "hooks": [ %s ] }\n    ]\n  }\n}\n' "$entries"
  fi
}

# write_through TMP FILE: replace FILE's contents with TMP's. Writes through a symlink
# (dotfiles managers) and keeps FILE's mode, unlike mv.
write_through() {
  cat "$1" >"$2" || { rm -f "$1"; die "could not write $2 (backup: $2.bak)"; }
  rm -f "$1"
}

# json_merge FILE WANT_DH: drop our earlier Stop hooks from FILE, then (unless uninstalling)
# add ours. Keeps every other setting. Fails, leaving FILE untouched, if FILE is not valid JSON.
json_merge() {
  file=$1
  if [ ! -e "$file" ]; then
    [ "$uninstall" = 1 ] && { note "$file not found, nothing to do"; return 0; }
    mkdir -p "$(dirname "$file")"
    echo '{}' >"$file"
  fi
  tmp=$(mktemp "${TMPDIR:-/tmp}/worktree-cleanup.XXXXXX")
  if ! jq --argjson ours "$(our_hooks "$2")" --argjson add "$((1 - uninstall))" \
       --arg cmd "$CMD" --arg dhcmd "$DH_CMD" "$JQ_OURS"'
    .hooks = (.hooks // {})
    | .hooks.Stop = ([(.hooks.Stop // [])[]
        | .hooks = [(.hooks // [])[] | select(ours($cmd; $dhcmd) | not)]
        | select((.hooks | length) > 0)]
      + (if $add == 1 then [{hooks: $ours}] else [] end))
    | if (.hooks.Stop | length) == 0 then del(.hooks.Stop) else . end
    | if (.hooks | length) == 0 then del(.hooks) else . end
  ' "$file" >"$tmp" 2>/dev/null; then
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

# local_source PATH: the file at PATH next to this installer, only when it runs from a file.
# Piped (curl | sh), $0 is the shell and the current directory may be any repo: always download.
local_source() {
  case $0 in
    install.sh|*/install.sh) ;;
    *) return 1 ;;
  esac
  [ -f "$0" ] || return 1
  src="$(cd "$(dirname "$0")" && pwd)/$1"
  [ -f "$src" ] && printf '%s' "$src"
}

# stage SRC_PATH TMP: fetch one hook into TMP and validate it; prints its version.
stage() {
  if src=$(local_source "$1"); then
    cp "$src" "$2"
  else
    curl -fsSL --proto '=https' --tlsv1.2 "$REPO_RAW/$1" -o "$2" 2>/dev/null ||
      { rm -f "$2"; return 1; }
  fi
  sh -n "$2" 2>/dev/null && v=$(sh "$2" --version 2>/dev/null) && [ -n "$v" ] || { rm -f "$2"; return 1; }
  chmod 755 "$2"
  printf '%s' "$v"
}

# install_scripts NEED_DH: stage every script we need, check they validate and share one
# version, and only then move them into place. A failure leaves the existing install untouched.
install_scripts() {
  mkdir -p "$DEST_DIR"
  wt_tmp="$DEST.tmp.$$"; dh_tmp="$DH_DEST.tmp.$$"
  wt_v=$(stage "$WT_SRC" "$wt_tmp") ||
    die "could not fetch or validate $WT_SRC from ${REPO_RAW}; existing install left unchanged"
  if [ "$1" = 1 ]; then
    if ! dh_v=$(stage "$DH_SRC" "$dh_tmp"); then
      rm -f "$wt_tmp"; die "could not fetch or validate $DH_SRC from ${REPO_RAW}; existing install left unchanged"
    fi
    if [ "$wt_v" != "$dh_v" ]; then
      rm -f "$wt_tmp" "$dh_tmp"; die "version mismatch ($WT_SRC $wt_v, $DH_SRC $dh_v); existing install left unchanged"
    fi
    mv -f "$dh_tmp" "$DH_DEST"
    say "hook script: $DH_DEST (v$dh_v)"
  fi
  mv -f "$wt_tmp" "$DEST"
  say "hook script: $DEST (v$wt_v)"
}

configure() { # AGENT WANT_DH
  file=$(config_file "$1")
  case "$1" in
    claude) say "Claude Code" ;;
    codex) say "Codex CLI" ;;
    grok) say "Grok Build" ;;
  esac
  if [ "$1" = grok ]; then
    if [ "$uninstall" = 1 ]; then rm -f "$file"; note "removed $file"; return 0; fi
    mkdir -p "$(dirname "$file")"
    hook_json "$2" >"$file"
    note "wrote $file"
    note "Grok also reads Claude Code hooks; if it reports twice, keep only one of the two"
  elif have_jq; then
    json_merge "$file" "$2"
    if [ "$1" = claude ]; then
      # Older installs put the script here; settings.json no longer points to it.
      legacy=$HOME/.claude/hooks/worktree-cleanup-check.sh
      if [ -f "$legacy" ]; then rm -f "$legacy"; note "removed old $legacy"; fi
    fi
    [ "$1" != codex ] || [ "$uninstall" = 1 ] || note "then run /hooks in Codex once to review and trust it"
  elif [ "$uninstall" = 1 ]; then
    warn "jq not found: remove the worktree-cleanup and disk-hygiene Stop hooks from $file by hand"
  else
    warn "jq not found: add this to $file by hand:"; hook_json "$2"
  fi
  if [ "$uninstall" = 0 ]; then
    if [ "$2" = 1 ]; then note "disk-hygiene: on"; else note "disk-hygiene: off (add it with --with-disk-hygiene)"; fi
  fi
}

# Decide per agent first, so the scripts can be staged before any config points at them.
plan=""
need_dh=0
for a in $agents; do
  w=$(want_dh "$a")
  plan="$plan $a:$w"
  [ "$w" = 1 ] && need_dh=1
done

[ "$uninstall" = 1 ] || install_scripts "$need_dh"
for p in $plan; do configure "${p%%:*}" "${p#*:}"; done

if [ "$uninstall" = 1 ] && [ -z "$named_agents" ]; then
  rm -rf "$DEST_DIR" "$STATE_HOME/worktree-cleanup" "$STATE_HOME/disk-hygiene"
  say "uninstalled (scripts, state and logs removed)"
  exit 0
fi

# Remove the disk-hygiene script only when no agent config still runs it.
if [ -f "$DH_DEST" ]; then
  in_use=0
  for a in claude codex grok; do has_dh "$(config_file "$a")" && in_use=1; done
  if [ "$in_use" = 0 ]; then
    rm -f "$DH_DEST"; note "removed $DH_DEST (no agent uses it)"
  fi
fi

if [ "$uninstall" = 1 ]; then
  say "uninstalled from:$named_agents (scripts kept for the other agents; run --uninstall with no agent to remove them)"
else
  say "done. Try it: cd <some repo> && sh \"$DEST\" --check"
fi
