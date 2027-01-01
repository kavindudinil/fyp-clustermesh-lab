#!/usr/bin/env bash
set -euo pipefail

MODE="${1:---rehearsal}"
ROUNDS=10
if [[ "$MODE" == "--rounds" ]]; then
  ROUNDS="${2:?usage: run_rq1_matrix.sh [--rehearsal | --rounds <5|10>]}"
elif [[ "$MODE" != "--rehearsal" ]]; then
  echo "Usage: bash ~/rq1-strengthening/run_rq1_matrix.sh [--rehearsal | --rounds <5|10>]" >&2
  exit 1
fi

BASE_DIR="${HOME}/rq1-strengthening"
RUNS_DIR="${BASE_DIR}/runs"
POD="deploy/client-step15-ml"
SSH_KEY="${HOME}/.ssh/id_ed25519"
SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no)

PRE_HEALTHY_S=15
FAULT_S=300
POST_RECOVER_S=15
SETTLE_S=10
SNAP_REFRESH_S=30

mkdir -p "$RUNS_DIR"

CURRENT_RUN_ID=""
CURRENT_LOCAL_PIDS=()

utc_now() { date -u +%Y-%m-%dT%H:%M:%S.%3NZ; }

set_tc_drop() {
  local action="$1"
  for host in 10.100.1.10 10.100.1.11; do
    ssh "${SSH_OPTS[@]}" "ubuntu@${host}" "ACTION='${action}' bash -s" <<'EOS' >/dev/null 2>&1 || true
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
EOS
  done
}

verify_tc_applied() {
  local ok=true
  for host in 10.100.1.10 10.100.1.11; do
    local out
    out="$(ssh "${SSH_OPTS[@]}" "ubuntu@${host}" \
      'IFACE="$(ip route get 10.100.2.10 | awk "{for(i=1;i<=NF;i++) if(\$i==\"dev\"){print \$(i+1); exit}}")"; tc qdisc show dev "$IFACE"' 2>/dev/null || true)"
    if ! grep -q "netem.*loss 100%" <<< "$out"; then
      ok=false
    fi
  done
  $ok
}

scale_cluster_b_mesh() {
  local reps="$1"
  ssh "${SSH_OPTS[@]}" ubuntu@10.100.2.10 \
    "kubectl -n kube-system scale deploy clustermesh-apiserver --replicas=${reps} >/dev/null"
}

verify_cluster_b_mesh_zero() {
  local reps
  reps="$(ssh "${SSH_OPTS[@]}" ubuntu@10.100.2.10 \
    "kubectl -n kube-system get deploy clustermesh-apiserver -o jsonpath='{.spec.replicas}'" 2>/dev/null || echo "-1")"
  [[ "$reps" == "0" ]]
}

stop_inpod_clients() {
  local rid="$1"
  if [[ -n "$rid" ]]; then
    kubectl -n fyp-mesh exec "$POD" -- sh -c "
      for f in /tmp/rq1-${rid}-*.pid; do
        [ -f \"\$f\" ] && kill -TERM \$(cat \"\$f\") 2>/dev/null || true
      done
    " >/dev/null 2>&1 || true
  fi
}

cleanup_inpod_files() {
  local rid="$1"
  if [[ -n "$rid" ]]; then
    kubectl -n fyp-mesh exec "$POD" -- sh -c "rm -f /tmp/rq1-${rid}-*" >/dev/null 2>&1 || true
  fi
}

cleanup_on_exit() {
  echo "[$(utc_now)] [CLEANUP] Restoring tc qdiscs, Cluster B clustermesh-apiserver, and cleaning pod PIDs..."
  stop_inpod_clients "$CURRENT_RUN_ID"
  for pid in "${CURRENT_LOCAL_PIDS[@]}"; do
    kill "$pid" 2>/dev/null || true
  done
  cleanup_inpod_files "$CURRENT_RUN_ID"
  set_tc_drop restore
  scale_cluster_b_mesh 1 >/dev/null 2>&1 || true
}
trap cleanup_on_exit EXIT

wait_for_healthy_both() {
  local timeout_s="${1:-240}"
  local deadline=$(( $(date +%s) + timeout_s ))
  while [ "$(date +%s)" -le "$deadline" ]; do
    local j_tls j_mix
    j_tls="$(bash ~/step10-rq1-evidence/check-svc-state.sh echo-tls 2>/dev/null || true)"
    j_mix="$(bash ~/step10-rq1-evidence/check-svc-state.sh echo-mixed 2>/dev/null || true)"
    local tls_loc tls_rem mix_loc mix_rem
    tls_loc="$(jq -r '.local_count // -1' <<< "$j_tls" 2>/dev/null || echo -1)"
    tls_rem="$(jq -r '.remote_count // -1' <<< "$j_tls" 2>/dev/null || echo -1)"
    mix_loc="$(jq -r '.local_count // -1' <<< "$j_mix" 2>/dev/null || echo -1)"
    mix_rem="$(jq -r '.remote_count // -1' <<< "$j_mix" 2>/dev/null || echo -1)"
    if [[ "$tls_loc" -eq 0 && "$tls_rem" -eq 34 && "$mix_loc" -eq 1 && "$mix_rem" -eq 1 ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

set_kvstoremesh_ttl() {
  local want_ttl="$1"
  local cur_arg patch_json
  cur_arg="$(kubectl -n kube-system get deploy clustermesh-apiserver -o json | \
    jq -r '.spec.template.spec.containers[] | select(.name=="kvstoremesh") | .args[] | select(startswith("--clustermesh-cache-ttl="))')"

  if [[ "$cur_arg" != "--clustermesh-cache-ttl=${want_ttl}" ]]; then
    echo "[$(utc_now)] Switching kvstoremesh TTL: ${cur_arg} -> --clustermesh-cache-ttl=${want_ttl}" >&2
    patch_json="$(kubectl -n kube-system get deploy clustermesh-apiserver -o json | \
      jq -c --arg ttl "$want_ttl" '[.spec.template.spec.containers | to_entries[] | select(.value.name=="kvstoremesh") | .key as $ci | .value.args | to_entries[] | select(.value | startswith("--clustermesh-cache-ttl=")) | {op:"replace", path:"/spec/template/spec/containers/\($ci)/args/\(.key)", value:("--clustermesh-cache-ttl=" + $ttl)}]')"
    if [[ -z "$patch_json" || "$patch_json" == "[]" ]]; then
      echo "ERROR: failed to build kvstoremesh TTL JSON patch" >&2
      return 1
    fi
    kubectl -n kube-system patch deploy clustermesh-apiserver --type=json -p "$patch_json" >/dev/null
    kubectl -n kube-system rollout status deploy/clustermesh-apiserver --timeout=180s >/dev/null
    sleep 5
    wait_for_healthy_both 240 >/dev/null
  fi

  local pod_name log_line
  pod_name="$(kubectl -n kube-system get pods -l k8s-app=clustermesh-apiserver --field-selector=status.phase=Running --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].metadata.name}' 2>/dev/null || true)"
  if [[ -n "$pod_name" ]]; then
    log_line="$(kubectl -n kube-system logs "$pod_name" -c kvstoremesh | grep -m1 -- '--clustermesh-cache-ttl=' || true)"
  else
    log_line="$(kubectl -n kube-system logs deploy/clustermesh-apiserver -c kvstoremesh | grep -m1 -- '--clustermesh-cache-ttl=' || true)"
  fi

  if [[ "$log_line" != *"--clustermesh-cache-ttl='${want_ttl}'"* ]]; then
    echo "ERROR: kvstoremesh startup log mismatch! Expected '${want_ttl}', got: ${log_line}" >&2
    return 1
  fi
  echo "$log_line"
}

write_mixed_snapshot_inpod() {
  local rid="$1"
  local state_json="$2"
  local payload
  payload="$(jq -c '{service:"echo-mixed.fyp-mesh.svc.cluster.local", port:8443, captured_utc:.captured_utc, endpoints:.endpoints}' <<< "$state_json")"
  kubectl -n fyp-mesh exec -i "$POD" -- sh -c \
    "cat > /tmp/rq1-${rid}-snap.json.tmp && mv /tmp/rq1-${rid}-snap.json.tmp /tmp/rq1-${rid}-snap.json" <<< "$payload"
}

run_one_outage() {
  local run_id="$1" ttl="$2" cell="$3" fault="$4" layout="$5"
  local dir="${RUNS_DIR}/${run_id}"
  if [[ -f "${dir}/DONE" ]]; then
    echo "[$(utc_now)] [SKIP] ${run_id} already complete"
    return 0
  fi
  rm -rf "$dir"
  mkdir -p "$dir"
  CURRENT_RUN_ID="$run_id"
  CURRENT_LOCAL_PIDS=()

  local svc="echo-tls"
  [[ "$layout" == "mixed" ]] && svc="echo-mixed"
  local url="https://${svc}.fyp-mesh.svc.cluster.local:8443/"

  # 1. Ensure TTL is active and save startup log line
  local ttl_log_line
  ttl_log_line="$(set_kvstoremesh_ttl "$ttl")"
  echo "$ttl_log_line" > "${dir}/ttl-verify.log"

  # 2. Pre-check starting state (Exclusion Rule 1)
  if ! wait_for_healthy_both 180; then
    echo "ERROR: baseline unhealthy before ${run_id}" >&2
    exit 1
  fi
  local base_json
  base_json="$(bash ~/step10-rq1-evidence/check-svc-state.sh "$svc")"
  echo "$base_json" > "${dir}/snap-pre.json"
  local base_loc base_rem
  base_loc="$(jq '.local_count' <<< "$base_json")"
  base_rem="$(jq '.remote_count' <<< "$base_json")"
  local start_state_ok=false
  if [[ "$svc" == "echo-tls" && "$base_loc" -eq 0 && "$base_rem" -eq 34 ]]; then start_state_ok=true; fi
  if [[ "$svc" == "echo-mixed" && "$base_loc" -eq 1 && "$base_rem" -eq 1 ]]; then start_state_ok=true; fi

  echo "[$(utc_now)] === START ${run_id} | cell=${cell} ttl=${ttl} fault=${fault} layout=${layout} svc=${svc} (${base_loc}L/${base_rem}R) ==="

  # Extra cached-retry client in R4 & R8 (full-B + mixed)
  local run_extra_fb=false
  if [[ "$fault" == "full-B" && "$layout" == "mixed" ]]; then
    run_extra_fb=true
    write_mixed_snapshot_inpod "$run_id" "$base_json"
  fi

  local start_utc
  start_utc="$(utc_now)"

  # 3. Launch wall-clock clients (--count 0) inside deploy/client-step15-ml
  local common="--target-url ${url} --ca-file /etc/fyp-ca/ca.crt --deadline=1s --count 0 --interval 500ms"
  for pol in native-single native-retry; do
    kubectl -n fyp-mesh exec "$POD" -- sh -c \
      "echo \$\$ > /tmp/rq1-${run_id}-${pol}.pid; exec timeout -s TERM 600 /usr/local/bin/fallback-client --run-id '${run_id}-${pol}' --policy '${pol}' ${common}" \
      > "${dir}/${pol}.jsonl" 2> "${dir}/${pol}.err" &
    CURRENT_LOCAL_PIDS+=($!)
  done

  if $run_extra_fb; then
    kubectl -n fyp-mesh exec "$POD" -- sh -c \
      "echo \$\$ > /tmp/rq1-${run_id}-cached-retry-300ms.pid; exec timeout -s TERM 600 /usr/local/bin/fallback-client --run-id '${run_id}-cached-retry-300ms' --policy cached-retry ${common} --attempt-timeout=300ms --max-fallback-attempts=2 --snapshot-file /tmp/rq1-${run_id}-snap.json --snapshot-ttl=240s --quarantine-ttl=6s" \
      > "${dir}/cached-retry-300ms.jsonl" 2> "${dir}/cached-retry-300ms.err" &
    CURRENT_LOCAL_PIDS+=($!)
  fi

  # 4. 15s healthy baseline
  sleep "$PRE_HEALTHY_S"

  # 5. Apply fault & verify live (Exclusion Rule 2)
  local fault_utc fault_confirmed=false
  if [[ "$fault" == "mesh-only" ]]; then
    scale_cluster_b_mesh 0
    fault_utc="$(utc_now)"
    if verify_cluster_b_mesh_zero; then fault_confirmed=true; fi
  else
    set_tc_drop apply
    fault_utc="$(utc_now)"
    if verify_tc_applied; then fault_confirmed=true; fi
  fi
  echo "[$(utc_now)] Fault applied (${fault}), live_confirmed=${fault_confirmed}. Holding exact ${FAULT_S}s window..."

  # 6. Exact 300s fault window with 2s state watcher + 30s snapshot refresh for R4/R8
  local fault_end_epoch=$(( $(date +%s) + FAULT_S ))
  local last_ok_epoch last_snap_epoch max_gap_s rev_utc
  last_ok_epoch="$(date +%s)"
  last_snap_epoch="$last_ok_epoch"
  max_gap_s=0
  rev_utc=""

  while [ "$(date +%s)" -lt "$fault_end_epoch" ]; do
    local now_s line rc
    set +e
    line="$(bash ~/step10-rq1-evidence/check-svc-state.sh "$svc" 2>/dev/null)"
    rc=$?
    set -e
    now_s="$(date +%s)"
    if [[ $rc -eq 0 && -n "$line" ]]; then
      local gap=$(( now_s - last_ok_epoch ))
      if [[ "$gap" -gt "$max_gap_s" ]]; then max_gap_s="$gap"; fi
      last_ok_epoch="$now_s"
      jq -c . <<< "$line" >> "${dir}/watcher.jsonl"

      local st rem ep_cnt
      st="$(jq -r '.state' <<< "$line")"
      rem="$(jq '.remote_count' <<< "$line")"
      ep_cnt="$(jq '.endpoints | length' <<< "$line")"

      if [[ -z "$rev_utc" && "$st" == "REMOTE_REVOKED" && "$rem" -eq 0 ]]; then
        rev_utc="$(jq -r '.captured_utc' <<< "$line")"
        echo "$line" > "${dir}/snap-revoked.json"
        echo "[$(utc_now)] [REVOKED] ${run_id} remote_count=0 at ${rev_utc}"
      fi

      if $run_extra_fb && [[ "$ep_cnt" -gt 0 ]] && [[ $(( now_s - last_snap_epoch )) -ge "$SNAP_REFRESH_S" ]]; then
        write_mixed_snapshot_inpod "$run_id" "$line" || true
        last_snap_epoch="$now_s"
      fi
    fi
    sleep 2
  done

  # 7. Restore fault & wait for full recovery
  local restore_utc
  restore_utc="$(utc_now)"
  if [[ "$fault" == "mesh-only" ]]; then
    scale_cluster_b_mesh 1
  else
    set_tc_drop restore
  fi
  echo "[$(utc_now)] Fault restored at ${restore_utc}. Polling for recovery..."

  local rec_utc="" rec_deadline=$(( $(date +%s) + 240 ))
  while [ "$(date +%s)" -le "$rec_deadline" ]; do
    local now_s line rc
    set +e
    line="$(bash ~/step10-rq1-evidence/check-svc-state.sh "$svc" 2>/dev/null)"
    rc=$?
    set -e
    now_s="$(date +%s)"
    if [[ $rc -eq 0 && -n "$line" ]]; then
      local gap=$(( now_s - last_ok_epoch ))
      if [[ "$gap" -gt "$max_gap_s" ]]; then max_gap_s="$gap"; fi
      last_ok_epoch="$now_s"
      jq -c . <<< "$line" >> "${dir}/watcher.jsonl"

      local st loc rem
      st="$(jq -r '.state' <<< "$line")"
      loc="$(jq '.local_count' <<< "$line")"
      rem="$(jq '.remote_count' <<< "$line")"
      if [[ "$st" == "HEALTHY" && "$loc" -ge "$base_loc" && "$rem" -ge "$base_rem" ]]; then
        rec_utc="$(jq -r '.captured_utc' <<< "$line")"
        echo "$line" > "${dir}/snap-recovered.json"
        echo "[$(utc_now)] [RECOVERED] ${run_id} (${loc}L/${rem}R) at ${rec_utc}"
        break
      fi
    fi
    sleep 2
  done

  # 8. Hold 15s post-recovery, then stop clients cleanly via SIGTERM
  sleep "$POST_RECOVER_S"
  stop_inpod_clients "$run_id"
  for pid in "${CURRENT_LOCAL_PIDS[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
  cleanup_inpod_files "$run_id"
  CURRENT_LOCAL_PIDS=()

  local end_utc
  end_utc="$(utc_now)"

  jq -n \
    --arg run_id "$run_id" --arg cell "$cell" --arg ttl "$ttl" \
    --arg fault "$fault" --arg layout "$layout" --arg svc "$svc" \
    --arg ttl_log "$ttl_log_line" \
    --arg start_utc "$start_utc" --arg fault_utc "$fault_utc" \
    --arg rev_utc "$rev_utc" --arg restore_utc "$restore_utc" \
    --arg rec_utc "$rec_utc" --arg end_utc "$end_utc" \
    --argjson base_loc "$base_loc" --argjson base_rem "$base_rem" \
    --argjson start_ok "$start_state_ok" --argjson fault_ok "$fault_confirmed" \
    --argjson extra_fb "$run_extra_fb" --argjson max_gap "$max_gap_s" \
    --argjson fault_window_s "$FAULT_S" '{
      run_id:$run_id, cell:$cell, kvstoremesh_ttl:$ttl, fault_mode:$fault,
      backend_layout:$layout, service:$svc, ttl_startup_log:$ttl_log,
      baseline_local:$base_loc, baseline_remote:$base_rem,
      start_state_ok:$start_ok, fault_live_confirmed:$fault_ok,
      max_watcher_gap_s:$max_gap, extra_cached_retry:$extra_fb,
      fault_window_s:$fault_window_s,
      start_utc:$start_utc, fault_utc:$fault_utc,
      revoked_utc:(if $rev_utc == "" then null else $rev_utc end),
      restore_utc:$restore_utc,
      recovered_utc:(if $rec_utc == "" then null else $rec_utc end),
      end_utc:$end_utc
    }' > "${dir}/run-meta.json"

  touch "${dir}/DONE"
  CURRENT_RUN_ID=""
  echo "[$(utc_now)] === DONE ${run_id} (max_watcher_gap=${max_gap_s}s, rev=${rev_utc:-NONE}) ==="
  sleep "$SETTLE_S"
}

if [[ "$MODE" == "--rehearsal" ]]; then
  echo "[$(utc_now)] Running single end-to-end rehearsal (R4: 30s, full-B, mixed + extra cached-retry)..."
  run_one_outage "rehearsal-30s-R4-fullB-mixed" "30s" "R4" "full-B" "mixed"
  echo "[$(utc_now)] Rehearsal complete! Inspect with: ~/step14-train-evidence/.venv/bin/python ~/rq1-strengthening/analyze_rq1.py ~/rq1-strengthening"
  exit 0
fi

# Generate deterministic split-block schedule (seed 20261230)
SCHEDULE_FILE="${BASE_DIR}/schedule-rounds-${ROUNDS}.tsv"
python3 - "$ROUNDS" "$SCHEDULE_FILE" <<'PY'
import random, sys
rounds = int(sys.argv[1])
out_path = sys.argv[2]
rng = random.Random(20261230)

# Split TTL blocks: half of 30s -> all 0s -> remaining 30s
first_30 = rounds // 2
second_30 = rounds - first_30
blocks = [("30s", first_30), ("0s", rounds), ("30s", second_30)]

pairs_30 = [("R1","mesh-only","remote-only"), ("R2","full-B","remote-only"), ("R3","mesh-only","mixed"), ("R4","full-B","mixed")]
pairs_0  = [("R5","mesh-only","remote-only"), ("R6","full-B","remote-only"), ("R7","mesh-only","mixed"), ("R8","full-B","mixed")]

rows = []
global_round = 0
counts = {}
for ttl, n_rounds in blocks:
    base_pairs = pairs_30 if ttl == "30s" else pairs_0
    for _ in range(n_rounds):
        global_round += 1
        shuffled = list(base_pairs)
        rng.shuffle(shuffled)
        for cell, fault, layout in shuffled:
            counts[cell] = counts.get(cell, 0) + 1
            rep = counts[cell]
            run_id = f"rd{global_round:02d}-{cell}-rep{rep:02d}-{ttl}-{fault}-{layout}"
            rows.append(f"{run_id}\t{ttl}\t{cell}\t{fault}\t{layout}")

with open(out_path, "w") as f:
    f.write("\n".join(rows) + "\n")
print(f"Wrote {len(rows)} scheduled outages to {out_path}")
PY

mapfile -t SCHEDULE_LINES < "$SCHEDULE_FILE"
for row in "${SCHEDULE_LINES[@]}"; do
  [[ -z "$row" ]] && continue
  IFS=$'\t' read -r run_id ttl cell fault layout <<< "$row"
  run_one_outage "$run_id" "$ttl" "$cell" "$fault" "$layout"
done

# Return cluster to default 30s TTL after full matrix
set_kvstoremesh_ttl "30s" >/dev/null
echo "[$(utc_now)] ALL SCHEDULED RQ1 RUNS COMPLETE!"
