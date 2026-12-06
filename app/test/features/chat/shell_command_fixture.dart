// The read-only worktree inspection from task 050. This is parsed, never run.
const workshopInspectionCommand = r'''cd /home/nguyenduc-kimei/workshopman-crm && git rev-parse -q --verify origin/dev-bsnb >/dev/null && echo ok;
git worktree list --porcelain | awk '/^worktree /{sub(/^worktree /,"");print}' | tail -n +2 |
while IFS= read -r w; do h=$(git -C "$w" rev-parse HEAD); b=$(git -C "$w" branch --show-current);
  m=$(git merge-base --is-ancestor $h origin/dev-bsnb && echo merged || echo no);
  d=$(git -C "$w" status --short | wc -l); pr="";
  [ -n "$b" ] && pr=$(gh pr list --head "$b" --state all --json state -q '[.[].state]|join(",")' 2>/dev/null);
  up=$(ls "$w"/.cook2/*/runner/*.pid 2>/dev/null | head -1); echo "$m|dirty=$d|pr=$pr|$b|${w#/home/nguyenduc-kimei/}";
done | grep -v 'pr=MERGED' ; ps aux | grep -c '[c]ook2-runner'; scripts/cook2-lanes.sh list | awk -F'\t' '$4=="alive"' ''';
