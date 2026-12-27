#!/usr/bin/env bash
set -euo pipefail

RUN_ID="${1:?runId required}"
GIT_SHA="${2:-unknown}"
IMAGE_DIGEST="${3:-none}"
EVIDENCE_DIR="${4:-$HOME/step6-evidence}"
TICKS="${REHEARSAL_TICKS:-10}"
REVOCATION_WAIT_SEC="${REVOCATION_WAIT_SEC:-60}"
mkdir -p "$EVIDENCE_DIR"

SSH_KEY="${HOME}/.ssh/id_ed25519"
SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no)

utc_now() { date -u +%Y-%m-%dT%H:%M:%S.%3NZ; }
mono_ms() { python3 -c 'import time; print(time.monotonic_ns() // 1_000_000)'; }
emit_event() { printf 'EVENT:%s\n' "$1"; }

set_isolation() {
  local action="$1"
  for host in 10.100.1.10 10.100.1.11; do
    ssh "${SSH_OPTS[@]}" "ubuntu@${host}" "ACTION='${action}' bash -s" <<'EOF' >/dev/null 2>&1 || true
set -e
IFACE="$(ip route get 10.100.2.10 | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')"
if [ "$ACTION" = "apply" ]; then
  sudo tc qdisc del dev "$IFACE" root 2>/dev/null || true
  sudo tc qdisc add dev "$IFACE" root handle 1: prio bands 3 priomap 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
  sudo tc qdisc add dev "$IFACE" parent 1:3 handle 30: netem loss 100%
  sudo tc filter add dev "$IFACE" protocol ip parent 1:0 prio 1 u32 match ip dst 10.100.2.0/24 flowid 1:3
else
  sudo tc qdisc del dev "$IFACE" root 2>/dev/null || true
fi
EOF
  done
}

cleanup() {
  set_isolation restore
  ssh "${SSH_OPTS[@]}" ubuntu@10.100.2.10 'kubectl -n kube-system scale deploy clustermesh-apiserver --replicas=1 >/dev/null 2>&1 && kubectl -n kube-system rollout status deploy/clustermesh-apiserver --timeout=120s >/dev/null 2>&1 || true' >/dev/null 2>&1 || true
}
trap cleanup EXIT

START_UTC="$(utc_now)"; START_MONO="$(mono_ms)"
HOST_NAME="$(hostname)"
NTP_OFFSET="$(chronyc tracking 2>/dev/null | awk -F': ' '/System time/{print $2}' | xargs || echo "unknown")"
cilium_pod=$(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=cluster-a-worker -o jsonpath='{.items[0].metadata.name}')
echo_ip=$(kubectl -n fyp-mesh get svc echo-tls -o jsonpath='{.spec.clusterIP}')
kafka_ip=$(kubectl -n kafka get svc kafka-mesh-bootstrap -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)

count_remote_backends() {
  local svc_ip="$1" port="$2"
  kubectl -n kube-system exec "$cilium_pod" -- cilium-dbg service list 2>/dev/null \
    | awk -v ip="${svc_ip}:${port}" '$0 ~ ip { p=1; print; next } p && /=>/ && $0 !~ /ClusterIP|NodePort|LoadBalancer|HostPort/ { print; next } p { p=0 }' \
    | grep -c '=> 10\.20\.' || true
}

set_isolation apply
emit_event "$(jq -nc --arg type "step" --arg step "partition_injected" --arg utc "$(utc_now)" '{type:$type,step:$step,detail:"tc netem 100% drop to 10.100.2.0/24 applied on cluster-a-cp and cluster-a-worker",utc:$utc}')"

revoked=false; revocation_ms=0; revocation_status="revocation not observed"
deadline=$(( $(date +%s) + REVOCATION_WAIT_SEC ))
while [ "$(date +%s)" -le "$deadline" ]; do
  g_probe=$(kubectl -n fyp-mesh exec client-allowed -- curl -sS --max-time 2 --cacert /etc/fyp-ca/ca.crt "https://echo-tls.fyp-mesh.svc.cluster.local:8443/" 2>/dev/null || true)
  if ! printf '%s\n' "$g_probe" | grep -q 'cluster=cluster-b'; then
    revoked=true; revocation_ms=$(( $(mono_ms) - START_MONO )); revocation_status="confirmed"; break
  fi
  sleep 2
done
emit_event "$(jq -nc --arg type "step" --arg step "revocation_gate" --arg status "$revocation_status" --argjson revoked "$revoked" --argjson elapsed_ms "$revocation_ms" --arg utc "$(utc_now)" '{type:$type,step:$step,status:$status,revoked:$revoked,elapsed_ms:$elapsed_ms,utc:$utc}')"
samples_file=$(mktemp); trap 'rm -f "$samples_file"; cleanup' EXIT
ok_total=0; fail_total=0

for i in $(seq 1 "$TICKS"); do
  t0="$(mono_ms)"
  a_eligible=$(count_remote_backends "$echo_ip" "8443")
  kafka_eligible=0
  [ -n "$kafka_ip" ] && kafka_eligible=$(count_remote_backends "$kafka_ip" "9094")

  g_out=$(kubectl -n fyp-mesh exec client-allowed -- curl -sS --max-time 3 --cacert /etc/fyp-ca/ca.crt "https://echo-tls.fyp-mesh.svc.cluster.local:8443/" 2>/dev/null || true)
  global_ok=false; printf '%s\n' "$g_out" | grep -q 'cluster=cluster-b' && global_ok=true

  m_out=$(kubectl -n fyp-mesh exec client-allowed -- curl -sS --max-time 3 --cacert /etc/fyp-ca/ca.crt "https://echo-mixed.fyp-mesh.svc.cluster.local:8443/" 2>/dev/null || true)
  mixed_cluster="none"
  printf '%s\n' "$m_out" | grep -q 'cluster=cluster-a' && mixed_cluster="cluster-a"
  printf '%s\n' "$m_out" | grep -q 'cluster=cluster-b' && mixed_cluster="cluster-b"

  kafka_tcp_ok=false
  if [ -n "$kafka_ip" ] && kubectl -n kafka exec kafka-client-a -- nc -z -w 2 "$kafka_ip" 9094 >/dev/null 2>&1; then
    kafka_tcp_ok=true
  fi

  t1="$(mono_ms)"
  if [ "$revoked" = true ] && [ "$global_ok" = false ] && { [ "$mixed_cluster" = "cluster-a" ] || [ "$mixed_cluster" = "none" ]; }; then
    ok_total=$((ok_total + 1))
  else
    fail_total=$((fail_total + 1))
  fi

  sample=$(jq -nc --arg type "sample" --argjson tick "$i" --argjson ticks "$TICKS" --arg utc "$(utc_now)" \
    --argjson elapsed_ms "$((t1 - START_MONO))" --argjson tick_ms "$((t1 - t0))" \
    --argjson a_eligible "$a_eligible" --argjson kafka_eligible "$kafka_eligible" \
    --argjson global_ok "$global_ok" --arg mixed_cluster "$mixed_cluster" --argjson kafka_tcp_ok "$kafka_tcp_ok" \
    '{type:$type,tick:$tick,ticks:$ticks,utc:$utc,elapsed_ms:$elapsed_ms,tick_ms:$tick_ms,a_eligible:$a_eligible,kafka_eligible:$kafka_eligible,global_ok:$global_ok,mixed_cluster:$mixed_cluster,kafka_tcp_ok:$kafka_tcp_ok}')
  printf '%s\n' "$sample" >> "$samples_file"; emit_event "$sample"
  sleep 1
done

cleanup
recovered_backends=0
for _ in $(seq 1 30); do
  recovered_backends=$(count_remote_backends "$echo_ip" "8443")
  [ "$recovered_backends" -eq 34 ] && break
  sleep 3
done

OVERALL="PASS"
if [ "$revoked" != true ] || [ "$fail_total" -gt 0 ] || [ "$recovered_backends" -ne 34 ]; then OVERALL="FAIL"; fi

END_UTC="$(utc_now)"; END_MONO="$(mono_ms)"
jq -n --arg run_id "$RUN_ID" --arg run_type "REHEARSAL" --arg git_sha "$GIT_SHA" --arg image_digest "$IMAGE_DIGEST" \
  --arg host "$HOST_NAME" --arg ntp_offset "$NTP_OFFSET" --arg started_utc "$START_UTC" --arg finished_utc "$END_UTC" \
  --argjson duration_ms "$((END_MONO - START_MONO))" --arg overall_status "$OVERALL" \
  --arg revocation_status "$revocation_status" --argjson revocation_ms "$revocation_ms" \
  --argjson passed_count "$ok_total" --argjson failed_count "$fail_total" --argjson recovered_backends "$recovered_backends" \
  --slurpfile samples "$samples_file" \
  '{run_id:$run_id,run_type:$run_type,git_sha:$git_sha,image_digest:$image_digest,host:$host,ntp_offset:$ntp_offset,started_utc:$started_utc,finished_utc:$finished_utc,duration_ms:$duration_ms,overall_status:$overall_status,revocation_status:$revocation_status,revocation_ms:$revocation_ms,passed_count:$passed_count,failed_count:$failed_count,recovered_backends:$recovered_backends,samples:$samples}' \
  > "${EVIDENCE_DIR}/${RUN_ID}.json"

emit_event "$(jq -nc --arg type "summary" --arg run_id "$RUN_ID" --arg overall_status "$OVERALL" --arg revocation_status "$revocation_status" --argjson recovered_backends "$recovered_backends" --arg utc "$END_UTC" '{type:$type,run_id:$run_id,overall_status:$overall_status,revocation_status:$revocation_status,recovered_backends:$recovered_backends,utc:$utc}')"
[ "$OVERALL" = "PASS" ]
