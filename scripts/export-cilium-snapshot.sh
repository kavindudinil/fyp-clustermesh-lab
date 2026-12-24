#!/usr/bin/env bash
set -euo pipefail

NAMESPACE="${NAMESPACE:-fyp-mesh}"
SERVICE="${SERVICE:-echo-tls}"
PORT="${PORT:-8443}"
WORKER_NODE="${WORKER_NODE:-cluster-a-worker}"
OUT_FILE="${1:-/tmp/echo-tls-snapshot.json}"
REMOTE_PREFIX="${REMOTE_PREFIX:-10.20.}"

CILIUM_POD="$(kubectl -n kube-system get pod -l k8s-app=cilium \
  --field-selector "spec.nodeName=${WORKER_NODE}" \
  -o jsonpath='{.items[0].metadata.name}')"
SVC_IP="$(kubectl -n "$NAMESPACE" get svc "$SERVICE" -o jsonpath='{.spec.clusterIP}')"
CAPTURED_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"

RAW_LIST="$(kubectl -n kube-system exec "$CILIUM_POD" -- cilium-dbg service list 2>/dev/null)"

ENDPOINTS_JSON="$(printf '%s\n' "$RAW_LIST" | awk -v vip="${SVC_IP}:${PORT}/" -v pfx="$REMOTE_PREFIX" '
  index($0, vip) > 0 {
    in_svc = 1
    if ($0 ~ /\(active\)/ && match($0, /=> [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+/)) {
      ep = substr($0, RSTART + 3, RLENGTH - 3)
      if (index(ep, pfx) == 1) print ep
    }
    next
  }
  in_svc && /=>/ && $0 !~ /ClusterIP|NodePort|LoadBalancer|HostPort/ {
    if ($0 ~ /\(active\)/ && match($0, /=> [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+/)) {
      ep = substr($0, RSTART + 3, RLENGTH - 3)
      if (index(ep, pfx) == 1) print ep
    }
    next
  }
  in_svc { in_svc = 0 }
' | sort -u | jq -R . | jq -s .)"

TMP_FILE="${OUT_FILE}.tmp.$$"
jq -n \
  --arg service "${SERVICE}.${NAMESPACE}.svc.cluster.local" \
  --argjson port "$PORT" \
  --arg captured_utc "$CAPTURED_UTC" \
  --argjson endpoints "$ENDPOINTS_JSON" \
  '{service: $service, port: $port, captured_utc: $captured_utc, endpoints: $endpoints}' \
  > "$TMP_FILE"
mv -f "$TMP_FILE" "$OUT_FILE"

COUNT="$(jq '.endpoints | length' "$OUT_FILE")"
echo "exported ${COUNT} active endpoints for ${SERVICE} -> ${OUT_FILE} (${CAPTURED_UTC})"