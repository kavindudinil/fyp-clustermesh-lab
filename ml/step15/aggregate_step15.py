#!/usr/bin/env python3
import csv
import json
import sys
from collections import defaultdict
from datetime import datetime
from pathlib import Path
import numpy as np

POLICIES = ["cached-retry", "active-check", "circuit-breaker", "ml-gate"]


def parse_ts(s: str) -> float:
    return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()


def summarize_records(recs, tc_restored_ts=None):
    n = len(recs)
    ok = sum(1 for r in recs if r.get("success"))
    lats = np.array([float(r.get("latency_ms", 0.0)) for r in recs], dtype=np.float64)
    fb_dials = sum(1 for r in recs if r.get("fallback_used"))
    skips = sum(1 for r in recs if r.get("gate_decision") == "skip")
    probes = sum(1 for r in recs if r.get("gate_decision") == "half_open_probe")
    gate_us = [int(r["gate_latency_us"]) for r in recs if "gate_latency_us" in r and r.get("gate_decision")]

    out = {
        "n": n,
        "ok": ok,
        "avail_pct": round(100.0 * ok / n, 3) if n else 0.0,
        "mean_ms": round(float(np.mean(lats)), 3) if n else 0.0,
        "p50_ms": round(float(np.percentile(lats, 50)), 3) if n else 0.0,
        "p95_ms": round(float(np.percentile(lats, 95)), 3) if n else 0.0,
        "p99_ms": round(float(np.percentile(lats, 99)), 3) if n else 0.0,
        "total_time_s": round(float(np.sum(lats)) / 1000.0, 3) if n else 0.0,
        "fb_dials": fb_dials,
        "gate_skips": skips,
        "half_open_probes": probes,
        "gate_p50_us": round(float(np.percentile(gate_us, 50)), 1) if gate_us else None,
        "gate_p95_us": round(float(np.percentile(gate_us, 95)), 1) if gate_us else None,
        "gate_max_us": int(max(gate_us)) if gate_us else None,
    }

    if tc_restored_ts is not None:
        drop_recs = [r for r in recs if parse_ts(r["started_utc"]) < tc_restored_ts]
        heal_recs = [r for r in recs if parse_ts(r["started_utc"]) >= tc_restored_ts]
        drop_lats = [float(r["latency_ms"]) for r in drop_recs]
        heal_ok = sum(1 for r in heal_recs if r.get("success"))
        first_ok = next((r for r in heal_recs if r.get("success")), None)
        out["drop_n"] = len(drop_recs)
        out["drop_p50_ms"] = round(float(np.percentile(drop_lats, 50)), 3) if drop_lats else None
        out["heal_n"] = len(heal_recs)
        out["heal_avail_pct"] = round(100.0 * heal_ok / len(heal_recs), 3) if heal_recs else None
        out["recovery_lag_s"] = (
            round(parse_ts(first_ok["finished_utc"]) - tc_restored_ts, 3) if first_ok else None
        )
    return out


def main():
    base = Path(sys.argv[1]) if len(sys.argv) > 1 else Path.home() / "step15-eval-evidence"
    per_ep_rows = []
    pooled = defaultdict(lambda: defaultdict(list))
    pooled_recover_lags = defaultdict(list)

    for ep_dir in sorted(base.glob("eval-*")):
        meta_path = ep_dir / "episode-meta.json"
        if not meta_path.is_file():
            continue
        meta = json.loads(meta_path.read_text(encoding="utf-8"))
        mode = meta["mode"]
        tc_restored_ts = parse_ts(meta["tc_restored_utc"]) if meta.get("tc_restored_utc") else None

        for pol in POLICIES:
            p_path = ep_dir / f"{pol}.jsonl"
            if not p_path.is_file():
                continue
            recs = [json.loads(line) for line in p_path.read_text(encoding="utf-8").splitlines() if line.strip()]
            s = summarize_records(recs, tc_restored_ts)
            row = {"episode_id": ep_dir.name, "mode": mode, "policy": pol, **s}
            per_ep_rows.append(row)
            pooled[mode][pol].extend(recs)
            if s.get("recovery_lag_s") is not None:
                pooled_recover_lags[pol].append(s["recovery_lag_s"])

    if not per_ep_rows:
        raise SystemExit("ERROR: no eval-* episodes found")

    summary_rows = []
    print("=== STEP 15 HELD-OUT EVALUATION (POOLED BY REGIME) ===")
    for mode in ["mesh", "churn", "fullb", "recover"]:
        if mode not in pooled:
            continue
        print(f"\n--- Regime: {mode} ---")
        print(f"{'policy':<16} {'n':>4} {'avail%':>7} {'mean_ms':>8} {'p50_ms':>8} {'p95_ms':>8} {'p99_ms':>8} {'dials':>6} {'skips':>6} {'probes':>6} {'gate_p50_us':>11}")
        for pol in POLICIES:
            recs = pooled[mode].get(pol, [])
            if not recs:
                continue
            s = summarize_records(recs)
            s["mode"] = mode
            s["policy"] = pol
            if mode == "recover" and pooled_recover_lags[pol]:
                s["recovery_lag_mean_s"] = round(float(np.mean(pooled_recover_lags[pol])), 3)
            summary_rows.append(s)
            g_str = f"{s['gate_p50_us']:.1f}" if s["gate_p50_us"] is not None else "-"
            print(
                f"{pol:<16} {s['n']:>4} {s['avail_pct']:>7.2f} {s['mean_ms']:>8.2f} "
                f"{s['p50_ms']:>8.2f} {s['p95_ms']:>8.2f} {s['p99_ms']:>8.2f} "
                f"{s['fb_dials']:>6} {s['gate_skips']:>6} {s['half_open_probes']:>6} {g_str:>11}"
            )

    rec_rows = [r for r in per_ep_rows if r["mode"] == "recover"]
    if rec_rows:
        print("\n--- Recover Phase Breakdown (Drop vs. Post-Heal) ---")
        print(f"{'episode':<16} {'policy':<16} {'drop_p50_ms':>11} {'heal_n':>6} {'heal_avail%':>11} {'recovery_lag_s':>14}")
        for r in rec_rows:
            dp = f"{r['drop_p50_ms']:.2f}" if r.get("drop_p50_ms") is not None else "-"
            ha = f"{r['heal_avail_pct']:.2f}" if r.get("heal_avail_pct") is not None else "-"
            rl = f"{r['recovery_lag_s']:.3f}" if r.get("recovery_lag_s") is not None else "-"
            print(f"{r['episode_id']:<16} {r['policy']:<16} {dp:>11} {r.get('heal_n',0):>6} {ha:>11} {rl:>14}")

    out_dir = base / "summary"
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / "step15-summary.json").write_text(
        json.dumps({"per_episode": per_ep_rows, "by_regime": summary_rows}, indent=2) + "\n",
        encoding="utf-8",
    )
    fieldnames = sorted({k for r in per_ep_rows for k in r.keys()})
    with (out_dir / "step15-per-episode.csv").open("w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=fieldnames)
        w.writeheader()
        w.writerows(per_ep_rows)
    print(f"\n[OK] Wrote {out_dir / 'step15-summary.json'} and {out_dir / 'step15-per-episode.csv'}")


if __name__ == "__main__":
    main()
