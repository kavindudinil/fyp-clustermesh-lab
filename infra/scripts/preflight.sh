#!/usr/bin/env bash
set -euo pipefail

RUN_ID="${1:?runId required}"
GIT_SHA="${2:-unknown}"
IMAGE_DIGEST="${3:-none}"
EVIDENCE_DIR="${4:-$HOME/step6-evidence}"
mkdir -p "$EVIDENCE_DIR"

utc_now() { date -u +%Y-%m-%dT%H:%M:%S.%3NZ; }
mono_ms() { python3 -c 'import time; print(time.monotonic_ns() // 1_000_000)'; }

emit() {
  local phase="$1" name="$2" status="$3" detail="$4" latency_ms="${5:-0}"
  jq -nc \
    --arg type "check" \
    --arg phase "$phase" \
    --arg check "$name" \
    --arg status "$status" \
    --arg detail "$detail" \
    --arg utc "$(utc_now)" \
    --argjson mono_ms "$(mono_ms)" \
    --argjson latency_ms "$latency_ms" \
    '{type:$type,phase:$phase,check:$check,status:$status,detail:$detail,utc:$utc,mono_ms:$mono_ms,latency_ms:$latency_ms}' \
    | sed 's/^/EVENT:/'
}

checks_file=$(mktemp)
trap 'rm -f "$checks_file"' EXIT

passed=0
failed=0
record_check() {
  local name="$1" status="$2" detail="$3" latency_ms="$4"
  jq -nc \
    --arg name "$name" \
    --arg status "$status" \
    --arg detail "$detail" \
    --arg utc "$(utc_now)" \
    --argjson latency_ms "$latency_ms" \
    '{name:$name,status:$status,detail:$detail,utc:$utc,latency_ms:$latency_ms}' >> "$checks_file"
  emit "preflight" "$name" "$status" "$detail" "$latency_ms"
  if [ "$status" = "PASS" ]; then passed=$((passed + 1)); else failed=$((failed + 1)); fi
}

START_UTC="$(utc_now)"
START_MONO="$(mono_ms)"
HOST_NAME="$(hostname)"
NTP_OFFSET="$(chronyc tracking 2>/dev/null | awk -F': ' '/System time/{print $2}' | xargs || echo "unknown")"

# 1. ClusterMesh status
t0="$(mono_ms)"
cm_out=$(cilium clustermesh status --wait=false 2>&1 || true)
t1="$(mono_ms)"
if printf '%s\n' "$cm_out" | grep -q '2/2 connected'; then
  record_check "clustermesh_peering" "PASS" "cluster-b 2/2 nodes connected" "$((t1 - t0))"
else
  record_check "clustermesh_peering" "FAIL" "$(printf '%s' "$cm_out" | tail -n 3 | tr '\n' ' ')" "$((t1 - t0))"
fi

# 2. 34/34 remote echo-tls backends synced on cluster-a-worker
t0="$(mono_ms)"
cilium_pod=$(kubectl -n kube-system get pod -l k8s-app=cilium \
  --field-selector spec.nodeName=cluster-a-worker -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
echo_ip=$(kubectl -n fyp-mesh get svc echo-tls -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
backends_b=""
count_b=0
if [ -n "$cilium_pod" ] && [ -n "$echo_ip" ]; then
  svc_dump=$(kubectl -n kube-system exec "$cilium_pod" -- cilium-dbg service list 2>/dev/null || true)
  backends_b=$(printf '%s\n' "$svc_dump" | awk -v ip="$echo_ip:8443" '
    $0 ~ ip { p=1; print; next }
    p && /=>/ && $0 !~ /ClusterIP|NodePort|LoadBalancer|HostPort/ { print; next }
    p { p=0 }
  ' | grep -oE '=> 10\.20\.[0-9]+\.[0-9]+' | awk '{print $2}' || true)
  count_b=$(printf '%s\n' "$backends_b" | grep -c '^10\.20\.' || true)
fi
t1="$(mono_ms)"
if [ "$count_b" -eq 34 ]; then
  record_check "remote_backends_34" "PASS" "synced=${count_b}/34 active Cluster B endpoints for ${echo_ip}:8443" "$((t1 - t0))"
else
  record_check "remote_backends_34" "FAIL" "synced=${count_b}/34 (expected 34)" "$((t1 - t0))"
fi

# 3. Remote-only echo-tls TLS 1.3 probe
t0="$(mono_ms)"
r_out=$(kubectl -n fyp-mesh exec client-allowed -- \
  curl -sS --max-time 5 --cacert /etc/fyp-ca/ca.crt "https://echo-tls.fyp-mesh.svc.cluster.local:8443/" 2>&1 || true)
t1="$(mono_ms)"
if printf '%s\n' "$r_out" | grep -q 'cluster=cluster-b' && printf '%s\n' "$r_out" | grep -q 'tls=TLSv1.3'; then
  record_check "echo_tls_remote_only" "PASS" "$(printf '%s' "$r_out" | tr '\n' ' ')" "$((t1 - t0))"
else
  record_check "echo_tls_remote_only" "FAIL" "$(printf '%s' "$r_out" | tr '\n' ' ')" "$((t1 - t0))"
fi

# 4. Mixed A/B Global Service (20 TLS probes)
t0="$(mono_ms)"
hits_a=0
hits_b=0
for _ in $(seq 1 20); do
  m_out=$(kubectl -n fyp-mesh exec client-allowed -- \
    curl -sS --max-time 5 --cacert /etc/fyp-ca/ca.crt "https://echo-mixed.fyp-mesh.svc.cluster.local:8443/" 2>&1 || true)
  if printf '%s\n' "$m_out" | grep -q 'cluster=cluster-a'; then hits_a=$((hits_a + 1)); fi
  if printf '%s\n' "$m_out" | grep -q 'cluster=cluster-b'; then hits_b=$((hits_b + 1)); fi
done
t1="$(mono_ms)"
if [ "$hits_a" -ge 1 ] && [ "$hits_b" -ge 1 ]; then
  record_check "echo_mixed_ab" "PASS" "cluster-a=${hits_a}, cluster-b=${hits_b} (20 probes)" "$((t1 - t0))"
else
  record_check "echo_mixed_ab" "FAIL" "cluster-a=${hits_a}, cluster-b=${hits_b} (20 probes)" "$((t1 - t0))"
fi

# 5. Direct-A and Direct-B CA-verified probes
t0="$(mono_ms)"
pod_a_ip=$(kubectl -n fyp-mesh get pod -l app=echo-mixed -o jsonpath='{.items[0].status.podIP}' 2>/dev/null || true)
pod_b_ip=$(printf '%s\n' "$backends_b" | head -n 1 || true)
da_out=""
db_out=""
if [ -n "$pod_a_ip" ]; then
  da_out=$(kubectl -n fyp-mesh exec client-allowed -- \
    curl -sS --max-time 5 --cacert /etc/fyp-ca/ca.crt \
    --resolve "echo-mixed.fyp-mesh.svc.cluster.local:8443:${pod_a_ip}" \
    "https://echo-mixed.fyp-mesh.svc.cluster.local:8443/" 2>&1 || true)
fi
if [ -n "$pod_b_ip" ]; then
  db_out=$(kubectl -n fyp-mesh exec client-allowed -- \
    curl -sS --max-time 5 --cacert /etc/fyp-ca/ca.crt \
    --resolve "echo-tls.fyp-mesh.svc.cluster.local:8443:${pod_b_ip}" \
    "https://echo-tls.fyp-mesh.svc.cluster.local:8443/" 2>&1 || true)
fi
t1="$(mono_ms)"
if printf '%s\n' "$da_out" | grep -q 'cluster=cluster-a' && printf '%s\n' "$db_out" | grep -q 'cluster=cluster-b'; then
  record_check "direct_a_and_b_tls" "PASS" "direct-a=${pod_a_ip} OK; direct-b=${pod_b_ip} OK" "$((t1 - t0))"
else
  record_check "direct_a_and_b_tls" "FAIL" "direct-a=${da_out} | direct-b=${db_out}" "$((t1 - t0))"
fi

# 6. Wrong-server-identity SAN mismatch rejection + reachability control
t0="$(mono_ms)"
set +e
mismatch_out=$(kubectl -n fyp-mesh exec client-allowed -- \
  curl -sS --max-time 5 --cacert /etc/fyp-ca/ca.crt \
  "https://echo-wrong-id.fyp-mesh.svc.cluster.local:8443/" 2>&1)
mismatch_rc=$?
set -e
wrong_svc_ip=$(kubectl -n fyp-mesh get svc echo-wrong-id -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
wrong_pod_ip=""
if [ -n "$cilium_pod" ] && [ -n "$wrong_svc_ip" ]; then
  wrong_pod_ip=$(kubectl -n kube-system exec "$cilium_pod" -- cilium-dbg service list 2>/dev/null \
    | awk -v ip="$wrong_svc_ip:8443" '$0 ~ ip {print; exit}' \
    | grep -oE '10\.20\.[0-9]+\.[0-9]+' | head -n 1 || true)
fi
wrong_ok=""
if [ -n "$wrong_pod_ip" ]; then
  wrong_ok=$(kubectl -n fyp-mesh exec client-allowed -- \
    curl -sS --max-time 5 --cacert /etc/fyp-ca/ca.crt \
    --resolve "wrong-backend.fyp-mesh.svc.cluster.local:8443:${wrong_pod_ip}" \
    "https://wrong-backend.fyp-mesh.svc.cluster.local:8443/" 2>&1 || true)
fi
t1="$(mono_ms)"
if [ "$mismatch_rc" -eq 60 ] && printf '%s\n' "$mismatch_out" | grep -Eqi 'subject name|does not match' \
   && printf '%s\n' "$wrong_ok" | grep -q 'service=echo-wrong-id'; then
  record_check "wrong_server_id_rejection" "PASS" "SAN mismatch rejected (rc=60); control reachable at ${wrong_pod_ip}" "$((t1 - t0))"
else
  record_check "wrong_server_id_rejection" "FAIL" "rc=${mismatch_rc}; control=${wrong_ok}" "$((t1 - t0))"
fi

END_UTC="$(utc_now)"
END_MONO="$(mono_ms)"
OVERALL="PASS"
if [ "$failed" -gt 0 ]; then OVERALL="FAIL"; fi

OUT_FILE="${EVIDENCE_DIR}/${RUN_ID}.json"
jq -n \
  --arg run_id "$RUN_ID" \
  --arg run_type "PREFLIGHT" \
  --arg git_sha "$GIT_SHA" \
  --arg image_digest "$IMAGE_DIGEST" \
  --arg host "$HOST_NAME" \
  --arg ntp_offset "$NTP_OFFSET" \
  --arg started_utc "$START_UTC" \
  --arg finished_utc "$END_UTC" \
  --argjson duration_ms "$((END_MONO - START_MONO))" \
  --arg overall_status "$OVERALL" \
  --argjson passed_count "$passed" \
  --argjson failed_count "$failed" \
  --slurpfile checks "$checks_file" \
  '{run_id:$run_id,run_type:$run_type,git_sha:$git_sha,image_digest:$image_digest,host:$host,ntp_offset:$ntp_offset,started_utc:$started_utc,finished_utc:$finished_utc,duration_ms:$duration_ms,overall_status:$overall_status,passed_count:$passed_count,failed_count:$failed_count,checks:$checks}' \
  > "$OUT_FILE"

jq -nc \
  --arg type "summary" \
  --arg run_id "$RUN_ID" \
  --arg overall_status "$OVERALL" \
  --argjson passed_count "$passed" \
  --argjson failed_count "$failed" \
  --argjson duration_ms "$((END_MONO - START_MONO))" \
  --arg utc "$END_UTC" \
  '{type:$type,run_id:$run_id,overall_status:$overall_status,passed_count:$passed_count,failed_count:$failed_count,duration_ms:$duration_ms,utc:$utc}' \
  | sed 's/^/EVENT:/'

[ "$failed" -eq 0 ]
