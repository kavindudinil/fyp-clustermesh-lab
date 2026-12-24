#!/usr/bin/env bash
set -euo pipefail

DIR=~/step10-evidence/rehearsal
mkdir -p "$DIR"

# Refresh 34/34 snapshot and stream into client-allowed
~/step10-evidence/check-echo-tls-state.sh "${DIR}/snap-rehearsal.json" >/dev/null
CNT="$(jq '.active_count' "${DIR}/snap-rehearsal.json")"
echo "[$(date -u +%H:%M:%SZ)] Rehearsal baseline active_count=${CNT}"
if [[ "$CNT" -ne 34 ]]; then
  echo "ERROR: expected 34 active backends, got ${CNT}" >&2
  exit 1
fi

kubectl -n fyp-mesh exec -i client-allowed -- sh -c 'cat > /tmp/snap-step10.json' < "${DIR}/snap-rehearsal.json"

POLICIES=(native-single native-retry cached-retry active-check)
COUNT=30
INTERVAL="500ms"
COMMON="--target-url https://echo-tls.fyp-mesh.svc.cluster.local:8443/ --ca-file /etc/fyp-ca/ca.crt --deadline=1s --count ${COUNT} --interval ${INTERVAL}"
FB_FLAGS="--snapshot-file /tmp/snap-step10.json --snapshot-ttl=240s --quarantine-ttl=6s --max-fallback-attempts=1"

run_policy() {
  local mode="$1"
  local pol="$2"
  local extra=""
  if [[ "$pol" == "cached-retry" || "$pol" == "active-check" ]]; then
    extra="$FB_FLAGS"
  fi
  if [[ "$pol" == "active-check" ]]; then
    extra="${extra} --probe-interval=1s --probe-timeout=300ms"
  fi
  kubectl -n fyp-mesh exec client-allowed -- /tmp/fallback-client \
    --run-id "step10-rehearsal-${mode}-${pol}" --policy "$pol" \
    $COMMON $extra \
    > "${DIR}/${mode}-${pol}.jsonl" 2> "${DIR}/${mode}-${pol}.err"
}

echo "[$(date -u +%H:%M:%SZ)] Running SOLO rehearsal (4 policies sequentially, ${COUNT} reqs @ ${INTERVAL} each)..."
for pol in "${POLICIES[@]}"; do
  echo "  -> solo: ${pol}"
  run_policy solo "$pol"
done

echo "[$(date -u +%H:%M:%SZ)] Running CONCURRENT rehearsal (all 4 policies simultaneously, ${COUNT} reqs @ ${INTERVAL} each)..."
PIDS=()
for pol in "${POLICIES[@]}"; do
  run_policy concurrent "$pol" &
  PIDS+=($!)
done
for pid in "${PIDS[@]}"; do
  wait "$pid"
done

python3 - <<'PY'
import json
from pathlib import Path

d = Path.home() / "step10-evidence" / "rehearsal"
policies = ["native-single", "native-retry", "cached-retry", "active-check"]

def pct(vals, p):
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = min(len(s) - 1, int(round((p / 100.0) * (len(s) - 1))))
    return s[idx]

print("\n=== STAGE 10.1 REHEARSAL: SOLO vs CONCURRENT (30 reqs @ 2 req/s) ===")
print(f"{'Policy':15s} | {'Mode':10s} | {'OK':6s} | {'Native':6s} | {'p50(ms)':8s} | {'p95(ms)':8s} | {'max(ms)':8s}")
print("-" * 78)

all_ok = True
for pol in policies:
    for mode in ("solo", "concurrent"):
        rows = [json.loads(l) for l in (d / f"{mode}-{pol}.jsonl").read_text().splitlines() if l.strip()]
        ok = sum(1 for r in rows if r["success"] and r["tls_verified"])
        nat = sum(1 for r in rows if r["path_used"] == "native")
        lats = [r["latency_ms"] for r in rows]
        if ok != len(rows) or nat != len(rows):
            all_ok = False
        print(f"{pol:15s} | {mode:10s} | {ok:2d}/{len(rows):<3d} | {nat:2d}/{len(rows):<3d} | {pct(lats,50):8.2f} | {pct(lats,95):8.2f} | {max(lats):8.2f}")

print("-" * 78)
print(f"REHEARSAL VERDICT: {'PASS (zero interference, cleared for Stage 10.2 paired outages)' if all_ok else 'CHECK FAILURES ABOVE'}")
PY
