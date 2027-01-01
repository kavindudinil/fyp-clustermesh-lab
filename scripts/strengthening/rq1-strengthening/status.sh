#!/usr/bin/env bash
set -euo pipefail
BASE="${HOME}/rq1-strengthening"
LOG="${BASE}/matrix-rounds10.log"
[[ ! -f "$LOG" && -f "${BASE}/matrix-rounds5.log" ]] && LOG="${BASE}/matrix-rounds5.log"

echo "=== RQ1 MATRIX STATUS ($(date -u +%Y-%m-%dT%H:%M:%SZ)) ==="
if tmux has-session -t rq1-matrix 2>/dev/null; then
  echo "Session: RUNNING (tmux: rq1-matrix)"
else
  echo "Session: STOPPED / FINISHED (no tmux session 'rq1-matrix')"
fi

SCHED="$(ls -1t "${BASE}"/schedule-rounds-*.tsv 2>/dev/null | head -n 1 || true)"
TOTAL=$( [[ -n "$SCHED" ]] && wc -l < "$SCHED" || echo 0 )
DONE=$(find "${BASE}/runs" -maxdepth 2 -path "*/rd*/DONE" 2>/dev/null | wc -l)
EXCL=$(python3 - "${BASE}/runs" <<'PY'
import json, sys
from pathlib import Path
bad = 0
for f in Path(sys.argv[1]).glob("rd*/run-meta.json"):
    m = json.loads(f.read_text())
    if not m.get("start_state_ok") or not m.get("fault_live_confirmed") or m.get("max_watcher_gap_s", 999) > 10:
        bad += 1
print(bad)
PY
)
REM=$(( TOTAL - DONE ))
ETA_MIN=$(( REM * 6 ))
echo "Progress: ${DONE}/${TOTAL} outages DONE | Remaining: ${REM} (~$((ETA_MIN/60))h $((ETA_MIN%60))m) | Meta-flagged exclusions: ${EXCL}"
echo ""
echo "=== LAST 12 LOG LINES ==="
tail -n 12 "$LOG" 2>/dev/null || echo "(log not created yet)"
