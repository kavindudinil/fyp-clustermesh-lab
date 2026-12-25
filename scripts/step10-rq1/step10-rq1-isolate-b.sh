#!/usr/bin/env bash
set -euo pipefail

IFACE="$(ip route get 10.100.2.10 | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')"
ACTION="${1:-status}"

case "$ACTION" in
  apply)
    sudo tc qdisc del dev "$IFACE" root 2>/dev/null || true
    sudo tc qdisc add dev "$IFACE" root handle 1: prio bands 3 priomap 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
    sudo tc qdisc add dev "$IFACE" parent 1:3 handle 30: netem loss 100%
    sudo tc filter add dev "$IFACE" protocol ip parent 1:0 prio 1 u32 match ip dst 10.100.2.0/24 flowid 1:3
    echo "[$(date -u +%H:%M:%SZ)] ISOLATED 10.100.2.0/24 (100% drop) on $(hostname):${IFACE}"
    ;;
  restore)
    sudo tc qdisc del dev "$IFACE" root 2>/dev/null || true
    echo "[$(date -u +%H:%M:%SZ)] RESTORED $(hostname):${IFACE} (isolation removed)"
    ;;
  status)
    echo "Host: $(hostname) | NIC: ${IFACE}"
    tc qdisc show dev "$IFACE"
    tc filter show dev "$IFACE"
    ;;
  *)
    echo "Usage: bash ~/step10-rq1-isolate-b.sh {apply|restore|status}" >&2
    exit 1
    ;;
esac
