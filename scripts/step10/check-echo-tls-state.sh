#!/usr/bin/env bash
set -euo pipefail

OUT_JSON="${1:-}"
TS="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"

VIP="$(kubectl -n fyp-mesh get svc echo-tls -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)"
CILIUM_WORKER="$(kubectl -n kube-system get pod -l k8s-app=cilium \
  --field-selector spec.nodeName=cluster-a-worker -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"

if [[ -z "$VIP" || -z "$CILIUM_WORKER" ]]; then
  jq -n --arg ts "$TS" --arg vip "$VIP" --arg pod "$CILIUM_WORKER" \
    '{captured_utc:$ts, state:"SCRAPE_ERROR", vip:$vip, cilium_pod:$pod, active_count:-1, endpoints:[]}'
  exit 2
fi

if ! RAW="$(kubectl -n kube-system exec "$CILIUM_WORKER" -- cilium-dbg service list 2>/dev/null)"; then
  jq -n --arg ts "$TS" --arg vip "$VIP" --arg pod "$CILIUM_WORKER" \
    '{captured_utc:$ts, state:"SCRAPE_ERROR", vip:$vip, cilium_pod:$pod, active_count:-1, endpoints:[]}'
  exit 2
fi

if ! grep -Fq "${VIP}:8443/" <<< "$RAW"; then
  jq -n --arg ts "$TS" --arg vip "$VIP" --arg pod "$CILIUM_WORKER" \
    '{captured_utc:$ts, state:"VIP_MISSING", vip:$vip, cilium_pod:$pod, active_count:-1, endpoints:[]}'
  exit 3
fi

EPS_JSON="$(awk -v vip="${VIP}:8443/" '
  /^[0-9]+[[:space:]]/ { in_svc=0 }
  index($0, vip) > 0 { in_svc=1 }
  in_svc && /active/ && match($0, /=> 10\.20\.[0-9]+\.[0-9]+:8443/) {
    print substr($0, RSTART+3, RLENGTH-3)
  }
' <<< "$RAW" | sort -u | jq -R . | jq -s .)"

CNT="$(jq 'length' <<< "$EPS_JSON")"
STATE="HEALTHY"
if [[ "$CNT" -eq 0 ]]; then
  STATE="VERIFIED_ZERO"
fi

PAYLOAD="$(jq -n --arg ts "$TS" --arg state "$STATE" --arg vip "$VIP" \
  --argjson cnt "$CNT" --argjson eps "$EPS_JSON" '{
  service: "echo-tls.fyp-mesh.svc.cluster.local",
  vip: $vip,
  port: 8443,
  captured_utc: $ts,
  state: $state,
  active_count: $cnt,
  endpoints: $eps
}')"

if [[ -n "$OUT_JSON" ]]; then
  printf '%s\n' "$PAYLOAD" > "${OUT_JSON}.tmp.$$"
  mv -f "${OUT_JSON}.tmp.$$" "$OUT_JSON"
fi

printf '%s\n' "$PAYLOAD"
