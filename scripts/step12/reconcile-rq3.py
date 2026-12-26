#!/usr/bin/env python3
import argparse
import json
from collections import Counter
from pathlib import Path


def load_jsonl(path: Path):
    if not path.exists():
        return []
    rows = []
    with path.open("r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line:
                rows.append(json.loads(line))
    return rows


def pct(vals, p):
    if not vals:
        return None
    s = sorted(vals)
    idx = max(0, min(len(s) - 1, int((p / 100.0) * len(s) + 0.999999) - 1))
    return round(s[idx], 3)


def reconcile_role(role, prod_rows, cons_rows):
    scheduled = sorted({r["msg_id"] for r in prod_rows if r.get("event") == "scheduled"})
    submitted = sorted({r["msg_id"] for r in prod_rows if r.get("event") == "submitted"})
    pre_submit_err = sorted({r["msg_id"] for r in prod_rows if r.get("event") == "pre_submit_error"})
    acked = sorted({r["msg_id"] for r in prod_rows if r.get("event") == "acked"})
    delivery_err = sorted({r["msg_id"] for r in prod_rows if r.get("event") == "delivery_error"})
    ack_ms = [float(r["ack_ms"]) for r in prod_rows if r.get("event") == "acked" and "ack_ms" in r]

    role_cons = [
        r for r in cons_rows
        if r.get("event") == "consumed"
        and r.get("producer_role") == role
        and r.get("phase") == "measured"
    ]
    counts = Counter(r["msg_id"] for r in role_cons)
    consumed_unique = sorted(counts.keys())
    dups = sorted(mid for mid, c in counts.items() if c > 1)

    consumed_set = set(consumed_unique)
    acked_set = set(acked)
    return {
        "producer_role": role,
        "scheduled_count": len(scheduled),
        "submitted_count": len(submitted),
        "pre_submit_error_count": len(pre_submit_err),
        "acked_count": len(acked),
        "delivery_error_count": len(delivery_err),
        "consumed_unique_count": len(consumed_unique),
        "consumed_total_rows": len(role_cons),
        "duplicate_consumed_ids": dups,
        "submitted_timed_out_but_consumed_ids": sorted(set(delivery_err) & consumed_set),
        "acked_not_consumed_ids": sorted(acked_set - consumed_set),
        "submitted_not_acked_ids": sorted(set(submitted) - acked_set),
        "ack_latency_ms": {
            "p50": pct(ack_ms, 50.0),
            "p95": pct(ack_ms, 95.0),
            "max": round(max(ack_ms), 3) if ack_ms else None,
        },
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--run-dir", required=True, type=Path)
    ap.add_argument("--run-id", required=True)
    args = ap.parse_args()

    warm_rows = load_jsonl(args.run_dir / f"producer-{args.run_id}-warm.jsonl")
    fresh_rows = load_jsonl(args.run_dir / f"producer-{args.run_id}-fresh.jsonl")
    cons_rows = load_jsonl(args.run_dir / f"consumer-{args.run_id}.jsonl")

    summary = {
        "run_id": args.run_id,
        "warm": reconcile_role("warm", warm_rows, cons_rows),
        "fresh": reconcile_role("fresh", fresh_rows, cons_rows),
    }
    out = json.dumps(summary, indent=2)
    print(out)
    (args.run_dir / f"reconciliation-{args.run_id}.json").write_text(out + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
