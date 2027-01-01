#!/usr/bin/env bash
set -euo pipefail

OUT_DIR="${HOME}/step9-rogue-ca-evidence/run-$(date -u +%Y%m%d-%H%M%SZ)"
TMP_CERT_DIR="$(mktemp -d)"
POD="deploy/client-step15-ml"
SSH_KEY="${HOME}/.ssh/id_ed25519"
SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no)

mkdir -p "$OUT_DIR"

cleanup() {
  echo "[$(date -u +%H:%M:%SZ)] [CLEANUP] Removing echo-rogue-ca, restoring echo-tls=34, wiping private keys..."
  rm -rf "$TMP_CERT_DIR"
  kubectl -n fyp-mesh exec "$POD" -- rm -f /tmp/snap-rogue-ca.json >/dev/null 2>&1 || true
  ssh "${SSH_OPTS[@]}" ubuntu@10.100.2.10 '
    kubectl -n fyp-mesh delete deploy echo-rogue-ca --ignore-not-found >/dev/null 2>&1 || true
    kubectl -n fyp-mesh delete secret echo-rogue-ca-cert --ignore-not-found >/dev/null 2>&1 || true
    kubectl -n fyp-mesh delete cm echo-rogue-ca-nginx --ignore-not-found >/dev/null 2>&1 || true
    kubectl -n fyp-mesh scale deploy echo-tls --replicas=34 >/dev/null 2>&1 || true
  ' >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "[$(date -u +%H:%M:%SZ)] 1. Generating rogue CA and valid-SAN leaf cert (DNS:echo-tls.fyp-mesh.svc.cluster.local)..."
openssl req -x509 -newkey rsa:2048 -nodes -days 30 \
  -keyout "${TMP_CERT_DIR}/rogue-ca.key" -out "${TMP_CERT_DIR}/rogue-ca.crt" \
  -subj "/CN=rogue-ca" -addext "basicConstraints=critical,CA:TRUE" 2>/dev/null

openssl req -newkey rsa:2048 -nodes \
  -keyout "${TMP_CERT_DIR}/rogue.key" -out "${TMP_CERT_DIR}/rogue.csr" \
  -subj "/CN=echo-tls.fyp-mesh.svc.cluster.local" 2>/dev/null

cat <<'EXT_EOF' > "${TMP_CERT_DIR}/san.ext"
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:echo-tls.fyp-mesh.svc.cluster.local
EXT_EOF

openssl x509 -req -in "${TMP_CERT_DIR}/rogue.csr" \
  -CA "${TMP_CERT_DIR}/rogue-ca.crt" -CAkey "${TMP_CERT_DIR}/rogue-ca.key" \
  -CAcreateserial -days 30 -out "${TMP_CERT_DIR}/rogue.crt" -extfile "${TMP_CERT_DIR}/san.ext" 2>/dev/null

# Save ONLY public cert inspection info for evidence (never archive private keys)
openssl x509 -in "${TMP_CERT_DIR}/rogue.crt" -noout -subject -issuer -ext subjectAltName > "${OUT_DIR}/rogue-cert-info.txt"
cat "${OUT_DIR}/rogue-cert-info.txt"

echo "[$(date -u +%H:%M:%SZ)] 2. Deploying echo-rogue-ca on Cluster B (cluster-b-worker)..."
ROGUE_CRT_B64="$(base64 -w0 "${TMP_CERT_DIR}/rogue.crt")"
ROGUE_KEY_B64="$(base64 -w0 "${TMP_CERT_DIR}/rogue.key")"

ssh "${SSH_OPTS[@]}" ubuntu@10.100.2.10 "ROGUE_CRT_B64='${ROGUE_CRT_B64}' ROGUE_KEY_B64='${ROGUE_KEY_B64}' bash -s" <<'REMOTE_EOF'
set -euo pipefail
cat <<YAML | kubectl apply -f -
apiVersion: v1
kind: Secret
metadata:
  name: echo-rogue-ca-cert
  namespace: fyp-mesh
type: kubernetes.io/tls
data:
  tls.crt: ${ROGUE_CRT_B64}
  tls.key: ${ROGUE_KEY_B64}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: echo-rogue-ca-nginx
  namespace: fyp-mesh
data:
  default.conf: |
    server {
      listen 8443 ssl;
      ssl_certificate /etc/tls/tls.crt;
      ssl_certificate_key /etc/tls/tls.key;
      ssl_protocols TLSv1.3;
      location = /healthz {
        return 200 "ok\n";
      }
      location / {
        return 200 "cluster=cluster-b pod=echo-rogue-ca pod_ip=\$server_addr tls=\$ssl_protocol\n";
      }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: echo-rogue-ca
  namespace: fyp-mesh
spec:
  replicas: 1
  selector:
    matchLabels:
      app: echo-rogue-ca
  template:
    metadata:
      labels:
        app: echo-rogue-ca
        cluster: cluster-b
        role: backend
    spec:
      nodeSelector:
        kubernetes.io/hostname: cluster-b-worker
      containers:
        - name: echo-rogue-ca
          image: nginx:1.27-alpine
          imagePullPolicy: IfNotPresent
          ports:
            - containerPort: 8443
              name: https
          readinessProbe:
            httpGet:
              path: /healthz
              port: 8443
              scheme: HTTPS
            initialDelaySeconds: 2
            periodSeconds: 3
          volumeMounts:
            - name: nginx-conf
              mountPath: /etc/nginx/conf.d
              readOnly: true
            - name: tls-cert
              mountPath: /etc/tls
              readOnly: true
      volumes:
        - name: nginx-conf
          configMap:
            name: echo-rogue-ca-nginx
        - name: tls-cert
          secret:
            secretName: echo-rogue-ca-cert
YAML
kubectl -n fyp-mesh rollout status deploy/echo-rogue-ca --timeout=90s
REMOTE_EOF

ROGUE_IP="$(ssh "${SSH_OPTS[@]}" ubuntu@10.100.2.10 \
  "kubectl -n fyp-mesh get pod -l app=echo-rogue-ca -o jsonpath='{.items[0].status.podIP}'")"
echo "[$(date -u +%H:%M:%SZ)] echo-rogue-ca Ready at Pod IP: ${ROGUE_IP}:8443"

echo "[$(date -u +%H:%M:%SZ)] 3. Removing normal echo-tls path (scaling echo-tls=0) and waiting for 0 backends..."
ssh "${SSH_OPTS[@]}" ubuntu@10.100.2.10 "kubectl -n fyp-mesh scale deploy echo-tls --replicas=0 >/dev/null"

DEADLINE=$(( $(date +%s) + 90 ))
ZERO_OK=false
while [ "$(date +%s)" -le "$DEADLINE" ]; do
  STATE_JSON="$(bash ~/step10-rq1-evidence/check-svc-state.sh echo-tls 2>/dev/null || true)"
  REM="$(jq -r '.remote_count // -1' <<< "$STATE_JSON" 2>/dev/null || echo -1)"
  if [[ "$REM" -eq 0 ]]; then
    echo "$STATE_JSON" > "${OUT_DIR}/echo-tls-zero-state.json"
    ZERO_OK=true
    break
  fi
  sleep 2
done
if ! $ZERO_OK; then
  echo "ERROR: echo-tls did not reach 0 backends within 90s" >&2
  exit 1
fi

echo "[$(date -u +%H:%M:%SZ)] 4. Writing single-pod rogue snapshot and sending 5 cached-retry requests..."
NOW_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
SNAP_JSON="$(jq -nc --arg ts "$NOW_UTC" --arg ep "${ROGUE_IP}:8443" \
  '{service:"echo-tls.fyp-mesh.svc.cluster.local", port:8443, captured_utc:$ts, endpoints:[$ep]}')"
echo "$SNAP_JSON" > "${OUT_DIR}/snap-rogue-ca.json"
kubectl -n fyp-mesh exec -i "$POD" -- sh -c 'cat > /tmp/snap-rogue-ca.json' <<< "$SNAP_JSON"

kubectl -n fyp-mesh exec "$POD" -- /usr/local/bin/fallback-client \
  --run-id "step9-rogue-ca-test" \
  --policy cached-retry \
  --target-url "https://echo-tls.fyp-mesh.svc.cluster.local:8443/" \
  --ca-file /etc/fyp-ca/ca.crt \
  --snapshot-file /tmp/snap-rogue-ca.json \
  --snapshot-ttl=240s \
  --quarantine-ttl=6s \
  --max-fallback-attempts=1 \
  --deadline=1s \
  --count 5 \
  --interval 500ms \
  > "${OUT_DIR}/rogue-ca-cached-retry.jsonl" 2> "${OUT_DIR}/rogue-ca-cached-retry.err"

echo "[$(date -u +%H:%M:%SZ)] 5. Verifying 3 protocol assertions..."
python3 - "${OUT_DIR}/rogue-ca-cached-retry.jsonl" <<'VERIFY_PY'
import json, sys
from pathlib import Path

rows = [json.loads(l) for l in Path(sys.argv[1]).read_text().splitlines() if l.strip()]
assert len(rows) == 5, f"Expected 5 requests, got {len(rows)}"
accepted = sum(1 for r in rows if r.get("success"))
print(f"Total requests : {len(rows)} | Accepted: {accepted}/5")
for r in rows:
    fb_errs = [a.get("error_class") for a in r.get("attempts", []) if a.get("path") == "fallback"]
    print(f"  seq={r['seq']} success={r['success']} attempts={r['attempt_count']} fb_used={r['fallback_used']} fb_errs={fb_errs} skip={r.get('fallback_skip_reason') or '-'} err={r.get('error_class')}")

req1_fb = [a for a in rows[0].get("attempts", []) if a.get("path") == "fallback"]
assert accepted == 0, f"SECURITY FAILURE: {accepted} requests accepted!"
assert req1_fb and req1_fb[0].get("error_class") == "tls_ca_untrusted", f"Expected req1 fallback tls_ca_untrusted, got {req1_fb}"
for r in rows[1:]:
    assert not r.get("fallback_used") and r.get("fallback_skip_reason") == "all_endpoints_quarantined", f"Expected quarantined on seq={r['seq']}, got {r}"

print("\nVERDICT: PASS (0/5 accepted, seq=1 rejected with tls_ca_untrusted, seq=2..5 skipped via quarantine)")
VERIFY_PY

(cd "$OUT_DIR" && sha256sum rogue-ca-cached-retry.jsonl rogue-ca-cached-retry.err snap-rogue-ca.json echo-tls-zero-state.json rogue-cert-info.txt > SHA256SUMS.txt)
echo "[$(date -u +%H:%M:%SZ)] Evidence archived in ${OUT_DIR}"
