#!/usr/bin/env bash
set -euo pipefail

TRIAL_ID="${1:-}"
if [[ -z "$TRIAL_ID" ]]; then
  echo "Usage: bash ~/step10-c2-evidence/run-trial-c2.sh <trial-01>" >&2
  exit 1
fi

DIR=~/step10-c2-evidence/"${TRIAL_ID}"
if [[ -e "$DIR" ]]; then
  echo "ERROR: ${DIR} already exists. Use a new trial ID." >&2
  exit 1
fi
mkdir -p "$DIR"

# 1. Verify 34/34 healthy baseline before starting
~/step10-evidence/check-echo-tls-state.sh "${DIR}/snap-pre-outage.json" >/dev/null
INIT_STATE="$(jq -r '.state' "${DIR}/snap-pre-outage.json")"
INIT_CNT="$(jq '.active_count' "${DIR}/snap-pre-outage.json")"
echo "[$(date -u +%H:%M:%SZ)] [C2:${TRIAL_ID}] baseline: state=${INIT_STATE} active_count=${INIT_CNT}"
if [[ "$INIT_STATE" != "HEALTHY" || "$INIT_CNT" -ne 34 ]]; then
  echo "ERROR: cluster must be HEALTHY with 34/34 backends before starting a Condition 2 trial." >&2
  exit 1
fi

kubectl -n fyp-mesh exec -i client-allowed -- sh -c 'cat > /tmp/snap-step10-c2.json' \
  < "${DIR}/snap-pre-outage.json"

# 2. Launch all 4 policies concurrently (720 reqs @ 500ms = ~360s, frozen protocol)
TRIAL_START_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
POLICIES=(native-single native-retry cached-retry active-check)
COMMON="--target-url https://echo-tls.fyp-mesh.svc.cluster.local:8443/ --ca-file /etc/fyp-ca/ca.crt --deadline=1s --count 720 --interval 500ms"
FB_FLAGS="--snapshot-file /tmp/snap-step10-c2.json --snapshot-ttl=240s --quarantine-ttl=6s --max-fallback-attempts=1"

echo "[$(date -u +%H:%M:%SZ)] Launching all 4 policies concurrently for C2 ${TRIAL_ID}..."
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
    --run-id "step10-c2-${TRIAL_ID}-${pol}" --policy "$pol" \
    $COMMON $EXTRA \
    > "${DIR}/${pol}.jsonl" 2> "${DIR}/${pol}.err" &
  PIDS+=($!)
done

# 3. Hold 15s pre-outage steady state, then prompt mesh fault injection
sleep 15
FAULT_PROMPT_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
echo ""
echo "========================================================================="
echo ">>> [C2 ${TRIAL_ID} — STEP 1/3] RUN ON cluster-b-cp NOW:"
echo "    kubectl -n kube-system scale deployment clustermesh-apiserver --replicas=0"
echo "========================================================================="

# 4. Poll hardened watcher until VERIFIED_ZERO
ZERO_UTC=""
POLL_IDX=0
while true; do
  POLL_IDX=$((POLL_IDX + 1))
  set +e
  LINE="$(~/step10-evidence/check-echo-tls-state.sh /tmp/step10-c2-poll.json)"
  RC=$?
  set -e
  jq -c . <<< "$LINE" >> "${DIR}/watcher.jsonl"
  ST="$(jq -r '.state' <<< "$LINE")"
  CNT="$(jq '.active_count' <<< "$LINE")"
  echo "[$(date -u +%H:%M:%SZ)] watcher state=${ST} active_count=${CNT} rc=${RC}"

  if [[ "$ST" == "HEALTHY" ]]; then
    cp -f /tmp/step10-c2-poll.json "${DIR}/snap-pre-outage.json"
    if (( POLL_IDX % 15 == 0 )); then
      kubectl -n fyp-mesh exec -i client-allowed -- sh -c 'cat > /tmp/snap-step10-c2.json' < /tmp/step10-c2-poll.json \
        || echo "[$(date -u +%H:%M:%SZ)] WARN: transient snapshot push failed; continuing"
    fi
  elif [[ "$ST" == "VERIFIED_ZERO" ]]; then
    cp -f /tmp/step10-c2-poll.json "${DIR}/snap-outage-empty.json"
    kubectl -n fyp-mesh exec -i client-allowed -- sh -c 'cat > /tmp/snap-step10-c2.json' < /tmp/step10-c2-poll.json \
      || echo "[$(date -u +%H:%M:%SZ)] WARN: transient empty-snapshot push failed; continuing"
    ZERO_UTC="$(jq -r '.captured_utc' <<< "$LINE")"
    break
  fi
  sleep 2
done

# 5. Prompt 34 -> 33 pod withdrawal during live outage & hold ~65s
WITHDRAW_PROMPT_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
echo ""
echo "========================================================================="
echo ">>> [C2 ${TRIAL_ID} — STEP 2/3] VERIFIED_ZERO at ${ZERO_UTC}!"
echo "    RUN ON cluster-b-cp IMMEDIATELY (withdraw 1 pod 34 -> 33):"
echo "    bash ~/withdraw-one-pod.sh ${TRIAL_ID}"
echo "========================================================================="

for _ in $(seq 1 22); do
  set +e
  LINE="$(~/step10-evidence/check-echo-tls-state.sh)"
  set -e
  jq -c . <<< "$LINE" >> "${DIR}/watcher.jsonl"
  sleep 3
done

# 6. Prompt ClusterMesh restore (keeping echo-tls at 33 to prove 0 -> 33 reconciliation)
RESTORE_PROMPT_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
echo ""
echo "========================================================================="
echo ">>> [C2 ${TRIAL_ID} — STEP 3/3] RUN ON cluster-b-cp NOW (restore ClusterMesh):"
echo "    kubectl -n kube-system scale deployment clustermesh-apiserver --replicas=1"
echo "========================================================================="

# 7. Poll until 33+ active backends restored
RECOVERED_UTC=""
RECOVERED_CNT=0
while true; do
  set +e
  LINE="$(~/step10-evidence/check-echo-tls-state.sh /tmp/step10-c2-poll.json)"
  RC=$?
  set -e
  jq -c . <<< "$LINE" >> "${DIR}/watcher.jsonl"
  ST="$(jq -r '.state' <<< "$LINE")"
  CNT="$(jq '.active_count' <<< "$LINE")"
  echo "[$(date -u +%H:%M:%SZ)] watcher state=${ST} active_count=${CNT} rc=${RC}"

  if [[ "$ST" == "HEALTHY" && "$CNT" -ge 33 ]]; then
    cp -f /tmp/step10-c2-poll.json "${DIR}/snap-post-recovery.json"
    kubectl -n fyp-mesh exec -i client-allowed -- sh -c 'cat > /tmp/snap-step10-c2.json' < /tmp/step10-c2-poll.json || true
    RECOVERED_UTC="$(jq -r '.captured_utc' <<< "$LINE")"
    RECOVERED_CNT="$CNT"
    echo "[$(date -u +%H:%M:%SZ)] ${CNT} BACKENDS RESTORED at ${RECOVERED_UTC} — waiting for 4 clients to finish..."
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
  --arg wprompt "$WITHDRAW_PROMPT_UTC" \
  --arg rprompt "$RESTORE_PROMPT_UTC" \
  --arg rec "$RECOVERED_UTC" \
  --argjson rec_cnt "$RECOVERED_CNT" \
  --arg end "$TRIAL_END_UTC" '{
  condition: "rq2-condition2-withdraw-34-to-33",
  trial_id: $id,
  trial_start_utc: $start,
  fault_prompt_utc: $fprompt,
  revocation_verified_utc: $zero,
  withdraw_prompt_utc: $wprompt,
  restore_prompt_utc: $rprompt,
  recovery_verified_utc: $rec,
  recovery_active_count: $rec_cnt,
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

# 9. Print per-trial Condition 2 summary (including fallback failures & errors)
python3 - "$DIR" <<'PY'
import json, sys
from collections import Counter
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

print(f"\n=== CONDITION 2 (34 -> 33) TRIAL SUMMARY: {meta['trial_id']} ===")
print(f"Revocation: {zero_t} -> Recovery ({meta['recovery_active_count']} pods): {rec_t}")
print(f"{'Policy':14s} | {'Total OK':9s} | {'Outage OK':9s} | {'Out%':6s} | {'Out p50':7s} | {'Out p95':7s} | {'FB_OK':5s} | {'Out_Errs':24s}")
print("-" * 102)

for pol in ["native-single", "native-retry", "cached-retry", "active-check"]:
    rows = [json.loads(l) for l in (d / f"{pol}.jsonl").read_text().splitlines() if l.strip()]
    tot_ok = sum(1 for r in rows if r["success"] and r["tls_verified"])
    out_rows = [r for r in rows if zero_t <= r["started_utc"] < rec_t]
    out_ok = sum(1 for r in out_rows if r["success"] and r["tls_verified"])
    out_pct = (100.0 * out_ok / len(out_rows)) if out_rows else 0.0
    out_lats = [r["latency_ms"] for r in out_rows]
    fb_ok = sum(1 for r in rows if r["success"] and r["path_used"] == "fallback")
    errs = Counter(r.get("error_class") or "other" for r in out_rows if not (r["success"] and r["tls_verified"]))
    err_str = ", ".join(f"{k}:{v}" for k, v in errs.items()) if errs else "none"
    print(f"{pol:14s} | {tot_ok:4d}/{len(rows):<4d} | {out_ok:4d}/{len(out_rows):<4d} | {out_pct:5.1f}% | {pct(out_lats,50):7.1f} | {pct(out_lats,95):7.1f} | {fb_ok:5d} | {err_str}")
PY

echo ""
echo "========================================================================="
echo ">>> [RESET BEFORE NEXT TRIAL] RUN ON cluster-b-cp:"
echo "    kubectl -n fyp-mesh scale deployment echo-tls --replicas=34"
echo "========================================================================="
