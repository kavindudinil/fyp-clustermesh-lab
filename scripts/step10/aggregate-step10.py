#!/usr/bin/env python3
import csv
import hashlib
import itertools
import json
import math
import statistics
from collections import Counter
from datetime import datetime, timedelta
from pathlib import Path

BASE = Path.home() / "step10-evidence"
OUT = BASE / "summary"
OUT.mkdir(parents=True, exist_ok=True)

TRIALS = [f"trial-{i:02d}" for i in range(1, 11)]
POLICIES = ["native-single", "native-retry", "cached-retry", "active-check"]
T_CRIT_DF9 = 2.262157  # two-sided 95% CI, df = 9


def load_json_stream(path: Path):
    text = path.read_text()
    dec = json.JSONDecoder()
    idx, n = 0, len(text)
    objs = []
    while idx < n:
        while idx < n and text[idx].isspace():
            idx += 1
        if idx >= n:
            break
        obj, idx = dec.raw_decode(text, idx)
        objs.append(obj)
    return objs


def parse_ts(s: str) -> datetime:
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def pct(vals, p):
    if not vals:
        return None
    s = sorted(vals)
    idx = min(len(s) - 1, int(round((p / 100.0) * (len(s) - 1))))
    return s[idx]


def mean_sd_ci(vals):
    n = len(vals)
    m = statistics.mean(vals)
    if n < 2:
        return m, 0.0, m, m
    sd = statistics.stdev(vals)
    t_crit = T_CRIT_DF9 if n == 10 else 2.0
    half = t_crit * sd / math.sqrt(n)
    return m, sd, m - half, m + half


def exact_perm_p(diffs):
    n = len(diffs)
    obs = abs(sum(diffs) / n)
    if obs == 0.0:
        return 1.0
    ge = 0
    for signs in itertools.product((-1.0, 1.0), repeat=n):
        val = abs(sum(s * d for s, d in zip(signs, diffs)) / n)
        if val >= obs - 1e-12:
            ge += 1
    return ge / (2 ** n)


def attempt_count(row):
    if "attempt_count" in row and row["attempt_count"] is not None:
        return int(row["attempt_count"])
    return len(row.get("attempts") or [])


def is_ok(row):
    return bool(row.get("success")) and bool(row.get("tls_verified"))


# 1. Integrity audit & load raw rows
audit = []
per_trial = []
phase_lats = {(pol, ph): [] for pol in POLICIES for ph in ("pre_revocation", "watcher_outage", "core_outage", "post_recovery")}
error_counts = {pol: Counter() for pol in POLICIES}
skip_counts = {pol: Counter() for pol in POLICIES}
recovery_lags = {pol: [] for pol in ("cached-retry", "active-check")}
boundary_hits = {pol: {"start_2s": [0, 0], "end_4s": [0, 0]} for pol in POLICIES}
all_tls_ok = True
bad_tls_rows = 0

trial_windows = []

for tid in TRIALS:
    tdir = BASE / tid
    meta = json.loads((tdir / "trial-meta.json").read_text())
    zero_dt = parse_ts(meta["revocation_verified_utc"])
    rec_dt = parse_ts(meta["recovery_verified_utc"])
    core_start = zero_dt + timedelta(seconds=2)
    core_end = rec_dt - timedelta(seconds=4)
    dur_s = (rec_dt - zero_dt).total_seconds()
    trial_windows.append({"trial_id": tid, "duration_s": round(dur_s, 3), "zero_utc": meta["revocation_verified_utc"], "rec_utc": meta["recovery_verified_utc"]})

    # Watcher audit
    w_rows = load_json_stream(tdir / "watcher.jsonl")
    w_states = Counter(r.get("state") for r in w_rows)
    pre_cnt = json.loads((tdir / "snap-pre-outage.json").read_text()).get("active_count")
    out_cnt = json.loads((tdir / "snap-outage-empty.json").read_text()).get("active_count")
    post_cnt = json.loads((tdir / "snap-post-recovery.json").read_text()).get("active_count")

    rows_by_pol = {}
    pol_counts = {}
    for pol in POLICIES:
        p_rows = [json.loads(l) for l in (tdir / f"{pol}.jsonl").read_text().splitlines() if l.strip()]
        rows_by_pol[pol] = p_rows
        pol_counts[pol] = len(p_rows)

    audit.append({
        "trial_id": tid,
        "duration_s": round(dur_s, 3),
        "pre_cnt": pre_cnt,
        "out_cnt": out_cnt,
        "post_cnt": post_cnt,
        "watcher_polls": len(w_rows),
        "scrape_errors": w_states.get("SCRAPE_ERROR", 0),
        "vip_missing": w_states.get("VIP_MISSING", 0),
        "counts_ok": all(c == 720 for c in pol_counts.values()),
    })

    # Reference: last native-single failure timestamp inside/near outage
    ns_fail_ts = [parse_ts(r["started_utc"]) for r in rows_by_pol["native-single"] if not r.get("success")]
    last_ns_fail = max(ns_fail_ts) if ns_fail_ts else rec_dt

    for pol in POLICIES:
        rows = rows_by_pol[pol]
        pre_rows, w_out_rows, core_rows, post_rows = [], [], [], []

        for r in rows:
            ts = parse_ts(r["started_utc"])
            lat = float(r["latency_ms"])
            ok = is_ok(r)
            if r.get("success") and not r.get("tls_verified"):
                all_tls_ok = False
                bad_tls_rows += 1
            if not ok:
                error_counts[pol][r.get("error_class") or "unknown"] += 1
            sk = r.get("fallback_skip_reason")
            if sk:
                skip_counts[pol][sk] += 1

            if ts < zero_dt:
                pre_rows.append(r)
                phase_lats[(pol, "pre_revocation")].append(lat)
            elif zero_dt <= ts < rec_dt:
                w_out_rows.append(r)
                phase_lats[(pol, "watcher_outage")].append(lat)
                if ts < core_start:
                    boundary_hits[pol]["start_2s"][1] += 1
                    if ok:
                        boundary_hits[pol]["start_2s"][0] += 1
                elif ts >= core_end:
                    boundary_hits[pol]["end_4s"][1] += 1
                    if ok:
                        boundary_hits[pol]["end_4s"][0] += 1
                else:
                    core_rows.append(r)
                    phase_lats[(pol, "core_outage")].append(lat)
            else:
                post_rows.append(r)
                phase_lats[(pol, "post_recovery")].append(lat)

        tot_ok = sum(1 for r in rows if is_ok(r))
        w_out_ok = sum(1 for r in w_out_rows if is_ok(r))
        core_ok = sum(1 for r in core_rows if is_ok(r))
        core_lats = [float(r["latency_ms"]) for r in core_rows]
        w_lats = [float(r["latency_ms"]) for r in w_out_rows]
        fb_ok = sum(1 for r in rows if is_ok(r) and r.get("path_used") == "fallback")
        frz = sum(1 for r in rows if r.get("snapshot_frozen"))
        bypass_1att = sum(1 for r in core_rows if is_ok(r) and r.get("path_used") == "fallback" and attempt_count(r) == 1)
        avg_attempts_core = statistics.mean([attempt_count(r) for r in core_rows]) if core_rows else 0.0

        # Recovery return lag (first native success after last fallback success)
        rec_lag_watcher_s = None
        rec_lag_vs_ns_s = None
        if pol in ("cached-retry", "active-check"):
            fb_idxs = [i for i, r in enumerate(rows) if r.get("path_used") == "fallback"]
            if fb_idxs:
                last_fb = fb_idxs[-1]
                for r in rows[last_fb + 1:]:
                    if is_ok(r) and r.get("path_used") == "native":
                        rt = parse_ts(r["started_utc"])
                        rec_lag_watcher_s = (rt - rec_dt).total_seconds()
                        rec_lag_vs_ns_s = (rt - last_ns_fail).total_seconds()
                        recovery_lags[pol].append((rec_lag_watcher_s, rec_lag_vs_ns_s))
                        break

        per_trial.append({
            "trial_id": tid,
            "duration_s": round(dur_s, 3),
            "cohort": "short_77_87s" if dur_s < 100 else "long_127_161s",
            "policy": pol,
            "total_n": len(rows),
            "total_ok": tot_ok,
            "total_avail_pct": round(100.0 * tot_ok / len(rows), 4),
            "watcher_outage_n": len(w_out_rows),
            "watcher_outage_ok": w_out_ok,
            "watcher_outage_pct": round(100.0 * w_out_ok / len(w_out_rows), 4),
            "watcher_p50_ms": round(pct(w_lats, 50), 3),
            "watcher_p95_ms": round(pct(w_lats, 95), 3),
            "core_outage_n": len(core_rows),
            "core_outage_ok": core_ok,
            "core_outage_pct": round(100.0 * core_ok / len(core_rows), 4),
            "core_p50_ms": round(pct(core_lats, 50), 3),
            "core_p95_ms": round(pct(core_lats, 95), 3),
            "core_p99_ms": round(pct(core_lats, 99), 3),
            "core_max_ms": round(max(core_lats), 3),
            "core_avg_attempts": round(avg_attempts_core, 3),
            "core_1att_bypass_n": bypass_1att,
            "core_1att_bypass_pct": round(100.0 * bypass_1att / len(core_rows), 2) if core_rows else 0.0,
            "fallback_ok_n": fb_ok,
            "frozen_n": frz,
            "rec_lag_vs_watcher_s": round(rec_lag_watcher_s, 3) if rec_lag_watcher_s is not None else None,
            "rec_lag_vs_ns_last_fail_s": round(rec_lag_vs_ns_s, 3) if rec_lag_vs_ns_s is not None else None,
        })

# 2. Policy summary (trial-level mean/SD/95% CI + pooled counts)
policy_summary = []
for pol in POLICIES:
    sub = [r for r in per_trial if r["policy"] == pol]
    tot_ok = sum(r["total_ok"] for r in sub)
    tot_n = sum(r["total_n"] for r in sub)
    w_ok = sum(r["watcher_outage_ok"] for r in sub)
    w_n = sum(r["watcher_outage_n"] for r in sub)
    c_ok = sum(r["core_outage_ok"] for r in sub)
    c_n = sum(r["core_outage_n"] for r in sub)
    m_c_av, sd_c_av, lo_c_av, hi_c_av = mean_sd_ci([r["core_outage_pct"] for r in sub])
    m_p50, sd_p50, lo_p50, hi_p50 = mean_sd_ci([r["core_p50_ms"] for r in sub])
    m_p95, sd_p95, lo_p95, hi_p95 = mean_sd_ci([r["core_p95_ms"] for r in sub])
    m_att, _, _, _ = mean_sd_ci([r["core_avg_attempts"] for r in sub])
    m_byp, _, _, _ = mean_sd_ci([r["core_1att_bypass_pct"] for r in sub])
    clats = phase_lats[(pol, "core_outage")]
    policy_summary.append({
        "policy": pol,
        "total_ok": tot_ok, "total_n": tot_n, "total_avail_pct": round(100.0 * tot_ok / tot_n, 3),
        "watcher_outage_ok": w_ok, "watcher_outage_n": w_n, "watcher_outage_pct": round(100.0 * w_ok / w_n, 3),
        "core_outage_ok": c_ok, "core_outage_n": c_n, "core_outage_pct_pooled": round(100.0 * c_ok / c_n, 3),
        "core_avail_mean": round(m_c_av, 3), "core_avail_sd": round(sd_c_av, 3),
        "core_avail_ci95_lo": round(lo_c_av, 3), "core_avail_ci95_hi": round(hi_c_av, 3),
        "core_p50_mean_ms": round(m_p50, 3), "core_p50_sd_ms": round(sd_p50, 3),
        "core_p50_ci95_lo": round(lo_p50, 3), "core_p50_ci95_hi": round(hi_p50, 3),
        "core_p95_mean_ms": round(m_p95, 3), "core_p95_sd_ms": round(sd_p95, 3),
        "core_p95_ci95_lo": round(lo_p95, 3), "core_p95_ci95_hi": round(hi_p95, 3),
        "core_pooled_p50_ms": round(pct(clats, 50), 3),
        "core_pooled_p95_ms": round(pct(clats, 95), 3),
        "core_pooled_p99_ms": round(pct(clats, 99), 3),
        "core_pooled_max_ms": round(max(clats), 3),
        "core_avg_attempts_mean": round(m_att, 3),
        "core_1att_bypass_pct_mean": round(m_byp, 2),
    })

# 3. Paired exact sign-flip permutation tests (n = 10 trials)
def paired_row(metric, a, b):
    va = [r[metric] for r in per_trial if r["policy"] == a]
    vb = [r[metric] for r in per_trial if r["policy"] == b]
    diffs = [x - y for x, y in zip(va, vb)]
    m, sd, lo, hi = mean_sd_ci(diffs)
    return {
        "metric": metric,
        "policy_a": a,
        "policy_b": b,
        "mean_diff_a_minus_b": round(m, 3),
        "sd_diff": round(sd, 3),
        "ci95_lo": round(lo, 3),
        "ci95_hi": round(hi, 3),
        "exact_perm_p_two_sided": round(exact_perm_p(diffs), 6),
    }

paired_tests = [
    paired_row("core_outage_pct", "cached-retry", "native-single"),
    paired_row("core_outage_pct", "cached-retry", "native-retry"),
    paired_row("core_outage_pct", "active-check", "native-single"),
    paired_row("core_outage_pct", "active-check", "native-retry"),
    paired_row("core_p50_ms", "active-check", "cached-retry"),
    paired_row("core_p95_ms", "active-check", "cached-retry"),
    paired_row("core_p50_ms", "cached-retry", "native-retry"),
    paired_row("core_p50_ms", "active-check", "native-retry"),
    paired_row("core_p95_ms", "cached-retry", "native-retry"),
    paired_row("core_p95_ms", "active-check", "native-retry"),
]

# 4. Phase latency table
phase_rows = []
for pol in POLICIES:
    for ph in ("pre_revocation", "watcher_outage", "core_outage", "post_recovery"):
        lats = phase_lats[(pol, ph)]
        phase_rows.append({
            "policy": pol, "phase": ph, "n": len(lats),
            "p50_ms": round(pct(lats, 50), 3) if lats else None,
            "p95_ms": round(pct(lats, 95), 3) if lats else None,
            "p99_ms": round(pct(lats, 99), 3) if lats else None,
            "max_ms": round(max(lats), 3) if lats else None,
            "mean_ms": round(statistics.mean(lats), 3) if lats else None,
        })

# 5. Duration cohort check (short 77-87s vs long 127-161s)
cohorts = []
for pol in POLICIES:
    for coh in ("short_77_87s", "long_127_161s"):
        sub = [r for r in per_trial if r["policy"] == pol and r["cohort"] == coh]
        cohorts.append({
            "policy": pol, "cohort": coh, "n_trials": len(sub),
            "core_avail_pct_mean": round(statistics.mean([r["core_outage_pct"] for r in sub]), 3),
            "core_p50_ms_mean": round(statistics.mean([r["core_p50_ms"] for r in sub]), 3),
            "core_p95_ms_mean": round(statistics.mean([r["core_p95_ms"] for r in sub]), 3),
        })

# Write CSVs & JSON
def write_csv(name, data):
    with (OUT / name).open("w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(data[0].keys()))
        w.writeheader()
        w.writerows(data)

write_csv("step10-per-trial.csv", per_trial)
write_csv("step10-policy-summary.csv", policy_summary)
write_csv("step10-paired-tests.csv", paired_tests)
write_csv("step10-phase-latency.csv", phase_rows)

durs = [w["duration_s"] for w in trial_windows]
summary_json = {
    "audit": {
        "trials": audit,
        "all_counts_720": all(a["counts_ok"] for a in audit),
        "total_scrape_errors": sum(a["scrape_errors"] for a in audit),
        "total_vip_missing": sum(a["vip_missing"] for a in audit),
        "all_success_tls_verified": all_tls_ok,
        "bad_tls_rows": bad_tls_rows,
        "total_outage_duration_s": round(sum(durs), 3),
        "mean_outage_duration_s": round(statistics.mean(durs), 3),
        "min_outage_duration_s": round(min(durs), 3),
        "max_outage_duration_s": round(max(durs), 3),
    },
    "policy_summary": policy_summary,
    "paired_tests": paired_tests,
    "phase_latency": phase_rows,
    "cohorts": cohorts,
    "boundary_hits": boundary_hits,
    "error_taxonomy": {pol: dict(c) for pol, c in error_counts.items()},
    "skip_reasons": {pol: dict(c) for pol, c in skip_counts.items()},
    "recovery_lags_summary": {
        pol: {
            "vs_watcher_s_mean": round(statistics.mean([x[0] for x in v]), 3),
            "vs_watcher_s_range": [round(min(x[0] for x in v), 3), round(max(x[0] for x in v), 3)],
            "vs_ns_last_fail_s_mean": round(statistics.mean([x[1] for x in v]), 3),
            "vs_ns_last_fail_s_range": [round(min(x[1] for x in v), 3), round(max(x[1] for x in v), 3)],
        }
        for pol, v in recovery_lags.items() if v
    },
}
(OUT / "step10-summary.json").write_text(json.dumps(summary_json, indent=2))

# Build SHA-256 manifest of all trial JSONLs + meta + summary exports
manifest_lines = []
for f in sorted(BASE.rglob("*")):
    if f.is_file() and f.name != "SHA256SUMS.txt" and ("trial-" in str(f) or "summary/" in str(f)):
        h = hashlib.sha256(f.read_bytes()).hexdigest()
        manifest_lines.append(f"{h}  {f.relative_to(BASE)}")
(OUT / "SHA256SUMS.txt").write_text("\n".join(manifest_lines) + "\n")

# Pretty print stdout report
a = summary_json["audit"]
print("=== STEP 10.3 INTEGRITY AUDIT (n = 10 PAIRED TRIALS) ===")
print(f"All 40 JSONLs == 720 rows : {a['all_counts_720']}")
print(f"SCRAPE_ERROR / VIP_MISSING: {a['total_scrape_errors']} / {a['total_vip_missing']}")
print(f"All OK rows tls_verified  : {a['all_success_tls_verified']} (bad={a['bad_tls_rows']})")
print(f"Outage duration (s)       : total={a['total_outage_duration_s']:.1f} | mean={a['mean_outage_duration_s']:.1f} | range={a['min_outage_duration_s']:.1f}-{a['max_outage_duration_s']:.1f}")
print(f"Pre/Out/Post snapshot cnts: {sorted({(x['pre_cnt'], x['out_cnt'], x['post_cnt']) for x in audit})}")

print("\n=== WATCHER BOUNDARY CHECK (OK / Total inside [0,+2s) and [-4s,0)) ===")
for pol in POLICIES:
    s_ok, s_n = boundary_hits[pol]["start_2s"]
    e_ok, e_n = boundary_hits[pol]["end_4s"]
    print(f"  {pol:15s}: start_2s={s_ok}/{s_n} | end_4s={e_ok}/{e_n}")

print("\n=== CORE OUTAGE POLICY SUMMARY (+2s after ZERO to -4s before 34/34) ===")
print(f"{'Policy':14s} | {'Total OK':11s} | {'Core OK':11s} | {'Mean% (95% CI)':21s} | {'p50 mean (95% CI)':21s} | {'p95 pooled':10s} | {'p99 pooled':10s} | {'1-Att%':6s}")
print("-" * 124)
for p in policy_summary:
    print(
        f"{p['policy']:14s} | {p['total_ok']:4d}/{p['total_n']:<6d} | "
        f"{p['core_outage_ok']:4d}/{p['core_outage_n']:<6d} | "
        f"{p['core_avail_mean']:5.1f} [{p['core_avail_ci95_lo']:5.1f},{p['core_avail_ci95_hi']:5.1f}] | "
        f"{p['core_p50_mean_ms']:5.2f} [{p['core_p50_ci95_lo']:5.2f},{p['core_p50_ci95_hi']:5.2f}] | "
        f"{p['core_pooled_p95_ms']:7.2f} ms | {p['core_pooled_p99_ms']:7.2f} ms | {p['core_1att_bypass_pct_mean']:5.1f}%"
    )

print("\n=== PAIRED EXACT PERMUTATION TESTS (n = 10, 2^10 = 1024 flips) ===")
print(f"{'Metric':16s} | {'Comparison (A - B)':31s} | {'Mean Diff':10s} | {'95% CI':19s} | {'Exact p':9s}")
print("-" * 97)
for t in paired_tests:
    print(
        f"{t['metric']:16s} | {t['policy_a']} - {t['policy_b']:14s} | "
        f"{t['mean_diff_a_minus_b']:+10.3f} | [{t['ci95_lo']:+7.3f}, {t['ci95_hi']:+7.3f}] | {t['exact_perm_p_two_sided']:.6f}"
    )

print("\n=== PHASE LATENCY POOLED (ms) ===")
for r in phase_rows:
    print(f"  {r['policy']:14s} | {r['phase']:14s} | n={r['n']:4d} | p50={r['p50_ms']:6.2f} | p95={r['p95_ms']:6.2f} | p99={r['p99_ms']:6.2f} | max={r['max_ms']:6.2f}")

print("\n=== COHORT CHECK (Short 77-87s [n=3] vs Long 127-161s [n=7]) ===")
for c in cohorts:
    print(f"  {c['policy']:14s} | {c['cohort']:13s} (n={c['n_trials']}) | core_avail={c['core_avail_pct_mean']:6.2f}% | p50={c['core_p50_ms_mean']:6.2f} ms | p95={c['core_p95_ms_mean']:6.2f} ms")

print("\n=== RECOVERY RETURN LAG (after last fallback request) ===")
for pol, v in summary_json["recovery_lags_summary"].items():
    print(f"  {pol:14s}: vs_watcher={v['vs_watcher_s_mean']:+.2f}s {v['vs_watcher_s_range']} | vs_ns_last_fail={v['vs_ns_last_fail_s_mean']:+.2f}s {v['vs_ns_last_fail_s_range']}")

print("\n=== ERROR TAXONOMY (across all 10 trials) ===")
for pol, c in summary_json["error_taxonomy"].items():
    print(f"  {pol:14s}: {c if c else 'none'}")

print(f"\nExported summary JSON/CSVs + SHA256SUMS.txt ({len(manifest_lines)} files) -> {OUT}")
