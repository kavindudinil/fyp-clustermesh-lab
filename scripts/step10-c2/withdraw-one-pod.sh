#!/usr/bin/env bash
set -euo pipefail

TRIAL_ID="${1:-manual}"
BEFORE="$(kubectl -n fyp-mesh get pods -l app=echo-tls -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.podIP}{"\n"}{end}' | sort)"
BEFORE_CNT="$(grep -c . <<< "$BEFORE")"
if [[ "$BEFORE_CNT" -ne 34 ]]; then
  echo "ERROR: expected 34 echo-tls pods before withdrawal, found ${BEFORE_CNT}" >&2
  exit 1
fi

SCALE_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
kubectl -n fyp-mesh scale deployment echo-tls --replicas=33

# Wait until exactly 33 pods remain
for _ in $(seq 1 30); do
  NOW_CNT="$(kubectl -n fyp-mesh get pods -l app=echo-tls --no-headers | wc -l)"
  if [[ "$NOW_CNT" -eq 33 ]]; then
    break
  fi
  sleep 1
done

AFTER="$(kubectl -n fyp-mesh get pods -l app=echo-tls -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.podIP}{"\n"}{end}' | sort)"
DONE_UTC="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
REMOVED="$(comm -23 <(printf '%s\n' "$BEFORE") <(printf '%s\n' "$AFTER") | head -n 1)"
POD_NAME="$(awk '{print $1}' <<< "$REMOVED")"
POD_IP="$(awk '{print $2}' <<< "$REMOVED")"

jq -nc \
  --arg trial "$TRIAL_ID" \
  --arg scale_utc "$SCALE_UTC" \
  --arg done_utc "$DONE_UTC" \
  --arg pod "$POD_NAME" \
  --arg ip "$POD_IP" \
  '{trial_id:$trial, event:"withdraw_34_to_33", scale_utc:$scale_utc, terminated_utc:$done_utc, withdrawn_pod:$pod, withdrawn_ip:$ip}' \
  | tee -a ~/step10-c2-b-events.jsonl
