#!/usr/bin/env bash
set -euo pipefail

PHASE="${1:-baseline}"
COUNT="${2:-30}"
OUT=~/step10-c3-evidence/"rtt-${PHASE}.json"

POD_IP="$(~/step10-evidence/check-echo-tls-state.sh | jq -r '.endpoints[0]' | cut -d: -f1)"
if [[ -z "$POD_IP" || "$POD_IP" == "null" ]]; then
  echo "ERROR: could not resolve a healthy Cluster B pod IP" >&2
  exit 1
fi

TS="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
RAW="$(kubectl -n fyp-mesh exec client-allowed -- sh -c "
for i in \$(seq 1 ${COUNT}); do
  curl -sk --cacert /etc/fyp-ca/ca.crt --resolve echo-tls.fyp-mesh.svc.cluster.local:8443:${POD_IP} \
    -o /dev/null -w '%{time_connect} %{time_appconnect} %{time_total}\n' \
    https://echo-tls.fyp-mesh.svc.cluster.local:8443/
done")"

python3 - "$PHASE" "$TS" "$POD_IP" "$OUT" <<PY
import json, statistics, sys
from pathlib import Path

phase, ts, pod_ip, out_path = sys.argv[1:5]
lines = [l.strip() for l in """${RAW}""".splitlines() if l.strip()]
tcp_ms, tls_ms, tot_ms = [], [], []
for l in lines:
    c, a, t = map(float, l.split())
    tcp_ms.append(round(c * 1000.0, 3))
    tls_ms.append(round(a * 1000.0, 3))
    tot_ms.append(round(t * 1000.0, 3))

def pct(vals, p):
    s = sorted(vals)
    return s[min(len(s)-1, int(round((p/100.0)*(len(s)-1))))]

res = {
    "phase": phase,
    "captured_utc": ts,
    "target_pod_ip": pod_ip,
    "samples": len(tcp_ms),
    "tcp_rtt_ms": {"mean": round(statistics.mean(tcp_ms), 3), "p50": pct(tcp_ms, 50), "p95": pct(tcp_ms, 95), "min": min(tcp_ms), "max": max(tcp_ms)},
    "tls_handshake_ms": {"mean": round(statistics.mean(tls_ms), 3), "p50": pct(tls_ms, 50), "p95": pct(tls_ms, 95)},
    "http_total_ms": {"mean": round(statistics.mean(tot_ms), 3), "p50": pct(tot_ms, 50), "p95": pct(tot_ms, 95)},
}
Path(out_path).write_text(json.dumps(res, indent=2) + "\n")
print(json.dumps(res, indent=2))
PY
