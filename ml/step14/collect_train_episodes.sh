#!/usr/bin/env bash
set -euo pipefail

EPISODE_ID="${1:?usage: collect_train_episodes.sh <train-id> <mesh|churn|fullb>}"
MODE="${2:?mode required: mesh|churn|fullb}"
BASE_DIR="${HOME}/step14-train-evidence"
DIR="${BASE_DIR}/${EPISODE_ID}"
REV_WAIT_SEC="${REV_WAIT_SEC:-240}"

if [[ -e "$DIR" ]]; then
  echo "ERROR: ${DIR} already exists" >&2
  exit 1
fi
mkdir -p "$DIR"

SSH_KEY="${HOME}/.ssh/id_ed25519"
SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no)

set_tc_drop() {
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
  set_tc_drop restore
  ssh "${SSH_OPTS[@]}" ubuntu@10.100.2.10 '
    kubectl -n kube-system scale deploy clustermesh-apiserver --replicas=1 >/dev/null 2>&1 || true
    kubectl -n fyp-mesh scale deploy echo-tls --replicas=34 >/dev/null 2>&1 || true
  ' >/dev/null 2>&1 || true
  kubectl -n fyp-mesh exec client-allowed -- rm -f /tmp/snap-step14-train.json >/dev/null 2>&1 || true
}
trap cleanup EXIT

~/step10-evidence/check-echo-tls-state.sh "${DIR}/snap-pre.json" >/dev/null
INIT_CNT="$(jq '.active_count' "${DIR}/snap-pre.json")"
if [[ "$INIT_CNT" -ne 34 ]]; then
  echo "ERROR: expected 34/34 echo-tls backends before episode, got ${INIT_CNT}" >&2
  exit 1
fi
kubectl -n fyp-mesh exec -i client-allowed -- sh -c 'cat > /tmp/snap-step14-train.json' < "${DIR}/snap-pre.json"

START_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
ssh "${SSH_OPTS[@]}" ubuntu@10.100.2.10 'kubectl -n kube-system scale deploy clustermesh-apiserver --replicas=0 >/dev/null'

REVOKED=false
DEADLINE=$(( $(date +%s) + REV_WAIT_SEC ))
while [ "$(date +%s)" -le "$DEADLINE" ]; do
  ~/step10-evidence/check-echo-tls-state.sh "${DIR}/snap-poll.json" >/dev/null
  CNT="$(jq '.active_count' "${DIR}/snap-poll.json")"
  if [[ "$CNT" -eq 0 ]]; then
    REVOKED=true
    break
  fi
  sleep 3
done

if [[ "$REVOKED" != true ]]; then
  echo "ERROR: revocation not observed within ${REV_WAIT_SEC}s (check clustermesh-cache-ttl)" >&2
  exit 1
fi

REVOKED_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
COUNT=160
if [[ "$MODE" == "churn" ]]; then
  ssh "${SSH_OPTS[@]}" ubuntu@10.100.2.10 'kubectl -n fyp-mesh scale deploy echo-tls --replicas=33 >/dev/null'
  sleep 5
elif [[ "$MODE" == "fullb" ]]; then
  set_tc_drop apply
  COUNT=100
fi

kubectl -n fyp-mesh exec client-allowed -- /tmp/fallback-client \
  --run-id "step14-${EPISODE_ID}" \
  --policy cached-retry \
  --target-url https://echo-tls.fyp-mesh.svc.cluster.local:8443/ \
  --ca-file /etc/fyp-ca/ca.crt \
  --deadline=1s \
  --count "$COUNT" \
  --interval 500ms \
  --snapshot-file /tmp/snap-step14-train.json \
  --snapshot-ttl=600s \
  --quarantine-ttl=6s \
  --max-fallback-attempts=1 \
  > "${DIR}/cached-retry.jsonl" 2> "${DIR}/cached-retry.err"

END_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
jq -n --arg episode_id "$EPISODE_ID" --arg mode "$MODE" --arg start_utc "$START_UTC" \
  --arg revoked_utc "$REVOKED_UTC" --arg end_utc "$END_UTC" --argjson count "$COUNT" \
  '{episode_id:$episode_id,mode:$mode,start_utc:$start_utc,revoked_utc:$revoked_utc,end_utc:$end_utc,count:$count}' \
  > "${DIR}/episode-meta.json"

cleanup
for _ in $(seq 1 40); do
  ~/step10-evidence/check-echo-tls-state.sh "${DIR}/snap-post.json" >/dev/null
  if [[ "$(jq '.active_count' "${DIR}/snap-post.json")" -eq 34 ]]; then
    echo "[OK] ${EPISODE_ID} (${MODE}) complete and recovered 34/34"
    exit 0
  fi
  sleep 3
done
echo "ERROR: did not recover 34/34 after ${EPISODE_ID}" >&2
exit 1
