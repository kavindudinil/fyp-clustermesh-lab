#!/usr/bin/env bash
set -euo pipefail

RUN_ID="${1:?runId required}"
GIT_SHA="${2:-unknown}"
IMAGE_DIGEST="${3:-none}"
EVIDENCE_DIR="${4:-$HOME/step6-evidence}"
TICKS="${REHEARSAL_TICKS:-10}"
mkdir -p "$EVIDENCE_DIR"

utc_now() { date -u +%Y-%m-%dT%H:%M:%S.%3NZ; }
mono_ms() { python3 -c 'import time; print(time.monotonic_ns() // 1_000_000)'; }

START_UTC="$(utc_now)"
START_MONO="$(mono_ms)"
HOST_NAME="$(hostname)"
NTP_OFFSET="$(chronyc tracking 2>/dev/null | awk -F': ' '/System time/{print $2}' | xargs || echo "unknown")"

cilium_pod=$(kubectl -n kube-system get pod -l k8s-app=cilium \
  --field-selector spec.nodeName=cluster-a-worker -o jsonpath='{.items[0].metadata.name}')
echo_ip=$(kubectl -n fyp-mesh get svc echo-tls -o jsonpath='{.spec.clusterIP}')

samples_file=$(mktemp)
trap 'rm -f "$samples_file"' EXIT

ok_total=0
fail_total=0

for i in $(seq 1 "$TICKS"); do
  t0="$(mono_ms)"
  backends_b=$(kubectl -n kube-system exec "$cilium_pod" -- cilium-dbg service list 2>/dev/null \
    | awk -v ip="$echo_ip:8443" '
        $0 ~ ip { p=1; print; next }
        p && /=>/ && $0 !~ /ClusterIP|NodePort|LoadBalancer|HostPort/ { print; next }
        p { p=0 }
      ' | grep -oE '=> 10\.20\.[0-9]+\.[0-9]+' | awk '{print $2}' || true)
  a_eligible=$(printf '%s\n' "$backends_b" | grep -c '^10\.20\.' || true)
  pod_b_ip=$(printf '%s\n' "$backends_b" | head -n 1 || true)

  global_ok=false
  mixed_cluster="none"
  direct_b_ok=false

  g_out=$(kubectl -n fyp-mesh exec client-allowed -- \
    curl -sS --max-time 4 --cacert /etc/fyp-ca/ca.crt "https://echo-tls.fyp-mesh.svc.cluster.local:8443/" 2>/dev/null || true)
  if printf '%s\n' "$g_out" | grep -q 'cluster=cluster-b'; then global_ok=true; fi

  m_out=$(kubectl -n fyp-mesh exec client-allowed -- \
    curl -sS --max-time 4 --cacert /etc/fyp-ca/ca.crt "https://echo-mixed.fyp-mesh.svc.cluster.local:8443/" 2>/dev/null || true)
  if printf '%s\n' "$m_out" | grep -q 'cluster=cluster-a'; then mixed_cluster="cluster-a"; fi
  if printf '%s\n' "$m_out" | grep -q 'cluster=cluster-b'; then mixed_cluster="cluster-b"; fi

  if [ -n "$pod_b_ip" ]; then
    d_out=$(kubectl -n fyp-mesh exec client-allowed -- \
      curl -sS --max-time 4 --cacert /etc/fyp-ca/ca.crt \
      --resolve "echo-tls.fyp-mesh.svc.cluster.local:8443:${pod_b_ip}" \
      "https://echo-tls.fyp-mesh.svc.cluster.local:8443/" 2>/dev/null || true)
    if printf '%s\n' "$d_out" | grep -q 'cluster=cluster-b'; then direct_b_ok=true; fi
  fi

  t1="$(mono_ms)"
  if [ "$global_ok" = true ] && [ "$mixed_cluster" != "none" ] && [ "$direct_b_ok" = true ]; then
    ok_total=$((ok_total + 1))
  else
    fail_total=$((fail_total + 1))
  fi

  sample=$(jq -nc \
    --arg type "sample" \
    --argjson tick "$i" \
    --argjson ticks "$TICKS" \
    --arg utc "$(utc_now)" \
    --argjson elapsed_ms "$((t1 - START_MONO))" \
    --argjson tick_ms "$((t1 - t0))" \
    --argjson a_eligible "$a_eligible" \
    --argjson global_ok "$global_ok" \
    --arg mixed_cluster "$mixed_cluster" \
    --argjson direct_b_ok "$direct_b_ok" \
    '{type:$type,tick:$tick,ticks:$ticks,utc:$utc,elapsed_ms:$elapsed_ms,tick_ms:$tick_ms,a_eligible:$a_eligible,global_ok:$global_ok,mixed_cluster:$mixed_cluster,direct_b_ok:$direct_b_ok}')
  printf '%s\n' "$sample" >> "$samples_file"
  printf 'EVENT:%s\n' "$sample"
  sleep 1
done

END_UTC="$(utc_now)"
END_MONO="$(mono_ms)"
OVERALL="PASS"
if [ "$fail_total" -gt 0 ]; then OVERALL="FAIL"; fi

OUT_FILE="${EVIDENCE_DIR}/${RUN_ID}.json"
jq -n \
  --arg run_id "$RUN_ID" \
  --arg run_type "REHEARSAL" \
  --arg git_sha "$GIT_SHA" \
  --arg image_digest "$IMAGE_DIGEST" \
  --arg host "$HOST_NAME" \
  --arg ntp_offset "$NTP_OFFSET" \
  --arg started_utc "$START_UTC" \
  --arg finished_utc "$END_UTC" \
  --argjson duration_ms "$((END_MONO - START_MONO))" \
  --arg overall_status "$OVERALL" \
  --argjson passed_count "$ok_total" \
  --argjson failed_count "$fail_total" \
  --slurpfile samples "$samples_file" \
  '{run_id:$run_id,run_type:$run_type,git_sha:$git_sha,image_digest:$image_digest,host:$host,ntp_offset:$ntp_offset,started_utc:$started_utc,finished_utc:$finished_utc,duration_ms:$duration_ms,overall_status:$overall_status,passed_count:$passed_count,failed_count:$failed_count,samples:$samples}' \
  > "$OUT_FILE"

jq -nc \
  --arg type "summary" \
  --arg run_id "$RUN_ID" \
  --arg overall_status "$OVERALL" \
  --argjson passed_count "$ok_total" \
  --argjson failed_count "$fail_total" \
  --argjson duration_ms "$((END_MONO - START_MONO))" \
  --arg utc "$END_UTC" \
  '{type:$type,run_id:$run_id,overall_status:$overall_status,passed_count:$passed_count,failed_count:$failed_count,duration_ms:$duration_ms,utc:$utc}' \
  | sed 's/^/EVENT:/'

[ "$fail_total" -eq 0 ]
