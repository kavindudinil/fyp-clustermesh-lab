#!/usr/bin/env bash
set -euo pipefail

# Runs on cluster-a-cp for one RQ3 trial (or rehearsal-01).
# Protocol:
#   1. Starts warm producer inside kafka-client-a (3 warmup records -> writes /tmp/warm-ready -> waits for /tmp/rq3-go)
#   2. Waits for operator to inject mesh-only fault on Cluster B (e.g. pause clustermesh-apiserver)
#   3. Polls Cilium BPF table on cluster-a-worker for kafka-mesh-bootstrap VIP (10.11.81.214:9094)
#      until 0 active backends are confirmed (240s timeout guard).
#   4. Verifies broker NodePort 10.100.2.11:32095 is still reachable over OCI VCN.
#   5. Creates /tmp/rq3-go AND launches fresh producer simultaneously (30 IDs @ 1000ms, delivery.timeout.ms=30000, max.block.ms=900).
#   6. Copies both ledgers and event timeline to ~/rq3-evidence/<RUN_ID>/.

RUN_ID="${1:-}"
if [[ -z "$RUN_ID" ]]; then
  echo "Usage: $0 <run-id>   (e.g., rehearsal-01 or rq3-trial-01)"
  exit 1
fi

TIMEOUT_SEC="${REVOCATION_TIMEOUT_SEC:-240}"
OUT_DIR="${HOME}/rq3-evidence/${RUN_ID}"
mkdir -p "$OUT_DIR"

CILIUM_POD="$(kubectl -n kube-system get pods -l k8s-app=cilium --field-selector spec.nodeName=cluster-a-worker -o jsonpath='{.items[0].metadata.name}')"
VIP="$(kubectl -n kafka get svc kafka-mesh-bootstrap -o jsonpath='{.spec.clusterIP}')"
BROKER_NODEPORT_IP="10.100.2.11"
BROKER_NODEPORT_PORT="32095"

echo "=== RQ3 Trial: ${RUN_ID} ==="
echo "Cluster A Cilium Pod : ${CILIUM_POD}"
echo "Kafka Bootstrap VIP  : ${VIP}:9094"
echo "Broker NodePort      : ${BROKER_NODEPORT_IP}:${BROKER_NODEPORT_PORT}"
echo "Revocation Guard     : ${TIMEOUT_SEC}s"

# Clean stale trigger/ready files inside kafka-client-a
kubectl -n kafka exec kafka-client-a -- rm -f /tmp/warm-ready /tmp/rq3-go \
  "/tmp/producer-${RUN_ID}-warm.jsonl" "/tmp/producer-${RUN_ID}-fresh.jsonl"

# Verify healthy initial state (1 active backend)
INIT_BACKENDS="$(kubectl -n kube-system exec "$CILIUM_POD" -c cilium-agent -- cilium-dbg service list | awk -v vip="${VIP}:9094/TCP" '$2==vip {found=1; if ($0 ~ /=>/ && $0 ~ /\(active\)/) c++; next} found {if ($2 == "=>") {if ($0 ~ /\(active\)/) c++} else exit} END {print c+0}')"
echo "Initial VIP backends : ${INIT_BACKENDS}"
if [[ "$INIT_BACKENDS" -lt 1 ]]; then
  echo "ERROR: kafka-mesh-bootstrap VIP has 0 backends before trial start. Restore ClusterMesh first."
  exit 1
fi

# Step 1: Launch warm producer in background inside kafka-client-a
echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] Starting WARM producer (warmup=3, waiting for trigger)..."
kubectl -n kafka exec kafka-client-a -- java -jar /tmp/kafka-client-1.0.0.jar \
  --mode producer \
  --role warm \
  --bootstrap kafka-mesh-bootstrap.kafka.svc.cluster.local:9094 \
  --topic rq3-records \
  --run-id "$RUN_ID" \
  --warmup-count 3 \
  --ready-file /tmp/warm-ready \
  --trigger-file /tmp/rq3-go \
  --trigger-timeout-sec "$((TIMEOUT_SEC + 60))" \
  --count 30 \
  --interval-ms 1000 \
  --delivery-timeout-ms 30000 \
  --request-timeout-ms 5000 \
  --max-block-ms 900 \
  --ledger "/tmp/producer-${RUN_ID}-warm.jsonl" \
  > "${OUT_DIR}/warm-stdout.log" 2> "${OUT_DIR}/warm-stderr.log" &
WARM_PID=$!

# Wait up to 30s for warm-ready
for _ in $(seq 1 60); do
  if kubectl -n kafka exec kafka-client-a -- test -f /tmp/warm-ready 2>/dev/null; then
    break
  fi
  sleep 0.5
done
if ! kubectl -n kafka exec kafka-client-a -- test -f /tmp/warm-ready 2>/dev/null; then
  echo "ERROR: Warm producer did not reach ready state."
  cat "${OUT_DIR}/warm-stderr.log" || true
  exit 1
fi
WARM_READY_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "[${WARM_READY_UTC}] WARM producer is READY and holding broker metadata."
echo ""
echo ">>> NOW INJECT MESH-ONLY FAULT ON cluster-b-cp (e.g., scale clustermesh-apiserver to 0 or block port 2379) <<<"
echo "Polling ${VIP}:9094 on cluster-a-worker every 1s (timeout ${TIMEOUT_SEC}s)..."

# Step 2: Poll for VERIFIED_ZERO on kafka-mesh-bootstrap VIP
POLL_START_EPOCH="$(date +%s)"
REVOKED_UTC=""
REVOCATION_STATUS="UNOBSERVED_TIMEOUT"

while true; do
  NOW_EPOCH="$(date +%s)"
  ELAPSED=$((NOW_EPOCH - POLL_START_EPOCH))
  BACKENDS="$(kubectl -n kube-system exec "$CILIUM_POD" -c cilium-agent -- cilium-dbg service list | awk -v vip="${VIP}:9094/TCP" '$2==vip {found=1; if ($0 ~ /=>/ && $0 ~ /\(active\)/) c++; next} found {if ($2 == "=>") {if ($0 ~ /\(active\)/) c++} else exit} END {print c+0}')"
  if [[ "$BACKENDS" -eq 0 ]]; then
    REVOKED_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    REVOCATION_STATUS="VERIFIED_ZERO"
    echo "[${REVOKED_UTC}] CONFIRMED: ${VIP}:9094 has 0 backends (after ${ELAPSED}s)."
    break
  fi
  if [[ "$ELAPSED" -ge "$TIMEOUT_SEC" ]]; then
    REVOKED_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "[${REVOKED_UTC}] TIMEOUT: Revocation unobserved within ${TIMEOUT_SEC}s (backends=${BACKENDS})."
    break
  fi
  sleep 1
done

# Step 3: Probe broker NodePort reachability over VCN during fault
NODEPORT_OK="false"
if kubectl -n kafka exec kafka-client-a -- nc -z -w 2 "$BROKER_NODEPORT_IP" "$BROKER_NODEPORT_PORT" 2>/dev/null; then
  NODEPORT_OK="true"
fi
echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] Broker NodePort ${BROKER_NODEPORT_IP}:${BROKER_NODEPORT_PORT} reachable: ${NODEPORT_OK}"

if [[ "$REVOCATION_STATUS" != "VERIFIED_ZERO" ]]; then
  # Record unobserved outcome separately and stop cleanly
  cat <<EOF > "${OUT_DIR}/trial-meta.json"
{
  "run_id": "${RUN_ID}",
  "revocation_status": "${REVOCATION_STATUS}",
  "warm_ready_utc": "${WARM_READY_UTC}",
  "revocation_check_end_utc": "${REVOKED_UTC}",
  "timeout_sec": ${TIMEOUT_SEC},
  "broker_nodeport_reachable": ${NODEPORT_OK}
}
EOF
  kill "$WARM_PID" 2>/dev/null || true
  echo "Recorded UNOBSERVED_TIMEOUT in ${OUT_DIR}/trial-meta.json"
  exit 2
fi

# Step 4: Trigger WARM and launch FRESH simultaneously
TRIGGER_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "[${TRIGGER_UTC}] Triggering WARM and launching FRESH measured streams (30 IDs @ 1000ms)..."
kubectl -n kafka exec kafka-client-a -- sh -c "date -u +%Y-%m-%dT%H:%M:%SZ > /tmp/rq3-go"

kubectl -n kafka exec kafka-client-a -- java -jar /tmp/kafka-client-1.0.0.jar \
  --mode producer \
  --role fresh \
  --bootstrap kafka-mesh-bootstrap.kafka.svc.cluster.local:9094 \
  --topic rq3-records \
  --run-id "$RUN_ID" \
  --count 30 \
  --interval-ms 1000 \
  --delivery-timeout-ms 30000 \
  --request-timeout-ms 5000 \
  --max-block-ms 900 \
  --ledger "/tmp/producer-${RUN_ID}-fresh.jsonl" \
  > "${OUT_DIR}/fresh-stdout.log" 2> "${OUT_DIR}/fresh-stderr.log" &
FRESH_PID=$!

wait "$WARM_PID" || true
wait "$FRESH_PID" || true
STREAMS_DONE_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "[${STREAMS_DONE_UTC}] Both WARM and FRESH measured streams finished."

# Copy ledgers out of kafka-client-a
kubectl -n kafka cp "kafka-client-a:/tmp/producer-${RUN_ID}-warm.jsonl" "${OUT_DIR}/producer-${RUN_ID}-warm.jsonl"
kubectl -n kafka cp "kafka-client-a:/tmp/producer-${RUN_ID}-fresh.jsonl" "${OUT_DIR}/producer-${RUN_ID}-fresh.jsonl"

cat <<EOF > "${OUT_DIR}/trial-meta.json"
{
  "run_id": "${RUN_ID}",
  "revocation_status": "${REVOCATION_STATUS}",
  "warm_ready_utc": "${WARM_READY_UTC}",
  "revoked_zero_utc": "${REVOKED_UTC}",
  "trigger_utc": "${TRIGGER_UTC}",
  "streams_done_utc": "${STREAMS_DONE_UTC}",
  "broker_nodeport_reachable": ${NODEPORT_OK},
  "vip": "${VIP}:9094",
  "broker_nodeport": "${BROKER_NODEPORT_IP}:${BROKER_NODEPORT_PORT}"
}
EOF

echo ""
echo "=== Producer Summaries ==="
cat "${OUT_DIR}/warm-stdout.log"
cat "${OUT_DIR}/fresh-stdout.log"
echo ""
echo ">>> NOW RESTORE CLUSTERMESH ON cluster-b-cp, WAIT 60s DRAIN, THEN RUN VALIDATOR ON cluster-b-cp <<<"
