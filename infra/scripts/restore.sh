#!/usr/bin/env bash
set -euo pipefail

RUN_ID="${1:?runId required}"
GIT_SHA="${2:-unknown}"
IMAGE_DIGEST="${3:-none}"
EVIDENCE_DIR="${4:-$HOME/step6-evidence}"
mkdir -p "$EVIDENCE_DIR"

utc_now() { date -u +%Y-%m-%dT%H:%M:%S.%3NZ; }
mono_ms() { python3 -c 'import time; print(time.monotonic_ns() // 1_000_000)'; }

START_UTC="$(utc_now)"
START_MONO="$(mono_ms)"
HOST_NAME="$(hostname)"
NTP_OFFSET="$(chronyc tracking 2>/dev/null | awk -F': ' '/System time/{print $2}' | xargs || echo "unknown")"

kubectl -n fyp-mesh wait --for=condition=Ready pod/client-allowed pod/client-untrusted --timeout=30s >/dev/null
cilium_pod=$(kubectl -n kube-system get pod -l k8s-app=cilium \
  --field-selector spec.nodeName=cluster-a-worker -o jsonpath='{.items[0].metadata.name}')
echo_ip=$(kubectl -n fyp-mesh get svc echo-tls -o jsonpath='{.spec.clusterIP}')
count_b=$(kubectl -n kube-system exec "$cilium_pod" -- cilium-dbg service list 2>/dev/null \
  | awk -v ip="$echo_ip:8443" '
      $0 ~ ip { p=1; print; next }
      p && /=>/ && $0 !~ /ClusterIP|NodePort|LoadBalancer|HostPort/ { print; next }
      p { p=0 }
    ' | grep -c '=> 10\.20\.' || true)

STATUS="PASS"
if [ "$count_b" -ne 34 ]; then STATUS="FAIL"; fi

END_UTC="$(utc_now)"
END_MONO="$(mono_ms)"

OUT_FILE="${EVIDENCE_DIR}/${RUN_ID}.json"
jq -n \
  --arg run_id "$RUN_ID" \
  --arg run_type "RESTORE" \
  --arg git_sha "$GIT_SHA" \
  --arg image_digest "$IMAGE_DIGEST" \
  --arg host "$HOST_NAME" \
  --arg ntp_offset "$NTP_OFFSET" \
  --arg started_utc "$START_UTC" \
  --arg finished_utc "$END_UTC" \
  --argjson duration_ms "$((END_MONO - START_MONO))" \
  --arg overall_status "$STATUS" \
  --argjson synced_backends "$count_b" \
  '{run_id:$run_id,run_type:$run_type,git_sha:$git_sha,image_digest:$image_digest,host:$host,ntp_offset:$ntp_offset,started_utc:$started_utc,finished_utc:$finished_utc,duration_ms:$duration_ms,overall_status:$overall_status,synced_backends:$synced_backends}' \
  > "$OUT_FILE"

jq -nc \
  --arg type "summary" \
  --arg run_id "$RUN_ID" \
  --arg overall_status "$STATUS" \
  --argjson synced_backends "$count_b" \
  --arg utc "$END_UTC" \
  '{type:$type,run_id:$run_id,overall_status:$overall_status,synced_backends:$synced_backends,utc:$utc}' \
  | sed 's/^/EVENT:/'

[ "$STATUS" = "PASS" ]
