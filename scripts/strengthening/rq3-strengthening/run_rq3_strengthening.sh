#!/usr/bin/env bash
set -euo pipefail

MODE="${1:---rehearsal}"
START_NUM=1
END_NUM=10
if [[ "$MODE" == "--batch" ]]; then
  START_NUM="${2:-1}"
  END_NUM="${3:-10}"
elif [[ "$MODE" != "--rehearsal" ]]; then
  echo "Usage: bash ~/rq3-strengthening/run_rq3_strengthening.sh [--rehearsal | --batch [start] [end]]" >&2
  exit 1
fi

BASE_DIR="${HOME}/rq3-strengthening"
RUNS_DIR="${BASE_DIR}/runs"
SSH_KEY="${HOME}/.ssh/id_ed25519"
SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no)
CLUSTER_B_HOST="ubuntu@10.100.2.10"

TIMEOUT_SEC="${REVOCATION_TIMEOUT_SEC:-240}"
MSG_COUNT=180
INTERVAL_MS=1000
RESTORE_AFTER_S=35
BROKER_NODEPORT_IP="10.100.2.11"
BROKER_NODEPORT_PORT="32095"
MESH_BOOTSTRAP="kafka-mesh-bootstrap.kafka.svc.cluster.local:9094"
DUAL_BOOTSTRAP="${MESH_BOOTSTRAP},${BROKER_NODEPORT_IP}:${BROKER_NODEPORT_PORT}"

utc_now() { date -u +%Y-%m-%dT%H:%M:%S.%3NZ; }

CILIUM_POD="$(kubectl -n kube-system get pods -l k8s-app=cilium --field-selector spec.nodeName=cluster-a-worker -o jsonpath='{.items[0].metadata.name}')"
VIP="$(kubectl -n kafka get svc kafka-mesh-bootstrap -o jsonpath='{.spec.clusterIP}')"

count_backends() {
  local raw
  raw="$(kubectl -n kube-system exec "$CILIUM_POD" -c cilium-agent -- cilium-dbg service list 2>/dev/null || true)"
  if [[ -z "$raw" ]]; then
    echo -1
    return 0
  fi
  awk -v vip="${VIP}:9094/TCP" '
    $2==vip {found=1; if ($0 ~ /=>/ && $0 ~ /\(active\)/) c++; next}
    found {if ($2 == "=>") {if ($0 ~ /\(active\)/) c++} else found=0}
    END {print c+0}
  ' <<< "$raw"
}

restore_on_exit() {
  ssh "${SSH_OPTS[@]}" "$CLUSTER_B_HOST" \
    "kubectl -n kube-system scale deploy clustermesh-apiserver --replicas=1 >/dev/null 2>&1 || true" >/dev/null 2>&1 || true
}
trap restore_on_exit EXIT INT TERM

run_one_trial() {
  local run_id="$1"
  local out_dir="${RUNS_DIR}/${run_id}"

  if [[ -f "${out_dir}/DONE" ]]; then
    echo "[$(utc_now)] [SKIP] ${run_id} already complete"
    return 0
  fi
  rm -rf "$out_dir"
  mkdir -p "$out_dir"

  echo ""
  echo "============================================================"
  echo "[$(utc_now)] Starting ${run_id} (count=${MSG_COUNT}, restore_after=${RESTORE_AFTER_S}s)"
  echo "============================================================"

  # 1. Confirm healthy baseline VIP (>=1 active backend)
  local ready_ok=0
  for _ in $(seq 1 90); do
    if [[ "$(count_backends)" -ge 1 ]]; then
      ready_ok=1
      break
    fi
    sleep 2
  done
  if [[ "$ready_ok" -ne 1 ]]; then
    echo "ERROR: VIP ${VIP}:9094 did not recover before ${run_id}" >&2
    return 1
  fi
  echo "[$(utc_now)] Initial VIP ${VIP}:9094 healthy (>=1 backend)."

  # Clean stale files inside kafka-client-a
  kubectl -n kafka exec kafka-client-a -- rm -f /tmp/warm-ready /tmp/rq3-go \
    "/tmp/producer-${run_id}-warm.jsonl" \
    "/tmp/producer-${run_id}-fresh.jsonl" \
    "/tmp/producer-${run_id}-fresh-dual.jsonl"

  # 2. Start WARM producer (3 warmups -> waits for /tmp/rq3-go)
  kubectl -n kafka exec kafka-client-a -- java -jar /tmp/kafka-client-1.0.0.jar \
    --mode producer \
    --role warm \
    --bootstrap "$MESH_BOOTSTRAP" \
    --topic rq3-records \
    --run-id "$run_id" \
    --warmup-count 3 \
    --ready-file /tmp/warm-ready \
    --trigger-file /tmp/rq3-go \
    --trigger-timeout-sec "$((TIMEOUT_SEC + 60))" \
    --count "$MSG_COUNT" \
    --interval-ms "$INTERVAL_MS" \
    --delivery-timeout-ms 30000 \
    --request-timeout-ms 5000 \
    --max-block-ms 900 \
    --ledger "/tmp/producer-${run_id}-warm.jsonl" \
    > "${out_dir}/warm-stdout.log" 2> "${out_dir}/warm-stderr.log" &
  local warm_pid=$!

  local warm_ok=0
  for _ in $(seq 1 60); do
    if kubectl -n kafka exec kafka-client-a -- test -f /tmp/warm-ready 2>/dev/null; then
      warm_ok=1
      break
    fi
    sleep 0.5
  done
  if [[ "$warm_ok" -ne 1 ]]; then
    echo "ERROR: Warm producer failed to become ready for ${run_id}" >&2
    cat "${out_dir}/warm-stderr.log" || true
    kill "$warm_pid" 2>/dev/null || true
    return 1
  fi
  local warm_ready_utc
  warm_ready_utc="$(utc_now)"
  echo "[${warm_ready_utc}] WARM ready. Scaling Cluster B clustermesh-apiserver to 0..."

  # 3. Inject mesh-only fault on Cluster B & poll until VERIFIED_ZERO
  local fault_inject_utc
  fault_inject_utc="$(utc_now)"
  ssh "${SSH_OPTS[@]}" "$CLUSTER_B_HOST" \
    "kubectl -n kube-system scale deploy clustermesh-apiserver --replicas=0 >/dev/null"

  local poll_start revoked_utc revocation_status
  poll_start="$(date +%s)"
  revoked_utc=""
  revocation_status="UNOBSERVED_TIMEOUT"

  while true; do
    local elapsed=$(( $(date +%s) - poll_start ))
    local backends
    backends="$(count_backends)"
    if [[ "$backends" -eq 0 ]]; then
      revoked_utc="$(utc_now)"
      revocation_status="VERIFIED_ZERO"
      echo "[${revoked_utc}] CONFIRMED: ${VIP}:9094 has 0 backends (after ${elapsed}s)."
      break
    fi
    if [[ "$elapsed" -ge "$TIMEOUT_SEC" ]]; then
      revoked_utc="$(utc_now)"
      echo "[${revoked_utc}] TIMEOUT: Revocation unobserved within ${TIMEOUT_SEC}s (backends=${backends})."
      break
    fi
    sleep 1
  done

  local nodeport_ok="false"
  if kubectl -n kafka exec kafka-client-a -- nc -z -w 2 "$BROKER_NODEPORT_IP" "$BROKER_NODEPORT_PORT" 2>/dev/null; then
    nodeport_ok="true"
  fi
  echo "[$(utc_now)] Broker NodePort ${BROKER_NODEPORT_IP}:${BROKER_NODEPORT_PORT} reachable: ${nodeport_ok}"

  if [[ "$revocation_status" != "VERIFIED_ZERO" ]]; then
    kill "$warm_pid" 2>/dev/null || true
    ssh "${SSH_OPTS[@]}" "$CLUSTER_B_HOST" \
      "kubectl -n kube-system scale deploy clustermesh-apiserver --replicas=1 >/dev/null"
    return 1
  fi

  # 4. Trigger WARM and launch FRESH + FRESH-DUAL simultaneously (180 IDs @ 1000ms)
  local trigger_utc
  trigger_utc="$(utc_now)"
  echo "[${trigger_utc}] Triggering WARM + FRESH + FRESH-DUAL (${MSG_COUNT} IDs @ ${INTERVAL_MS}ms)..."
  kubectl -n kafka exec kafka-client-a -- sh -c "date -u +%Y-%m-%dT%H:%M:%SZ > /tmp/rq3-go"

  kubectl -n kafka exec kafka-client-a -- java -jar /tmp/kafka-client-1.0.0.jar \
    --mode producer \
    --role fresh \
    --bootstrap "$MESH_BOOTSTRAP" \
    --topic rq3-records \
    --run-id "$run_id" \
    --count "$MSG_COUNT" \
    --interval-ms "$INTERVAL_MS" \
    --delivery-timeout-ms 30000 \
    --request-timeout-ms 5000 \
    --max-block-ms 900 \
    --ledger "/tmp/producer-${run_id}-fresh.jsonl" \
    > "${out_dir}/fresh-stdout.log" 2> "${out_dir}/fresh-stderr.log" &
  local fresh_pid=$!

  kubectl -n kafka exec kafka-client-a -- java -jar /tmp/kafka-client-1.0.0.jar \
    --mode producer \
    --role fresh-dual \
    --bootstrap "$DUAL_BOOTSTRAP" \
    --topic rq3-records \
    --run-id "$run_id" \
    --count "$MSG_COUNT" \
    --interval-ms "$INTERVAL_MS" \
    --delivery-timeout-ms 30000 \
    --request-timeout-ms 5000 \
    --max-block-ms 900 \
    --ledger "/tmp/producer-${run_id}-fresh-dual.jsonl" \
    > "${out_dir}/fresh-dual-stdout.log" 2> "${out_dir}/fresh-dual-stderr.log" &
  local dual_pid=$!

  # 5. Hold active fault for 35s, then restore ClusterMesh and record exact UTC restore + VIP recovery
  sleep "$RESTORE_AFTER_S"
  local restore_utc
  restore_utc="$(utc_now)"
  echo "[${restore_utc}] Restoring Cluster B clustermesh-apiserver (--replicas=1) while streams continue..."
  ssh "${SSH_OPTS[@]}" "$CLUSTER_B_HOST" \
    "kubectl -n kube-system scale deploy clustermesh-apiserver --replicas=1 >/dev/null"

  local vip_rec_utc="" rec_deadline=$(( $(date +%s) + 180 ))
  while [ "$(date +%s)" -le "$rec_deadline" ]; do
    if [[ "$(count_backends)" -ge 1 ]]; then
      vip_rec_utc="$(utc_now)"
      echo "[${vip_rec_utc}] VIP ${VIP}:9094 recovered (>=1 active backend)."
      break
    fi
    sleep 1
  done

  # 6. Wait for all 3 producer streams to finish
  wait "$warm_pid" || true
  wait "$fresh_pid" || true
  wait "$dual_pid" || true
  local streams_done_utc
  streams_done_utc="$(utc_now)"
  echo "[${streams_done_utc}] All 3 producer streams completed."

  # Copy all 3 producer ledgers out of kafka-client-a
  for role in warm fresh fresh-dual; do
    kubectl -n kafka cp "kafka-client-a:/tmp/producer-${run_id}-${role}.jsonl" \
      "${out_dir}/producer-${run_id}-${role}.jsonl"
  done

  cat "${out_dir}/warm-stdout.log"
  cat "${out_dir}/fresh-stdout.log"
  cat "${out_dir}/fresh-dual-stdout.log"

  # 7. Brief drain + independent consumer validation on Cluster B
  echo "[$(utc_now)] Waiting 10s drain and running kafka-validator-b consumer on Cluster B..."
  sleep 10
  ssh "${SSH_OPTS[@]}" "$CLUSTER_B_HOST" "RUN_ID='${run_id}' bash -s" <<'REMOTE_EOF'
set -euo pipefail
kubectl -n kafka exec kafka-validator-b -- java -jar /tmp/kafka-client-1.0.0.jar \
  --mode consumer \
  --bootstrap fyp-kafka-kafka-bootstrap.kafka.svc.cluster.local:9092 \
  --topic rq3-records \
  --run-id "$RUN_ID" \
  --idle-timeout-sec 15 \
  --ledger "/tmp/consumer-${RUN_ID}.jsonl"
mkdir -p "${HOME}/rq3-strengthening/${RUN_ID}"
kubectl -n kafka cp "kafka-validator-b:/tmp/consumer-${RUN_ID}.jsonl" \
  "${HOME}/rq3-strengthening/${RUN_ID}/consumer-${RUN_ID}.jsonl"
REMOTE_EOF

  scp -q "${SSH_OPTS[@]}" \
    "${CLUSTER_B_HOST}:~/rq3-strengthening/${run_id}/consumer-${run_id}.jsonl" \
    "${out_dir}/consumer-${run_id}.jsonl"

  jq -n \
    --arg run_id "$run_id" \
    --arg rev_status "$revocation_status" \
    --arg warm_ready "$warm_ready_utc" \
    --arg fault_inj "$fault_inject_utc" \
    --arg rev_zero "$revoked_utc" \
    --arg trigger "$trigger_utc" \
    --arg restore "$restore_utc" \
    --arg vip_rec "$vip_rec_utc" \
    --arg done_utc "$streams_done_utc" \
    --arg vip "${VIP}:9094" \
    --arg dual_bs "$DUAL_BOOTSTRAP" \
    --argjson np_ok "$nodeport_ok" \
    --argjson count "$MSG_COUNT" \
    --argjson restore_after "$RESTORE_AFTER_S" '{
      run_id:$run_id, revocation_status:$rev_status,
      count:$count, restore_after_s:$restore_after,
      warm_ready_utc:$warm_ready, fault_inject_utc:$fault_inj,
      revoked_zero_utc:$rev_zero, trigger_utc:$trigger,
      restore_utc:$restore,
      vip_recovered_utc:(if $vip_rec == "" then null else $vip_rec end),
      streams_done_utc:$done_utc,
      broker_nodeport_reachable:$np_ok,
      vip:$vip, dual_bootstrap:$dual_bs
    }' > "${out_dir}/trial-meta.json"

  touch "${out_dir}/DONE"
  echo "[$(utc_now)] === DONE ${run_id} ==="
}

if [[ "$MODE" == "--rehearsal" ]]; then
  run_one_trial "rq3s-rehearsal-01"
  exit 0
fi

for i in $(seq -f "%02g" "$START_NUM" "$END_NUM"); do
  run_one_trial "rq3s-trial-${i}"
done

echo ""
echo "[$(utc_now)] ALL SCHEDULED RQ3 STRENGTHENING TRIALS COMPLETE (${START_NUM}..${END_NUM})!"
