#!/usr/bin/env bash
set -euo pipefail

CELL_ID="${1:-}"; TTL="${2:-}"; FAULT="${3:-}"; LAYOUT="${4:-}"
if [[ -z "$CELL_ID" || -z "$TTL" || -z "$FAULT" || -z "$LAYOUT" ]]; then
  echo "Usage: bash ~/step10-rq1-evidence/run-rq1-cell.sh <R2> <30s|0s> <mesh-only|full-B> <remote-only|mixed>" >&2
  exit 1
fi

SVC="echo-tls"
[[ "$LAYOUT" == "mixed" ]] && SVC="echo-mixed"
DIR=~/step10-rq1-evidence/"${CELL_ID}"
[[ -e "$DIR" ]] && { echo "ERROR: ${DIR} already exists." >&2; exit 1; }
mkdir -p "$DIR"

BASE_JSON="$(bash ~/step10-rq1-evidence/check-svc-state.sh "$SVC")"
echo "$BASE_JSON" > "${DIR}/snap-pre.json"
BASE_LOC="$(jq '.local_count' <<< "$BASE_JSON")"
BASE_REM="$(jq '.remote_count' <<< "$BASE_JSON")"
echo "[$(date -u +%H:%M:%SZ)] [${CELL_ID}] ttl=${TTL} fault=${FAULT} layout=${LAYOUT} svc=${SVC} baseline: local=${BASE_LOC} remote=${BASE_REM}"
if [[ "$BASE_REM" -le 0 ]]; then
  echo "ERROR: remote_count must be > 0 before starting." >&2
  exit 1
fi

START_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
URL="https://${SVC}.fyp-mesh.svc.cluster.local:8443/"
COMMON="--target-url ${URL} --ca-file /etc/fyp-ca/ca.crt --deadline=1s --count 480 --interval 500ms"

PIDS=()
for pol in native-single native-retry; do
  kubectl -n fyp-mesh exec client-allowed -- /tmp/fallback-client \
    --run-id "step10-rq1-${CELL_ID}-${pol}" --policy "$pol" $COMMON \
    > "${DIR}/${pol}.jsonl" 2> "${DIR}/${pol}.err" &
  PIDS+=($!)
done

sleep 15
FAULT_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
echo ""
echo "========================================================================="
if [[ "$FAULT" == "mesh-only" ]]; then
  echo ">>> [${CELL_ID} — STEP 1/2] RUN ON cluster-b-cp NOW:"
  echo "    kubectl -n kube-system scale deployment clustermesh-apiserver --replicas=0"
else
  echo ">>> [${CELL_ID} — STEP 1/2] RUN ON BOTH cluster-a-cp (2nd tab) AND cluster-a-worker NOW:"
  echo "    bash ~/step10-rq1-isolate-b.sh apply"
fi
echo "========================================================================="

REV_UTC=""
while true; do
  set +e; LINE="$(bash ~/step10-rq1-evidence/check-svc-state.sh "$SVC")"; RC=$?; set -e
  jq -c . <<< "$LINE" >> "${DIR}/watcher.jsonl"
  ST="$(jq -r '.state' <<< "$LINE")"; LOC="$(jq '.local_count' <<< "$LINE")"; REM="$(jq '.remote_count' <<< "$LINE")"
  echo "[$(date -u +%H:%M:%SZ)] watcher state=${ST} local=${LOC} remote=${REM} rc=${RC}"
  if [[ "$ST" == "REMOTE_REVOKED" && "$REM" -eq 0 ]]; then
    echo "$LINE" > "${DIR}/snap-revoked.json"
    REV_UTC="$(jq -r '.captured_utc' <<< "$LINE")"
    echo "[$(date -u +%H:%M:%SZ)] REMOTE_REVOKED at ${REV_UTC} — holding 45s..."
    break
  fi
  sleep 2
done

for _ in $(seq 1 15); do
  set +e; LINE="$(bash ~/step10-rq1-evidence/check-svc-state.sh "$SVC")"; set -e
  jq -c . <<< "$LINE" >> "${DIR}/watcher.jsonl"
  sleep 3
done

RESTORE_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
echo ""
echo "========================================================================="
if [[ "$FAULT" == "mesh-only" ]]; then
  echo ">>> [${CELL_ID} — STEP 2/2] RUN ON cluster-b-cp NOW:"
  echo "    kubectl -n kube-system scale deployment clustermesh-apiserver --replicas=1"
else
  echo ">>> [${CELL_ID} — STEP 2/2] RUN ON BOTH cluster-a-cp (2nd tab) AND cluster-a-worker NOW:"
  echo "    bash ~/step10-rq1-isolate-b.sh restore"
fi
echo "========================================================================="

REC_UTC=""
while true; do
  set +e; LINE="$(bash ~/step10-rq1-evidence/check-svc-state.sh "$SVC")"; RC=$?; set -e
  jq -c . <<< "$LINE" >> "${DIR}/watcher.jsonl"
  ST="$(jq -r '.state' <<< "$LINE")"; LOC="$(jq '.local_count' <<< "$LINE")"; REM="$(jq '.remote_count' <<< "$LINE")"
  echo "[$(date -u +%H:%M:%SZ)] watcher state=${ST} local=${LOC} remote=${REM} rc=${RC}"
  if [[ "$ST" == "HEALTHY" && "$REM" -ge "$BASE_REM" ]]; then
    echo "$LINE" > "${DIR}/snap-recovered.json"
    REC_UTC="$(jq -r '.captured_utc' <<< "$LINE")"
    echo "[$(date -u +%H:%M:%SZ)] RESTORED (${LOC} local / ${REM} remote) at ${REC_UTC} — waiting for clients..."
    break
  fi
  sleep 2
done

for pid in "${PIDS[@]}"; do wait "$pid"; done
END_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"

jq -n --arg id "$CELL_ID" --arg ttl "$TTL" --arg flt "$FAULT" --arg lay "$LAYOUT" --arg svc "$SVC" \
  --arg st "$START_UTC" --arg fu "$FAULT_UTC" --arg rv "$REV_UTC" --arg rsu "$RESTORE_UTC" --arg rc "$REC_UTC" --arg en "$END_UTC" \
  --argjson bl "$BASE_LOC" --argjson br "$BASE_REM" '{
  cell_id:$id, kvstoremesh_ttl:$ttl, fault_mode:$flt, backend_layout:$lay, service:$svc,
  baseline_local:$bl, baseline_remote:$br, start_utc:$st, fault_prompt_utc:$fu,
  remote_revoked_utc:$rv, restore_prompt_utc:$rsu, recovery_verified_utc:$rc, end_utc:$en
}' > "${DIR}/cell-meta.json"

python3 - "$DIR" <<'PY'
import json, sys
from collections import Counter
from datetime import datetime
from pathlib import Path

d = Path(sys.argv[1])
m = json.loads((d / "cell-meta.json").read_text())
fu, rv, rc = m["fault_prompt_utc"], m["remote_revoked_utc"], m["recovery_verified_utc"]
ts = lambda s: datetime.fromisoformat(s.replace("Z", "+00:00"))
pct = lambda v, p: sorted(v)[min(len(v)-1, int(round((p/100.0)*(len(v)-1))))] if v else 0.0

print(f"\n=== RQ1 CELL SUMMARY: {m['cell_id']} (ttl={m['kvstoremesh_ttl']}, fault={m['fault_mode']}, layout={m['backend_layout']}) ===")
print(f"Fault->Revoked: {(ts(rv)-ts(fu)).total_seconds():.1f}s | Revoked->Recovered: {(ts(rc)-ts(rv)).total_seconds():.1f}s")
print(f"{'Policy':14s} | {'Grace OK (F->R)':16s} | {'Grace p50/p95':15s} | {'Post-Rev OK':14s} | {'Post p50/p95':14s} | {'Errors (Grace | Post-Rev)'}")
print("-" * 116)
for pol in ("native-single", "native-retry"):
    rows = [json.loads(l) for l in (d / f"{pol}.jsonl").read_text().splitlines() if l.strip()]
    gr = [r for r in rows if fu <= r["started_utc"] < rv]
    pr = [r for r in rows if rv <= r["started_utc"] < rc]
    g_ok = sum(1 for r in gr if r["success"] and r["tls_verified"])
    p_ok = sum(1 for r in pr if r["success"] and r["tls_verified"])
    g_e = dict(Counter(r.get("error_class") or "other" for r in gr if not (r["success"] and r["tls_verified"])))
    p_e = dict(Counter(r.get("error_class") or "other" for r in pr if not (r["success"] and r["tls_verified"])))
    gl = [r["latency_ms"] for r in gr]; pl = [r["latency_ms"] for r in pr]
    print(f"{pol:14s} | {g_ok:3d}/{len(gr):<3d} ({100*g_ok/max(1,len(gr)):5.1f}%) | {pct(gl,50):6.1f}/{pct(gl,95):6.1f}ms | {p_ok:3d}/{len(pr):<3d} ({100*p_ok/max(1,len(pr)):5.1f}%) | {pct(pl,50):5.1f}/{pct(pl,95):6.1f}ms | {g_e or 'none'} | {p_e or 'none'}")
PY
