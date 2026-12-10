#!/bin/sh
# Stop hook: nie kończ tury, dopóki w repo wiszą „skończone” worktree —
# bez zmian w śledzonych plikach i z HEAD już na zdalnej gałęzi (nic się nie straci, gałąź zostaje).
input=$(cat)
# druga runda po zablokowaniu — nie zapętlaj
printf '%s' "$input" | grep -q '"stop_hook_active":[[:space:]]*true' && exit 0
git rev-parse --git-dir >/dev/null 2>&1 || exit 0
main=$(git worktree list --porcelain | awk '/^worktree /{print substr($0,10); exit}')
finished=""
for wt in $(git worktree list --porcelain | awk '/^worktree /{print substr($0,10)}'); do
  [ "$wt" = "$main" ] && continue
  [ -d "$wt" ] || continue
  [ -n "$(git -C "$wt" status --porcelain --untracked-files=no 2>/dev/null)" ] && continue
  head=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || continue
  [ -n "$(git -C "$wt" branch -r --contains "$head" 2>/dev/null)" ] || continue
  finished="$finished  $wt\n"
done
[ -z "$finished" ] && exit 0
printf "Skończone worktree (czyste, wypchnięte) wciąż leżą na dysku:\n%b" "$finished" >&2
printf "Usuń je przed zakończeniem: git worktree remove --force <ścieżka> (gałęzie zostają), potem git worktree prune. Usuń też ich testowe bazy danych. Zostaw tylko worktree, które są w użyciu (np. z uruchomionym serwerem) i powiedz o nich użytkownikowi.\n" >&2
exit 2
