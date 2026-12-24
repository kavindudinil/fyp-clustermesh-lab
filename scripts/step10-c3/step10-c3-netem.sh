#!/usr/bin/env bash
set -euo pipefail

IFACE="ens3"
TARGET_IP="10.100.2.11/32"
ACTION="${1:-status}"
DELAY_MS="${2:-61.9}"

case "$ACTION" in
  apply)
    sudo tc qdisc del dev "$IFACE" root 2>/dev/null || true
    sudo tc qdisc add dev "$IFACE" root handle 1: prio bands 3 priomap 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
    sudo tc qdisc add dev "$IFACE" parent 1:3 handle 30: netem delay "${DELAY_MS}ms"
    sudo tc filter add dev "$IFACE" protocol ip parent 1:0 prio 1 u32 match ip dst "$TARGET_IP" flowid 1:3
    echo "[$(date -u +%H:%M:%SZ)] APPLIED netem delay=${DELAY_MS}ms on ${IFACE} -> ${TARGET_IP} ONLY"
    tc qdisc show dev "$IFACE"
    ;;
  restore)
    sudo tc qdisc del dev "$IFACE" root 2>/dev/null || true
    echo "[$(date -u +%H:%M:%SZ)] RESTORED ${IFACE} root qdisc (netem removed)"
    tc qdisc show dev "$IFACE"
    ;;
  status)
    tc qdisc show dev "$IFACE"
    tc filter show dev "$IFACE"
    ;;
  *)
    echo "Usage: bash ~/step10-c3-netem.sh {apply [delay_ms]|restore|status}" >&2
    exit 1
    ;;
esac
