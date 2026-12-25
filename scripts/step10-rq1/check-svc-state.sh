#!/usr/bin/env bash
set -euo pipefail

SVC="${1:-echo-tls}"
case "$SVC" in
  echo-tls)   VIP="10.11.188.28" ;;
  echo-mixed) VIP="10.11.234.141" ;;
  *) echo "Unknown svc: $SVC" >&2; exit 1 ;;
esac

TS="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
CILIUM_POD="$(kubectl -n kube-system get pods -l k8s-app=cilium --field-selector spec.nodeName=cluster-a-worker -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
if [[ -z "$CILIUM_POD" ]]; then
  echo "{\"captured_utc\":\"$TS\",\"svc\":\"$SVC\",\"vip\":\"$VIP\",\"state\":\"SCRAPE_ERROR\",\"local_count\":0,\"remote_count\":0,\"total_count\":0}"
  exit 2
fi

set +e
RAW="$(kubectl -n kube-system exec "$CILIUM_POD" -c cilium-agent -- cilium service list 2>/dev/null)"
RC=$?
set -e
if [[ $RC -ne 0 || -z "$RAW" ]]; then
  echo "{\"captured_utc\":\"$TS\",\"svc\":\"$SVC\",\"vip\":\"$VIP\",\"state\":\"SCRAPE_ERROR\",\"local_count\":0,\"remote_count\":0,\"total_count\":0}"
  exit 2
fi

python3 - "$TS" "$SVC" "$VIP" <<PY
import json, re, sys
ts, svc, vip = sys.argv[1:4]
lines = """${RAW}""".splitlines()
found, eps = False, []
for line in lines:
    if not found:
        if f"{vip}:8443/TCP" in line:
            found = True
            m = re.search(r"=>\s+([0-9.]+:8443)/TCP\s+\(active\)", line)
            if m: eps.append(m.group(1))
    else:
        if line and not line[0].isspace():
            break
        m = re.search(r"=>\s+([0-9.]+:8443)/TCP\s+\(active\)", line)
        if m: eps.append(m.group(1))

if not found:
    print(json.dumps({"captured_utc": ts, "svc": svc, "vip": vip, "state": "VIP_MISSING", "local_count": 0, "remote_count": 0, "total_count": 0}))
    sys.exit(1)

loc = [e for e in eps if e.startswith("10.10.")]
rem = [e for e in eps if e.startswith("10.20.")]
state = "HEALTHY" if len(rem) > 0 else "REMOTE_REVOKED"
print(json.dumps({"captured_utc": ts, "svc": svc, "vip": vip, "state": state, "local_count": len(loc), "remote_count": len(rem), "total_count": len(eps), "endpoints": eps}))
PY
