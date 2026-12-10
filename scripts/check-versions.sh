#!/bin/sh
# Every hook script and every plugin manifest must carry the same version; prints it.
# Used by CI and by the release workflow. Needs jq.
set -eu
cd "$(dirname "$0")/.."
v=$(sh hooks/worktree-cleanup-check.sh --version)
for x in "$(sh plugins/disk-hygiene/hooks/disk-hygiene.sh --version)" \
         "$(jq -r .version .claude-plugin/plugin.json)" \
         "$(jq -r .version plugins/disk-hygiene/.claude-plugin/plugin.json)"; do
  [ "$x" = "$v" ] || { echo "version mismatch: $v vs $x" >&2; exit 1; }
done
echo "$v"
