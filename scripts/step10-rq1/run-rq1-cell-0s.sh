#!/usr/bin/env bash
set -euo pipefail

CELL_ID="${1:-}"; FAULT="${2:-}"; LAYOUT="${3:-}"
if [[ -z "$CELL_ID" || -z "$FAULT" || -z "$LAYOUT" ]]; then
  echo "Usage: bash ~/step10-rq1-evidence/run-rq1-cell-0s.sh <R5> <mesh-only|full-B> <remote-only|mixed>" >&2
  exit 1
fi

SVC="echo-tls"; [[ "$LAYOUT" == "mixed" ]] && SVC="echo-mixed"
DIR=~/step10-rq1-evidence/"${CELL_ID}"
[[ -e "$DIR" ]] && { echo "ERROR: ${DIR} already exists." >&2; exit 1; }
mkdir -p "$DIR"

BASE_JSON="$(bash ~/step10-rq1-evidence/check-svc-state.sh "$SVC")"
echo "$BASE_JSON" > "${DIR}/snap-pre.json"
BASE_LOC="$(jq '.local_count' <<< "$BASE_JSON")"
BASE_REM="$(jq '.remote_count' <<< "$BASE_JSON")"
echo "[$(date -u +%H:%M:%SZ)] [${CELL_ID}] ttl=0s fault=${FAULT} layout=${LAYOUT} svc=${SVC} baseline: local=${BASE_LOC} remote=${BASE_REM}"
[[ "$BASE_REM" -gt 0 ]] || { echo "ERROR: remote_count must be > 0." >&2; exit 1; }

START_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
URL="https://${SVC}.fyp-mesh.svc.cluster.local:8443/"
COMMON="--target-url ${URL} --ca-file /etc/fyp-ca/ca.crt --deadline=1s --count 360 --interval 500ms"

PIDS=()
for pol in native-single native-retry; do
  kubectl -n fyp-mesh exec client-allowed -- /tmp/fallback-client \
    --run-id "step10-rq1-${CELL_ID}-${pol}" --policy "$pol" $COMMON \
    > "${DIR}/${pol}.jsonl" 2> "${DIR}/${pol}.err" &
  PIDS+=($!)
done

sleep 15
FAULT_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
echo -e "\n========================================================================="
if [[ "$FAULT" == "mesh-only" ]]; then
  echo ">>> [${CELL_ID} — STEP 1/2] RUN ON cluster-b-cp NOW:"
  echo "    kubectl -n kube-system scale deployment clustermesh-apiserver --replicas=0"
else
  echo ">>> [${CELL_ID} — STEP 1/2] RUN ON BOTH cluster-a-cp (2nd tab) AND cluster-a-worker NOW:"
  echo "    bash ~/step10-rq1-isolate-b.sh apply"
fi
echo "========================================================================="

FAULT_END_EPOCH=$(( $(date +%s) + 120 ))
MIN_REM="$BASE_REM"
while [[ "$(date +%s)" -lt "$FAULT_END_EPOCH" ]]; do
  set +e; LINE="$(bash ~/step10-rq1-evidence/check-svc-state.sh "$SVC")"; RC=$?; set -e
  jq -c . <<< "$LINE" >> "${DIR}/watcher.jsonl"
  ST="$(jq -r '.state' <<< "$LINE")"; LOC="$(jq '.local_count' <<< "$LINE")"; REM="$(jq '.remote_count' <<< "$LINE")"
  [[ "$REM" -lt "$MIN_REM" ]] && MIN_REM="$REM"
  echo "[$(date -u +%H:%M:%SZ)] watcher state=${ST} local=${LOC} remote=${REM} rc=${RC} (left=$((FAULT_END_EPOCH - $(date +%s)))s)"
  sleep 3
done
echo "$LINE" > "${DIR}/snap-fault-end.json"

RESTORE_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
echo -e "\n========================================================================="
if [[ "$FAULT" == "mesh-only" ]]; then
  echo ">>> [${CELL_ID} — STEP 2/2] RUN ON cluster-b-cp NOW:"
  echo "    kubectl -n kube-system scale deployment clustermesh-apiserver --replicas=1"
else
  echo ">>> [${CELL_ID} — STEP 2/2] RUN ON BOTH cluster-a-cp (2nd tab) AND cluster-a-worker NOW:"
  echo "    bash ~/step10-rq1-isolate-b.sh restore"
fi
echo "========================================================================="

for _ in $(seq 1 10); do
  set +e; LINE="$(bash ~/step10-rq1-evidence/check-svc-state.sh "$SVC")"; RC=$?; set -e
  jq -c . <<< "$LINE" >> "${DIR}/watcher.jsonl"
  echo "[$(date -u +%H:%M:%SZ)] post-restore state=$(jq -r '.state' <<< "$LINE") local=$(jq '.local_count' <<< "$LINE") remote=$(jq '.remote_count' <<< "$LINE") rc=${RC}"
  sleep 3
done
echo "$LINE" > "${DIR}/snap-recovered.json"
REC_UTC="$(jq -r '.captured_utc' <<< "$LINE")"

for pid in "${PIDS[@]}"; do wait "$pid"; done
END_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"

jq -n --arg id "$CELL_ID" --arg flt "$FAULT" --arg lay "$LAYOUT" --arg svc "$SVC" \
  --arg st "$START_UTC" --arg fu "$FAULT_UTC" --arg rsu "$RESTORE_UTC" --arg rc "$REC_UTC" --arg en "$END_UTC" \
  --argjson bl "$BASE_LOC" --argjson br "$BASE_REM" --argjson mr "$MIN_REM" '{
  cell_id:$id, kvstoremesh_ttl:"0s", fault_mode:$flt, backend_layout:$lay, service:$svc,
  baseline_local:$bl, baseline_remote:$br, min_remote_observed:$mr, revoked:($mr==0),
  start_utc:$st, fault_prompt_utc:$fu, restore_prompt_utc:$rsu, recovery_verified_utc:$rc, end_utc:$en
}' > "${DIR}/cell-meta.json"

python3 - "$DIR" <<'PY'
import json, sys
from collections import Counter
from datetime import datetime, timedelta
from pathlib import Path

d = Path(sys.argv[1]); m = json.loads((d / "cell-meta.json").read_text())
ts = lambda s: datetime.fromisoformat(s.replace("Z", "+00:00"))
pct = lambda v, p: sorted(v)[min(len(v)-1, int(round((p/100.0)*(len(v)-1))))] if v else 0.0
f_start = ts(m["fault_prompt_utc"]) + timedelta(seconds=10)
f_end = ts(m["restore_prompt_utc"])

print(f"\n=== RQ1 CELL SUMMARY: {m['cell_id']} (ttl=0s, fault={m['fault_mode']}, layout={m['backend_layout']}) ===")
print(f"Remote endpoints: baseline={m['baseline_remote']} | min_observed={m['min_remote_observed']} | revoked={m['revoked']}")
print(f"{'Policy':14s} | {'Fault OK (+10s..120s)':22s} | {'Fault p50/p95':16s} | {'Fault Errors'}")
print("-" * 92)
for pol in ("native-single", "native-retry"):
    rows = [json.loads(l) for l in (d / f"{pol}.jsonl").read_text().splitlines() if l.strip()]
    fw = [r for r in rows if f_start <= ts(r["started_utc"]) < f_end]
    ok = sum(1 for r in fw if r["success"] and r["tls_verified"])
    errs = dict(Counter(r.get("error_class") or "other" for r in fw if not (r["success"] and r["tls_verified"])))
    lats = [r["latency_ms"] for r in fw]
    print(f"{pol:14s} | {ok:3d}/{len(fw):<3d} ({100*ok/max(1,len(fw)):5.1f}%)        | {pct(lats,50):6.1f}/{pct(lats,95):6.1f}ms | {errs or 'none'}")
PY
