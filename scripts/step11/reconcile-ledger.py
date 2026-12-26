#!/usr/bin/env python3
import argparse
import json
import sys
from collections import Counter
from pathlib import Path


def percentile(values, pct):
    if not values:
        return None
    s = sorted(values)
    idx = max(0, min(len(s) - 1, int((pct / 100.0) * len(s) + 0.999999) - 1))
    return round(s[idx], 3)


def load_jsonl(path: Path):
    rows = []
    with path.open("r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            rows.append(json.loads(line))
    return rows


def main():
    ap = argparse.ArgumentParser(description="Reconcile Step 11/12 Kafka producer & consumer JSONL ledgers.")
    ap.add_argument("--producer-ledger", required=True, type=Path)
    ap.add_argument("--consumer-ledger", required=True, type=Path)
    ap.add_argument("--out-json", type=Path)
    ap.add_argument("--allow-gaps", action="store_true", help="Exit 0 even if sent != acked != consumed (for fault trials)")
    args = ap.parse_args()

    prod_rows = load_jsonl(args.producer_ledger)
    cons_rows = load_jsonl(args.consumer_ledger)

    sent_ids = sorted({r["msg_id"] for r in prod_rows if r.get("event") == "sent"})
    acked_ids = sorted({r["msg_id"] for r in prod_rows if r.get("event") == "acked"})
    error_ids = sorted({r["msg_id"] for r in prod_rows if r.get("event") == "error"})
    ack_latencies = [float(r["ack_ms"]) for r in prod_rows if r.get("event") == "acked" and "ack_ms" in r]

    cons_counter = Counter(r["msg_id"] for r in cons_rows if r.get("event") == "consumed")
    consumed_ids = sorted(cons_counter.keys())
    duplicate_consumed_ids = sorted(mid for mid, cnt in cons_counter.items() if cnt > 1)

    sent_set = set(sent_ids)
    acked_set = set(acked_ids)
    consumed_set = set(consumed_ids)

    missing_sent_not_acked = sorted(sent_set - acked_set)
    missing_acked_not_consumed = sorted(acked_set - consumed_set)
    extra_consumed_not_sent = sorted(consumed_set - sent_set)

    # Check partition offset monotonicity
    last_offset = {}
    out_of_order_offsets = 0
    for r in cons_rows:
        if r.get("event") != "consumed":
            continue
        p = r["partition"]
        off = r["offset"]
        if p in last_offset and off <= last_offset[p]:
            out_of_order_offsets += 1
        last_offset[p] = off

    perfect = (
        len(sent_ids) > 0
        and sent_set == acked_set == consumed_set
        and len(error_ids) == 0
        and len(duplicate_consumed_ids) == 0
        and out_of_order_offsets == 0
    )

    summary = {
        "verdict": "PASS" if perfect else "GAPS_OR_ERRORS_DETECTED",
        "sent_count": len(sent_ids),
        "acked_count": len(acked_ids),
        "error_count": len(error_ids),
        "consumed_unique_count": len(consumed_ids),
        "consumed_total_rows": sum(cons_counter.values()),
        "duplicate_consumed_ids": duplicate_consumed_ids,
        "missing_sent_not_acked": missing_sent_not_acked,
        "missing_acked_not_consumed": missing_acked_not_consumed,
        "extra_consumed_not_sent": extra_consumed_not_sent,
        "out_of_order_offsets": out_of_order_offsets,
        "ack_latency_ms": {
            "p50": percentile(ack_latencies, 50.0),
            "p95": percentile(ack_latencies, 95.0),
            "p99": percentile(ack_latencies, 99.0),
            "max": round(max(ack_latencies), 3) if ack_latencies else None,
        },
    }

    output = json.dumps(summary, indent=2)
    print(output)
    if args.out_json:
        args.out_json.parent.mkdir(parents=True, exist_ok=True)
        args.out_json.write_text(output + "\n", encoding="utf-8")

    if not perfect and not args.allow_gaps:
        sys.exit(1)


if __name__ == "__main__":
    main()
