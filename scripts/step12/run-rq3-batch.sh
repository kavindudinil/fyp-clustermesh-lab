#!/usr/bin/env bash
set -euo pipefail

START_NUM="${1:-2}"
END_NUM="${2:-10}"
CLUSTER_B_HOST="ubuntu@10.100.2.10"
TIMEOUT_SEC="${REVOCATION_TIMEOUT_SEC:-240}"
BROKER_NODEPORT_IP="10.100.2.11"
BROKER_NODEPORT_PORT="32095"

CILIUM_POD="$(kubectl -n kube-system get pods -l k8s-app=cilium --field-selector spec.nodeName=cluster-a-worker -o jsonpath='{.items[0].metadata.name}')"
VIP="$(kubectl -n kafka get svc kafka-mesh-bootstrap -o jsonpath='{.spec.clusterIP}')"

count_backends() {
  kubectl -n kube-system exec "$CILIUM_POD" -c cilium-agent -- cilium-dbg service list | \
    awk -v vip="${VIP}:9094/TCP" '$2==vip {found=1; if ($0 ~ /=>/ && $0 ~ /\(active\)/) c++; next} found {if ($2 == "=>") {if ($0 ~ /\(active\)/) c++} else exit} END {print c+0}'
}

restore_on_abort() {
  echo "[ABORT] Ensuring clustermesh-apiserver is scaled back to 1 on Cluster B..."
  ssh -o BatchMode=yes "$CLUSTER_B_HOST" "kubectl -n kube-system scale deploy clustermesh-apiserver --replicas=1" || true
}
trap restore_on_abort INT TERM

for i in $(seq -f "%02g" "$START_NUM" "$END_NUM"); do
  RUN_ID="rq3-trial-${i}"
  OUT_DIR="${HOME}/rq3-evidence/${RUN_ID}"
  mkdir -p "$OUT_DIR"

  echo ""
  echo "============================================================"
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] Starting ${RUN_ID}"
  echo "============================================================"

  READY_OK=0
  for _ in $(seq 1 60); do
    if [[ "$(count_backends)" -ge 1 ]]; then
      READY_OK=1
      break
    fi
    sleep 2
  done
  if [[ "$READY_OK" -ne 1 ]]; then
    echo "ERROR: VIP ${VIP}:9094 did not recover before ${RUN_ID}. Stopping batch."
    exit 1
  fi
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] Initial VIP backends confirmed (>=1)."

  kubectl -n kafka exec kafka-client-a -- rm -f /tmp/warm-ready /tmp/rq3-go \
    "/tmp/producer-${RUN_ID}-warm.jsonl" "/tmp/producer-${RUN_ID}-fresh.jsonl"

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

  for _ in $(seq 1 60); do
    if kubectl -n kafka exec kafka-client-a -- test -f /tmp/warm-ready 2>/dev/null; then
      break
    fi
    sleep 0.5
  done
  if ! kubectl -n kafka exec kafka-client-a -- test -f /tmp/warm-ready 2>/dev/null; then
    echo "ERROR: Warm producer failed to become ready for ${RUN_ID}."
    cat "${OUT_DIR}/warm-stderr.log" || true
    exit 1
  fi
  WARM_READY_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "[${WARM_READY_UTC}] WARM ready. Injecting mesh-only fault on Cluster B..."

  FAULT_INJECT_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  ssh -o BatchMode=yes "$CLUSTER_B_HOST" "kubectl -n kube-system scale deploy clustermesh-apiserver --replicas=0"

  POLL_START_EPOCH="$(date +%s)"
  REVOKED_UTC=""
  REVOCATION_STATUS="UNOBSERVED_TIMEOUT"

  while true; do
    ELAPSED=$(( $(date +%s) - POLL_START_EPOCH ))
    BACKENDS="$(count_backends)"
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

  NODEPORT_OK="false"
  if kubectl -n kafka exec kafka-client-a -- nc -z -w 2 "$BROKER_NODEPORT_IP" "$BROKER_NODEPORT_PORT" 2>/dev/null; then
    NODEPORT_OK="true"
  fi
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] Broker NodePort ${BROKER_NODEPORT_IP}:${BROKER_NODEPORT_PORT} reachable: ${NODEPORT_OK}"

  if [[ "$REVOCATION_STATUS" != "VERIFIED_ZERO" ]]; then
    kill "$WARM_PID" 2>/dev/null || true
    cat <<META > "${OUT_DIR}/trial-meta.json"
{
  "run_id": "${RUN_ID}",
  "revocation_status": "${REVOCATION_STATUS}",
  "warm_ready_utc": "${WARM_READY_UTC}",
  "fault_inject_utc": "${FAULT_INJECT_UTC}",
  "revocation_check_end_utc": "${REVOKED_UTC}",
  "timeout_sec": ${TIMEOUT_SEC},
  "broker_nodeport_reachable": ${NODEPORT_OK}
}
META
    echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] Restoring ClusterMesh on Cluster B after timeout..."
    ssh -o BatchMode=yes "$CLUSTER_B_HOST" "kubectl -n kube-system scale deploy clustermesh-apiserver --replicas=1 && kubectl -n kube-system rollout status deploy/clustermesh-apiserver --timeout=120s"
    continue
  fi

  TRIGGER_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "[${TRIGGER_UTC}] Triggering WARM + FRESH streams (30 IDs @ 1000ms)..."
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

  kubectl -n kafka cp "kafka-client-a:/tmp/producer-${RUN_ID}-warm.jsonl" "${OUT_DIR}/producer-${RUN_ID}-warm.jsonl"
  kubectl -n kafka cp "kafka-client-a:/tmp/producer-${RUN_ID}-fresh.jsonl" "${OUT_DIR}/producer-${RUN_ID}-fresh.jsonl"

  cat <<META > "${OUT_DIR}/trial-meta.json"
{
  "run_id": "${RUN_ID}",
  "revocation_status": "${REVOCATION_STATUS}",
  "warm_ready_utc": "${WARM_READY_UTC}",
  "fault_inject_utc": "${FAULT_INJECT_UTC}",
  "revoked_zero_utc": "${REVOKED_UTC}",
  "trigger_utc": "${TRIGGER_UTC}",
  "streams_done_utc": "${STREAMS_DONE_UTC}",
  "broker_nodeport_reachable": ${NODEPORT_OK},
  "vip": "${VIP}:9094",
  "broker_nodeport": "${BROKER_NODEPORT_IP}:${BROKER_NODEPORT_PORT}"
}
META

  cat "${OUT_DIR}/warm-stdout.log"
  cat "${OUT_DIR}/fresh-stdout.log"

  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] Running restore + 60s drain + validator on Cluster B..."
  ssh -o BatchMode=yes "$CLUSTER_B_HOST" "~/restore-and-validate-rq3.sh ${RUN_ID}"
  scp -q -o BatchMode=yes "${CLUSTER_B_HOST}:~/rq3-evidence/${RUN_ID}/consumer-${RUN_ID}.jsonl" "${OUT_DIR}/consumer-${RUN_ID}.jsonl"
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] Completed ${RUN_ID} (all 4 files saved in ${OUT_DIR})."
done

echo ""
echo "=== ALL REQUESTED TRIALS FINISHED (${START_NUM}..${END_NUM}) ==="
