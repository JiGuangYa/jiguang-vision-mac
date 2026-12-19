#!/bin/zsh
# Round 1: read-only whole-project review by Codex.
R=${SCRATCHPAD:?set SCRATCHPAD to the session scratchpad}/round1
W=${SCRATCHPAD:?set SCRATCHPAD to the session scratchpad}/wt/review-r1
echo $$ > "$R/review.pid"
cd "$W" || exit 1
echo "== Codex 只读审查开始 $(date '+%F %T') =="
cat "$R/common.md" "$R/review.md" \
  | nice -n 10 codex exec -m gpt-6.3-astra -s read-only -c 'approval_policy="never"' \
      -C "$W" --color never -o "$R/review-report.md" - 2>&1 \
  | tee "$R/review.log"
status=${pipestatus[2]}
echo "$status" > "$R/review.exit"
echo "== Codex 结束，退出码 $status，$(date '+%F %T') =="
