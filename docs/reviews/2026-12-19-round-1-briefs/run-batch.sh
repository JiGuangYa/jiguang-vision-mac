#!/bin/zsh
# Usage: run-batch.sh <batch letter>   e.g. run-batch.sh a
# Runs one implementation batch with Codex in its own worktree.
b="$1"
R=${SCRATCHPAD:?set SCRATCHPAD to the session scratchpad}/round1
W=${SCRATCHPAD:?set SCRATCHPAD to the session scratchpad}/wt/r1-$b
echo $$ > "$R/batch-$b.pid"
cd "$W" || exit 1
echo "== Codex 批次 ${b:u} 开始 $(date '+%F %T')，worktree $W =="
cat "$R/common.md" "$R/impl-common.md" "$R/batch-$b.md" \
  | nice -n 10 codex exec -m gpt-6.3-astra -s danger-full-access -c 'approval_policy="never"' \
      -C "$W" --color never -o "$R/batch-$b-report.md" - 2>&1 \
  | tee "$R/batch-$b.log"
rc=${pipestatus[2]}
echo "$rc" > "$R/batch-$b.exit"
echo "== Codex 批次 ${b:u} 结束，退出码 $rc，$(date '+%F %T') =="
