#!/usr/bin/env bash
set -euo pipefail

TRIAL_ID="${1:-}"
if [[ -z "$TRIAL_ID" ]]; then
  echo "Usage: bash ~/step10-evidence/run-trial.sh <trial-01>" >&2
  exit 1
fi

DIR=~/step10-evidence/"${TRIAL_ID}"
if [[ -e "$DIR" ]]; then
  echo "ERROR: ${DIR} already exists. Use a new trial ID." >&2
  exit 1
fi
mkdir -p "$DIR"

# 1. Verify 34/34 healthy baseline before starting
~/step10-evidence/check-echo-tls-state.sh "${DIR}/snap-pre-outage.json" >/dev/null
INIT_STATE="$(jq -r '.state' "${DIR}/snap-pre-outage.json")"
INIT_CNT="$(jq '.active_count' "${DIR}/snap-pre-outage.json")"
echo "[$(date -u +%H:%M:%SZ)] ${TRIAL_ID} baseline: state=${INIT_STATE} active_count=${INIT_CNT}"
if [[ "$INIT_STATE" != "HEALTHY" || "$INIT_CNT" -ne 34 ]]; then
  echo "ERROR: cluster must be HEALTHY with 34/34 backends before starting a trial." >&2
  exit 1
fi

kubectl -n fyp-mesh exec -i client-allowed -- sh -c 'cat > /tmp/snap-step10-trial.json' \
  < "${DIR}/snap-pre-outage.json"

# 2. Launch all 4 policies concurrently (720 reqs @ 500ms = ~360s)
TRIAL_START_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
POLICIES=(native-single native-retry cached-retry active-check)
COMMON="--target-url https://echo-tls.fyp-mesh.svc.cluster.local:8443/ --ca-file /etc/fyp-ca/ca.crt --deadline=1s --count 720 --interval 500ms"
FB_FLAGS="--snapshot-file /tmp/snap-step10-trial.json --snapshot-ttl=240s --quarantine-ttl=6s --max-fallback-attempts=1"

echo "[$(date -u +%H:%M:%SZ)] Launching all 4 policies concurrently for ${TRIAL_ID}..."
PIDS=()
for pol in "${POLICIES[@]}"; do
  EXTRA=""
  if [[ "$pol" == "cached-retry" || "$pol" == "active-check" ]]; then
    EXTRA="$FB_FLAGS"
  fi
  if [[ "$pol" == "active-check" ]]; then
    EXTRA="${EXTRA} --probe-interval=1s --probe-timeout=300ms"
  fi
  kubectl -n fyp-mesh exec client-allowed -- /tmp/fallback-client \
    --run-id "step10-${TRIAL_ID}-${pol}" --policy "$pol" \
    $COMMON $EXTRA \
    > "${DIR}/${pol}.jsonl" 2> "${DIR}/${pol}.err" &
  PIDS+=($!)
done

# 3. Hold 15s pre-outage steady state, then prompt fault injection
sleep 15
FAULT_PROMPT_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
echo ""
echo "========================================================================="
echo ">>> [${TRIAL_ID}] RUN ON cluster-b-cp NOW:"
echo "    kubectl -n kube-system scale deployment clustermesh-apiserver --replicas=0"
echo "========================================================================="

# 4. Poll hardened watcher until VERIFIED_ZERO
ZERO_UTC=""
POLL_IDX=0
while true; do
  POLL_IDX=$((POLL_IDX + 1))
  set +e
  LINE="$(~/step10-evidence/check-echo-tls-state.sh /tmp/step10-poll.json)"
  RC=$?
  set -e
  echo "$LINE" >> "${DIR}/watcher.jsonl"
  ST="$(jq -r '.state' <<< "$LINE")"
  CNT="$(jq '.active_count' <<< "$LINE")"
  echo "[$(date -u +%H:%M:%SZ)] watcher state=${ST} active_count=${CNT} rc=${RC}"

  if [[ "$ST" == "HEALTHY" ]]; then
    cp -f /tmp/step10-poll.json "${DIR}/snap-pre-outage.json"
    if (( POLL_IDX % 15 == 0 )); then
      kubectl -n fyp-mesh exec -i client-allowed -- sh -c 'cat > /tmp/snap-step10-trial.json' < /tmp/step10-poll.json         || echo "[$(date -u +%H:%M:%SZ)] WARN: transient snapshot push failed; continuing"
    fi
  elif [[ "$ST" == "VERIFIED_ZERO" ]]; then
    cp -f /tmp/step10-poll.json "${DIR}/snap-outage-empty.json"
    kubectl -n fyp-mesh exec -i client-allowed -- sh -c 'cat > /tmp/snap-step10-trial.json' < /tmp/step10-poll.json       || echo "[$(date -u +%H:%M:%SZ)] WARN: transient empty-snapshot push failed; continuing"
    ZERO_UTC="$(jq -r '.captured_utc' <<< "$LINE")"
    echo "[$(date -u +%H:%M:%SZ)] VERIFIED_ZERO confirmed at ${ZERO_UTC} — holding 60s outage window..."
    break
  fi
  sleep 2
done

# 5. Hold 60s outage window while continuing to log watcher state
for i in $(seq 1 20); do
  set +e
  LINE="$(~/step10-evidence/check-echo-tls-state.sh)"
  set -e
  echo "$LINE" >> "${DIR}/watcher.jsonl"
  sleep 3
done

# 6. Prompt restore
RESTORE_PROMPT_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
echo ""
echo "========================================================================="
echo ">>> [${TRIAL_ID}] RUN ON cluster-b-cp NOW:"
echo "    kubectl -n kube-system scale deployment clustermesh-apiserver --replicas=1"
echo "========================================================================="

# 7. Poll until 34/34 restored
RECOVERED_UTC=""
while true; do
  set +e
  LINE="$(~/step10-evidence/check-echo-tls-state.sh /tmp/step10-poll.json)"
  RC=$?
  set -e
  echo "$LINE" >> "${DIR}/watcher.jsonl"
  ST="$(jq -r '.state' <<< "$LINE")"
  CNT="$(jq '.active_count' <<< "$LINE")"
  echo "[$(date -u +%H:%M:%SZ)] watcher state=${ST} active_count=${CNT} rc=${RC}"

  if [[ "$ST" == "HEALTHY" && "$CNT" -ge 34 ]]; then
    cp -f /tmp/step10-poll.json "${DIR}/snap-post-recovery.json"
    kubectl -n fyp-mesh exec -i client-allowed -- sh -c 'cat > /tmp/snap-step10-trial.json' < /tmp/step10-poll.json || true
    RECOVERED_UTC="$(jq -r '.captured_utc' <<< "$LINE")"
    echo "[$(date -u +%H:%M:%SZ)] 34/34 RESTORED at ${RECOVERED_UTC} — waiting for 4 clients to finish..."
    break
  fi
  sleep 2
done

for pid in "${PIDS[@]}"; do
  wait "$pid"
done
TRIAL_END_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"

# 8. Save trial metadata
jq -n \
  --arg id "$TRIAL_ID" \
  --arg start "$TRIAL_START_UTC" \
  --arg fprompt "$FAULT_PROMPT_UTC" \
  --arg zero "$ZERO_UTC" \
  --arg rprompt "$RESTORE_PROMPT_UTC" \
  --arg rec "$RECOVERED_UTC" \
  --arg end "$TRIAL_END_UTC" '{
  trial_id: $id,
  trial_start_utc: $start,
  fault_prompt_utc: $fprompt,
  revocation_verified_utc: $zero,
  restore_prompt_utc: $rprompt,
  recovery_verified_utc: $rec,
  trial_end_utc: $end,
  protocol: {
    kvstoremesh_cache_ttl: "30s",
    snapshot_ttl: "240s",
    quarantine_ttl: "6s",
    max_fallback_attempts: 1,
    deadline: "1s",
    rate: "2 req/s per policy (720 reqs @ 500ms)"
  }
}' > "${DIR}/trial-meta.json"

# 9. Print per-trial paired RQ1/RQ2 summary
python3 - "$DIR" <<'PY'
import json, sys
from pathlib import Path

d = Path(sys.argv[1])
meta = json.loads((d / "trial-meta.json").read_text())
zero_t = meta["revocation_verified_utc"]
rec_t = meta["recovery_verified_utc"]

def pct(vals, p):
    if not vals:
        return 0.0
    s = sorted(vals)
    return s[min(len(s)-1, int(round((p/100.0)*(len(s)-1))))]

print(f"\n=== PAIRED TRIAL SUMMARY: {meta['trial_id']} ===")
print(f"Revocation: {zero_t} -> Recovery: {rec_t}")
print(f"{'Policy':15s} | {'Total OK':10s} | {'Outage OK':10s} | {'Outage%':7s} | {'Out p50':7s} | {'Out p95':7s} | {'Fallback':8s} | {'Frozen':6s}")
print("-" * 92)

for pol in ["native-single", "native-retry", "cached-retry", "active-check"]:
    rows = [json.loads(l) for l in (d / f"{pol}.jsonl").read_text().splitlines() if l.strip()]
    tot_ok = sum(1 for r in rows if r["success"] and r["tls_verified"])
    out_rows = [r for r in rows if zero_t <= r["started_utc"] < rec_t]
    out_ok = sum(1 for r in out_rows if r["success"] and r["tls_verified"])
    out_pct = (100.0 * out_ok / len(out_rows)) if out_rows else 0.0
    out_lats = [r["latency_ms"] for r in out_rows]
    fb_cnt = sum(1 for r in rows if r["success"] and r["path_used"] == "fallback")
    frz_cnt = sum(1 for r in rows if r.get("snapshot_frozen"))
    print(f"{pol:15s} | {tot_ok:4d}/{len(rows):<5d} | {out_ok:4d}/{len(out_rows):<5d} | {out_pct:6.1f}% | {pct(out_lats,50):7.1f} | {pct(out_lats,95):7.1f} | {fb_cnt:8d} | {frz_cnt:6d}")
PY
