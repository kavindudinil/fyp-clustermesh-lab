#!/usr/bin/env bash
set -euo pipefail

RUN_ID="${1:?runId required}"
GIT_SHA="${2:-unknown}"
IMAGE_DIGEST="${3:-none}"
EVIDENCE_DIR="${4:-$HOME/step6-evidence}"
WAIT_SEC="${RESTORE_WAIT_SEC:-90}"
mkdir -p "$EVIDENCE_DIR"

SSH_KEY="${HOME}/.ssh/id_ed25519"
SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no)

utc_now() { date -u +%Y-%m-%dT%H:%M:%S.%3NZ; }
mono_ms() { python3 -c 'import time; print(time.monotonic_ns() // 1_000_000)'; }
emit_step() {
  jq -nc --arg type "step" --arg step "$1" --arg status "$2" --arg detail "$3" --arg utc "$(utc_now)" \
    '{type:$type,step:$step,status:$status,detail:$detail,utc:$utc}' | sed 's/^/EVENT:/'
}

START_UTC="$(utc_now)"
START_MONO="$(mono_ms)"
HOST_NAME="$(hostname)"
NTP_OFFSET="$(chronyc tracking 2>/dev/null | awk -F': ' '/System time/{print $2}' | xargs || echo "unknown")"

tc_a_cp="ok"
ssh "${SSH_OPTS[@]}" ubuntu@10.100.1.10 '
  IFACE=$(ip route get 10.100.2.10 | awk "{for(i=1;i<=NF;i++) if(\$i==\"dev\"){print \$(i+1); exit}}")
  sudo tc qdisc del dev "$IFACE" root 2>/dev/null || true
' >/dev/null 2>&1 || tc_a_cp="skipped"
emit_step "clear_tc_cluster_a_cp" "$tc_a_cp" "Cleared any tc isolation/netem qdisc on cluster-a-cp"

tc_a_worker="ok"
ssh "${SSH_OPTS[@]}" ubuntu@10.100.1.11 '
  IFACE=$(ip route get 10.100.2.10 | awk "{for(i=1;i<=NF;i++) if(\$i==\"dev\"){print \$(i+1); exit}}")
  sudo tc qdisc del dev "$IFACE" root 2>/dev/null || true
' >/dev/null 2>&1 || tc_a_worker="skipped"
emit_step "clear_tc_cluster_a_worker" "$tc_a_worker" "Cleared any tc isolation/netem qdisc on cluster-a-worker"

cluster_b_heal="ok"
ssh "${SSH_OPTS[@]}" ubuntu@10.100.2.10 '
  set -e
  kubectl -n kube-system scale deploy clustermesh-apiserver --replicas=1 >/dev/null
  kubectl -n kube-system rollout status deploy/clustermesh-apiserver --timeout=120s >/dev/null
  kubectl -n fyp-mesh scale deploy echo-tls --replicas=34 >/dev/null
  kubectl -n fyp-mesh rollout status deploy/echo-tls --timeout=120s >/dev/null
' >/dev/null 2>&1 || cluster_b_heal="failed"
emit_step "restore_cluster_b_workloads" "$cluster_b_heal" "Scaled clustermesh-apiserver=1 and echo-tls=34 on cluster-b"
kubectl -n fyp-mesh wait --for=condition=Ready pod/client-allowed pod/client-untrusted --timeout=30s >/dev/null
kubectl -n kafka wait --for=condition=Ready pod/kafka-client-a --timeout=30s >/dev/null 2>&1 || true

cilium_pod=$(kubectl -n kube-system get pod -l k8s-app=cilium \
  --field-selector spec.nodeName=cluster-a-worker -o jsonpath='{.items[0].metadata.name}')
echo_ip=$(kubectl -n fyp-mesh get svc echo-tls -o jsonpath='{.spec.clusterIP}')
kafka_ip=$(kubectl -n kafka get svc kafka-mesh-bootstrap -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)

count_b=0
deadline=$(( $(date +%s) + WAIT_SEC ))
while [ "$(date +%s)" -le "$deadline" ]; do
  count_b=$(kubectl -n kube-system exec "$cilium_pod" -- cilium-dbg service list 2>/dev/null \
    | awk -v ip="$echo_ip:8443" '
        $0 ~ ip { p=1; print; next }
        p && /=>/ && $0 !~ /ClusterIP|NodePort|LoadBalancer|HostPort/ { print; next }
        p { p=0 }
      ' | grep -c '=> 10\.20\.' || true)
  emit_step "sync_poll" "running" "echo-tls remote backends: ${count_b}/34"
  if [ "$count_b" -eq 34 ]; then break; fi
  sleep 3
done

kafka_backends=0
if [ -n "$kafka_ip" ]; then
  kafka_backends=$(kubectl -n kube-system exec "$cilium_pod" -- cilium-dbg service list 2>/dev/null \
    | awk -v ip="$kafka_ip:9094" '
        $0 ~ ip { p=1; print; next }
        p && /=>/ && $0 !~ /ClusterIP|NodePort|LoadBalancer|HostPort/ { print; next }
        p { p=0 }
      ' | grep -c '=> 10\.20\.' || true)
fi

STATUS="PASS"
if [ "$count_b" -ne 34 ] || [ "$cluster_b_heal" != "ok" ]; then STATUS="FAIL"; fi

END_UTC="$(utc_now)"
END_MONO="$(mono_ms)"

OUT_FILE="${EVIDENCE_DIR}/${RUN_ID}.json"
jq -n \
  --arg run_id "$RUN_ID" --arg run_type "RESTORE" --arg git_sha "$GIT_SHA" \
  --arg image_digest "$IMAGE_DIGEST" --arg host "$HOST_NAME" --arg ntp_offset "$NTP_OFFSET" \
  --arg started_utc "$START_UTC" --arg finished_utc "$END_UTC" \
  --argjson duration_ms "$((END_MONO - START_MONO))" --arg overall_status "$STATUS" \
  --argjson synced_backends "$count_b" --argjson kafka_backends "$kafka_backends" \
  --arg tc_a_cp "$tc_a_cp" --arg tc_a_worker "$tc_a_worker" --arg cluster_b_heal "$cluster_b_heal" \
  '{run_id:$run_id,run_type:$run_type,git_sha:$git_sha,image_digest:$image_digest,host:$host,ntp_offset:$ntp_offset,started_utc:$started_utc,finished_utc:$finished_utc,duration_ms:$duration_ms,overall_status:$overall_status,synced_backends:$synced_backends,kafka_backends:$kafka_backends,actions:{tc_a_cp:$tc_a_cp,tc_a_worker:$tc_a_worker,cluster_b_heal:$cluster_b_heal}}' \
  > "$OUT_FILE"

jq -nc --arg type "summary" --arg run_id "$RUN_ID" --arg overall_status "$STATUS" \
  --argjson synced_backends "$count_b" --argjson kafka_backends "$kafka_backends" --arg utc "$END_UTC" \
  '{type:$type,run_id:$run_id,overall_status:$overall_status,synced_backends:$synced_backends,kafka_backends:$kafka_backends,utc:$utc}' \
  | sed 's/^/EVENT:/'

[ "$STATUS" = "PASS" ]
