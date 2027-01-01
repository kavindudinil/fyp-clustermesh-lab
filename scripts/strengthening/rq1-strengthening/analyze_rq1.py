#!/usr/bin/env python3
import itertools
import json
import math
import sys
from datetime import datetime
from pathlib import Path
import numpy as np

def parse_ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()

def eval_client(jsonl_path, fault_t0, fault_s=300.0):
    if not jsonl_path.exists():
        return None
    rows = []
    for line in jsonl_path.read_text().splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except Exception:
            return {"valid": False, "reason": "corrupt_jsonl"}
    if not rows:
        return {"valid": False, "reason": "empty_jsonl"}

    fault_t1 = fault_t0 + fault_s
    in_fault = []
    slices = [[] for _ in range(int(fault_s // 10))]
    for r in rows:
        t = parse_ts(r["started_utc"])
        if fault_t0 <= t < fault_t1:
            ok = bool(r.get("success")) and bool(r.get("tls_verified"))
            in_fault.append((t, ok, float(r.get("latency_ms", 0.0))))
            idx = min(len(slices) - 1, int((t - fault_t0) // 10))
            slices[idx].append(ok)

    if len(in_fault) < 100:
        return {"valid": False, "reason": f"incomplete_fault_samples({len(in_fault)})"}
    if in_fault[-1][0] < fault_t1 - 15.0:
        return {"valid": False, "reason": "client_ended_early"}

    slice_rates = [100.0 * sum(sl) / len(sl) for sl in slices if sl]
    lats = np.array([x[2] for x in in_fault], dtype=float)
    plain_ok = 100.0 * sum(1 for x in in_fault if x[1]) / len(in_fault)
    return {
        "valid": True,
        "n_fault": len(in_fault),
        "non_empty_slices": len(slice_rates),
        "slice_mean_pct": float(np.mean(slice_rates)),
        "plain_pct": float(plain_ok),
        "p50_ms": float(np.percentile(lats, 50)),
        "p95_ms": float(np.percentile(lats, 95)),
    }

def exact_perm_test(a, b):
    a = np.asarray(a, dtype=float)
    b = np.asarray(b, dtype=float)
    n1, n2 = len(a), len(b)
    if n1 == 0 or n2 == 0:
        return float("nan"), float("nan"), (float("nan"), float("nan"))
    obs = float(a.mean() - b.mean())
    pooled = np.concatenate([a, b])
    total = float(pooled.sum())
    n_comb = math.comb(n1 + n2, n1)
    if n_comb <= 250000:
        sums = np.fromiter((sum(c) for c in itertools.combinations(pooled, n1)), dtype=np.float64, count=n_comb)
        diffs = (sums / n1) - ((total - sums) / n2)
        p_val = float(np.mean(np.abs(diffs) >= abs(obs) - 1e-12))
    else:
        rng = np.random.default_rng(20261230)
        ge = 0
        reps = 100000
        for _ in range(reps):
            perm = rng.permutation(pooled)
            d = perm[:n1].mean() - perm[n1:].mean()
            if abs(d) >= abs(obs) - 1e-12:
                ge += 1
        p_val = (ge + 1.0) / (reps + 1.0)

    rng = np.random.default_rng(20261230)
    boots = rng.choice(a, size=(10000, n1), replace=True).mean(axis=1) - rng.choice(b, size=(10000, n2), replace=True).mean(axis=1)
    ci_lo, ci_hi = float(np.percentile(boots, 2.5)), float(np.percentile(boots, 97.5))
    return obs, p_val, (ci_lo, ci_hi)

def holm_adjust(pvals):
    m = len(pvals)
    order = sorted(range(m), key=lambda i: (1.0 if math.isnan(pvals[i]) else pvals[i]))
    adj = [float("nan")] * m
    running_max = 0.0
    for rank, idx in enumerate(order):
        p = pvals[idx]
        if math.isnan(p):
            continue
        val = min(1.0, p * (m - rank))
        running_max = max(running_max, val)
        adj[idx] = running_max
    return adj

base = Path(sys.argv[1]) if len(sys.argv) > 1 else Path.home() / "rq1-strengthening"
runs_dir = base / "runs"
summary_dir = base / "summary"
summary_dir.mkdir(parents=True, exist_ok=True)

records = []
for meta_file in sorted(runs_dir.glob("*/run-meta.json")):
    d = meta_file.parent
    m = json.loads(meta_file.read_text())
    fault_t0 = parse_ts(m["fault_utc"])
    rev_s = (parse_ts(m["revoked_utc"]) - fault_t0) if m.get("revoked_utc") else None

    exclusions = []
    if not m.get("start_state_ok"):
        exclusions.append("bad_starting_state")
    if not m.get("fault_live_confirmed"):
        exclusions.append("fault_not_confirmed")
    if m.get("max_watcher_gap_s", 999) > 10:
        exclusions.append(f"watcher_stall_{m.get('max_watcher_gap_s')}s")

    policies = {}
    pol_list = ["native-single", "native-retry"] + (["cached-retry-300ms"] if m.get("extra_cached_retry") else [])
    for pol in pol_list:
        res = eval_client(d / f"{pol}.jsonl", fault_t0, float(m.get("fault_window_s", 300)))
        if res is None or not res.get("valid"):
            exclusions.append(f"{pol}:{res.get('reason') if res else 'missing'}")
        policies[pol] = res

    records.append({
        "run_id": m["run_id"],
        "is_rehearsal": m["run_id"].startswith("rehearsal-"),
        "cell": m["cell"],
        "ttl": m["kvstoremesh_ttl"],
        "fault": m["fault_mode"],
        "layout": m["backend_layout"],
        "rev_s": rev_s,
        "valid": len(exclusions) == 0,
        "exclusions": exclusions,
        "policies": policies,
    })

print(f"\n=== RQ1 STRENGTHENING SUMMARY ({len(records)} total runs found) ===")
valid_prod = [r for r in records if r["valid"] and not r["is_rehearsal"]]
excluded = [r for r in records if not r["valid"]]
print(f"Valid matrix runs: {len(valid_prod)} | Rehearsals: {sum(1 for r in records if r['is_rehearsal'])} | Excluded: {len(excluded)}")
for r in excluded:
    print(f"  [EXCLUDED] {r['run_id']}: {r['exclusions']}")

target = valid_prod if valid_prod else records
print(f"\n{'Cell':4s} {'TTL':4s} {'Fault':9s} {'Layout':11s} {'n':>3s} | {'SliceOK%':>10s} {'PlainOK%':>9s} {'Rev(s)':>11s} {'p50ms':>7s} {'p95ms':>7s} | {'ExtraCR%':>8s}")
print("-" * 102)
for cell in ["R1","R2","R3","R4","R5","R6","R7","R8"]:
    sub = [r for r in target if r["cell"] == cell and r["valid"]]
    if not sub:
        continue
    ttl, fault, layout = sub[0]["ttl"], sub[0]["fault"], sub[0]["layout"]
    sl = [r["policies"]["native-single"]["slice_mean_pct"] for r in sub]
    pl = [r["policies"]["native-single"]["plain_pct"] for r in sub]
    p50 = [r["policies"]["native-single"]["p50_ms"] for r in sub]
    p95 = [r["policies"]["native-single"]["p95_ms"] for r in sub]
    revs = [r["rev_s"] for r in sub if r["rev_s"] is not None]
    rev_str = f"{np.mean(revs):.1f} ({len(revs)}/{len(sub)})" if revs else f"NONE (0/{len(sub)})"
    extra = [r["policies"]["cached-retry-300ms"]["slice_mean_pct"] for r in sub if "cached-retry-300ms" in r["policies"] and r["policies"]["cached-retry-300ms"]]
    extra_str = f"{np.mean(extra):7.2f}%" if extra else "      -"
    print(f"{cell:4s} {ttl:4s} {fault:9s} {layout:11s} {len(sub):3d} | {np.mean(sl):6.2f}±{np.std(sl,ddof=1) if len(sl)>1 else 0:4.2f} {np.mean(pl):8.2f}% {rev_str:>11s} {np.mean(p50):7.1f} {np.mean(p95):7.1f} | {extra_str}")

pairs = [("R1","R5","mesh-only, remote-only"), ("R2","R6","full-B, remote-only"), ("R3","R7","mesh-only, mixed"), ("R4","R8","full-B, mixed")]
raw_ps, pair_rows = [], []
for c30, c0, label in pairs:
    a = [r["policies"]["native-single"]["slice_mean_pct"] for r in valid_prod if r["cell"] == c30]
    b = [r["policies"]["native-single"]["slice_mean_pct"] for r in valid_prod if r["cell"] == c0]
    diff, p, ci = exact_perm_test(a, b)
    raw_ps.append(p)
    pair_rows.append((c30, c0, label, len(a), len(b), diff, ci, p))

adj_ps = holm_adjust(raw_ps)
if valid_prod:
    print("\n=== EXACT TWO-SAMPLE PERMUTATION TESTS (30s vs 0s, HOLM-CORRECTED) ===")
    print(f"{'Pair':7s} {'Condition':24s} {'n30/n0':>7s} {'Diff (30s-0s)':>14s} {'95% Boot CI':>20s} {'p_raw':>9s} {'p_holm':>9s}")
    print("-" * 96)
    for (c30, c0, label, n1, n2, diff, ci, p), ph in zip(pair_rows, adj_ps):
        print(f"{c30}/{c0:2s}   {label:24s} {n1:3d}/{n2:<3d} {diff:+13.2f}% [{ci[0]:+7.2f}, {ci[1]:+7.2f}]% {p:9.5f} {ph:9.5f}")

(summary_dir / "rq1-strengthening-summary.json").write_text(json.dumps({"records": records}, indent=2))
print(f"\n[OK] Wrote {summary_dir / 'rq1-strengthening-summary.json'}")
