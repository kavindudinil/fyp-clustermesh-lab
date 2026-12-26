#!/usr/bin/env bash
set -euo pipefail
RUN_ID="${1:?Usage: $0 <run-id>}"

kubectl -n kube-system scale deploy clustermesh-apiserver --replicas=1
kubectl -n kube-system rollout status deploy/clustermesh-apiserver --timeout=120s

echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] Waiting 60s post-restoration drain for ${RUN_ID}..."
sleep 60

kubectl -n kafka exec kafka-validator-b -- java -jar /tmp/kafka-client-1.0.0.jar \
  --mode consumer \
  --bootstrap fyp-kafka-kafka-bootstrap.kafka.svc.cluster.local:9092 \
  --topic rq3-records \
  --run-id "$RUN_ID" \
  --idle-timeout-sec 15 \
  --ledger "/tmp/consumer-${RUN_ID}.jsonl"

mkdir -p "${HOME}/rq3-evidence/${RUN_ID}"
kubectl -n kafka cp "kafka-validator-b:/tmp/consumer-${RUN_ID}.jsonl" "${HOME}/rq3-evidence/${RUN_ID}/consumer-${RUN_ID}.jsonl"
ls -lh "${HOME}/rq3-evidence/${RUN_ID}/consumer-${RUN_ID}.jsonl"
