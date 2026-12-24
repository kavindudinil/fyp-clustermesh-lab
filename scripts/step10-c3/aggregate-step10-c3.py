#!/usr/bin/env python3
import csv, hashlib, itertools, json, math, statistics
from collections import Counter
from datetime import datetime, timedelta
from pathlib import Path

BASE = Path.home() / "step10-c3-evidence"
OUT = BASE / "summary"
OUT.mkdir(parents=True, exist_ok=True)
TRIALS = [f"trial-{i:02d}" for i in range(1, 11)]
POLICIES = ["native-single", "native-retry", "cached-retry", "active-check"]
T_CRIT_DF9 = 2.262157

def load_json_stream(path: Path):
    text, dec = path.read_text(), json.JSONDecoder()
    idx, n, objs = 0, len(text), []
    while idx < n:
        while idx < n and text[idx].isspace(): idx += 1
        if idx >= n: break
        obj, idx = dec.raw_decode(text, idx)
        objs.append(obj)
    return objs

def parse_ts(s): return datetime.fromisoformat(s.replace("Z", "+00:00"))
def pct(vals, p):
    if not vals: return None
    s = sorted(vals)
    return s[min(len(s) - 1, int(round((p / 100.0) * (len(s) - 1))))]

def mean_sd_ci(vals):
    n = len(vals)
    m = statistics.mean(vals)
    if n < 2: return m, 0.0, m, m
    sd = statistics.stdev(vals)
    half = (T_CRIT_DF9 if n == 10 else 2.0) * sd / math.sqrt(n)
    return m, sd, m - half, m + half

def exact_perm_p(diffs):
    n = len(diffs)
    obs = abs(sum(diffs) / n)
    if obs == 0.0: return 1.0
    ge = sum(1 for signs in itertools.product((-1.0, 1.0), repeat=n)
             if abs(sum(s * d for s, d in zip(signs, diffs)) / n) >= obs - 1e-12)
    return ge / (2 ** n)

def attempt_count(r): return int(r["attempt_count"]) if r.get("attempt_count") is not None else len(r.get("attempts") or [])
def is_ok(r): return bool(r.get("success")) and bool(r.get("tls_verified"))

rtt_phases = {ph: json.loads((BASE / f"rtt-{ph}.json").read_text())
              for ph in ("baseline", "calibrated", "restored") if (BASE / f"rtt-{ph}.json").exists()}

audit, per_trial, non_outage_fails, trial_windows = [], [], [], []
phase_lats = {(pol, ph): [] for pol in POLICIES for ph in ("pre_revocation", "watcher_outage", "core_outage", "post_recovery")}
error_counts = {pol: Counter() for pol in POLICIES}
outage_error_counts = {pol: Counter() for pol in POLICIES}
recovery_lags = {pol: [] for pol in ("cached-retry", "active-check")}
all_tls_ok, bad_tls_rows = True, 0

for tid in TRIALS:
    tdir = BASE / tid
    meta = json.loads((tdir / "trial-meta.json").read_text())
    zero_dt, rec_dt = parse_ts(meta["revocation_verified_utc"]), parse_ts(meta["recovery_verified_utc"])
    core_start, core_end = zero_dt + timedelta(seconds=2), rec_dt - timedelta(seconds=4)
    dur_s = (rec_dt - zero_dt).total_seconds()
    trial_windows.append({"trial_id": tid, "duration_s": round(dur_s, 3)})

    w_rows = load_json_stream(tdir / "watcher.jsonl")
    w_states = Counter(r.get("state") for r in w_rows)
    pre_cnt = json.loads((tdir / "snap-pre-outage.json").read_text()).get("active_count")
    out_cnt = json.loads((tdir / "snap-outage-empty.json").read_text()).get("active_count")
    post_cnt = json.loads((tdir / "snap-post-recovery.json").read_text()).get("active_count")

    rows_by_pol = {pol: [json.loads(l) for l in (tdir / f"{pol}.jsonl").read_text().splitlines() if l.strip()] for pol in POLICIES}
    audit.append({
        "trial_id": tid, "duration_s": round(dur_s, 3), "pre_cnt": pre_cnt, "out_cnt": out_cnt, "post_cnt": post_cnt,
        "watcher_polls": len(w_rows), "scrape_errors": w_states.get("SCRAPE_ERROR", 0),
        "vip_missing": w_states.get("VIP_MISSING", 0), "counts_ok": all(len(v) == 720 for v in rows_by_pol.values()),
    })

    ns_fail_ts = [parse_ts(r["started_utc"]) for r in rows_by_pol["native-single"] if not r.get("success")]
    last_ns_fail = max(ns_fail_ts) if ns_fail_ts else rec_dt

    for pol in POLICIES:
        rows, w_out_rows, core_rows = rows_by_pol[pol], [], []
        for r in rows:
            ts, lat, ok = parse_ts(r["started_utc"]), float(r["latency_ms"]), is_ok(r)
            if r.get("success") and not r.get("tls_verified"):
                all_tls_ok = False; bad_tls_rows += 1
            if not ok:
                error_counts[pol][r.get("error_class") or "unknown"] += 1
            if ts < zero_dt:
                phase_lats[(pol, "pre_revocation")].append(lat)
                if not ok and pol in ("cached-retry", "active-check"):
                    non_outage_fails.append({"trial_id": tid, "policy": pol, "phase": "pre_revocation", "seq": r.get("seq"), "delta_to_zero_s": round((ts - zero_dt).total_seconds(), 3), "error_class": r.get("error_class"), "latency_ms": lat})
            elif zero_dt <= ts < rec_dt:
                w_out_rows.append(r); phase_lats[(pol, "watcher_outage")].append(lat)
                if not ok: outage_error_counts[pol][r.get("error_class") or "unknown"] += 1
                if core_start <= ts < core_end:
                    core_rows.append(r); phase_lats[(pol, "core_outage")].append(lat)
            else:
                phase_lats[(pol, "post_recovery")].append(lat)
                if not ok and pol in ("cached-retry", "active-check"):
                    non_outage_fails.append({"trial_id": tid, "policy": pol, "phase": "post_recovery", "seq": r.get("seq"), "delta_from_rec_s": round((ts - rec_dt).total_seconds(), 3), "error_class": r.get("error_class"), "latency_ms": lat})

        tot_ok = sum(1 for r in rows if is_ok(r))
        w_out_ok = sum(1 for r in w_out_rows if is_ok(r))
        core_ok = sum(1 for r in core_rows if is_ok(r))
        core_lats = [float(r["latency_ms"]) for r in core_rows]
        fb_ok = sum(1 for r in rows if is_ok(r) and r.get("path_used") == "fallback")
        bypass_1att = sum(1 for r in core_rows if is_ok(r) and r.get("path_used") == "fallback" and attempt_count(r) == 1)

        rec_lag_vs_ns_s = None
        if pol in ("cached-retry", "active-check"):
            fb_idxs = [i for i, r in enumerate(rows) if r.get("path_used") == "fallback"]
            if fb_idxs:
                for r in rows[fb_idxs[-1] + 1:]:
                    if is_ok(r) and r.get("path_used") == "native":
                        rec_lag_vs_ns_s = (parse_ts(r["started_utc"]) - last_ns_fail).total_seconds()
                        recovery_lags[pol].append(rec_lag_vs_ns_s)
                        break

        per_trial.append({
            "trial_id": tid, "duration_s": round(dur_s, 3), "policy": pol,
            "total_n": len(rows), "total_ok": tot_ok, "total_avail_pct": round(100.0 * tot_ok / len(rows), 4),
            "watcher_outage_n": len(w_out_rows), "watcher_outage_ok": w_out_ok, "watcher_outage_pct": round(100.0 * w_out_ok / len(w_out_rows), 4),
            "core_outage_n": len(core_rows), "core_outage_ok": core_ok, "core_outage_pct": round(100.0 * core_ok / len(core_rows), 4),
            "core_p50_ms": round(pct(core_lats, 50), 3), "core_p95_ms": round(pct(core_lats, 95), 3),
            "core_p99_ms": round(pct(core_lats, 99), 3), "core_max_ms": round(max(core_lats), 3),
            "core_1att_bypass_pct": round(100.0 * bypass_1att / len(core_rows), 2) if core_rows else 0.0,
            "fallback_ok_n": fb_ok, "rec_lag_vs_ns_last_fail_s": round(rec_lag_vs_ns_s, 3) if rec_lag_vs_ns_s is not None else None,
        })

policy_summary = []
for pol in POLICIES:
    sub = [r for r in per_trial if r["policy"] == pol]
    tot_ok, tot_n = sum(r["total_ok"] for r in sub), sum(r["total_n"] for r in sub)
    c_ok, c_n = sum(r["core_outage_ok"] for r in sub), sum(r["core_outage_n"] for r in sub)
    m_av, sd_av, lo_av, hi_av = mean_sd_ci([r["core_outage_pct"] for r in sub])
    m_p50, _, lo_p50, hi_p50 = mean_sd_ci([r["core_p50_ms"] for r in sub])
    m_p95, _, lo_p95, hi_p95 = mean_sd_ci([r["core_p95_ms"] for r in sub])
    m_byp, _, _, _ = mean_sd_ci([r["core_1att_bypass_pct"] for r in sub])
    clats = phase_lats[(pol, "core_outage")]
    policy_summary.append({
        "policy": pol, "total_ok": tot_ok, "total_n": tot_n, "total_avail_pct": round(100.0 * tot_ok / tot_n, 3),
        "core_outage_ok": c_ok, "core_outage_n": c_n, "core_outage_pct_pooled": round(100.0 * c_ok / c_n, 3),
        "core_avail_mean": round(m_av, 3), "core_avail_sd": round(sd_av, 3),
        "core_avail_ci95_lo": round(lo_av, 3), "core_avail_ci95_hi": round(hi_av, 3),
        "core_p50_mean_ms": round(m_p50, 3), "core_p50_ci95_lo": round(lo_p50, 3), "core_p50_ci95_hi": round(hi_p50, 3),
        "core_p95_mean_ms": round(m_p95, 3), "core_p95_ci95_lo": round(lo_p95, 3), "core_p95_ci95_hi": round(hi_p95, 3),
        "core_pooled_p95_ms": round(pct(clats, 95), 3), "core_pooled_p99_ms": round(pct(clats, 99), 3),
        "core_pooled_max_ms": round(max(clats), 3), "core_1att_bypass_pct_mean": round(m_byp, 2),
    })

def paired_row(metric, a, b):
    diffs = [x - y for x, y in zip([r[metric] for r in per_trial if r["policy"] == a],
                                   [r[metric] for r in per_trial if r["policy"] == b])]
    m, sd, lo, hi = mean_sd_ci(diffs)
    return {"metric": metric, "policy_a": a, "policy_b": b, "mean_diff_a_minus_b": round(m, 3),
            "sd_diff": round(sd, 3), "ci95_lo": round(lo, 3), "ci95_hi": round(hi, 3),
            "exact_perm_p_two_sided": round(exact_perm_p(diffs), 6)}

paired_tests = [
    paired_row("core_outage_pct", "cached-retry", "native-single"),
    paired_row("core_outage_pct", "cached-retry", "native-retry"),
    paired_row("core_outage_pct", "active-check", "native-single"),
    paired_row("core_outage_pct", "active-check", "native-retry"),
    paired_row("core_outage_pct", "active-check", "cached-retry"),
    paired_row("core_p50_ms", "active-check", "cached-retry"),
    paired_row("core_p95_ms", "active-check", "cached-retry"),
    paired_row("core_p50_ms", "cached-retry", "native-retry"),
    paired_row("core_p50_ms", "active-check", "native-retry"),
    paired_row("core_p95_ms", "active-check", "native-retry"),
]

for name, data in [("step10-c3-per-trial.csv", per_trial), ("step10-c3-policy-summary.csv", policy_summary), ("step10-c3-paired-tests.csv", paired_tests)]:
    with (OUT / name).open("w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(data[0].keys())); w.writeheader(); w.writerows(data)

durs = [w["duration_s"] for w in trial_windows]
summary_json = {
    "condition": "rq2-condition3-netem-62.4ms", "rtt_calibration": rtt_phases,
    "audit": {
        "trials": audit, "all_counts_720": all(a["counts_ok"] for a in audit),
        "total_scrape_errors": sum(a["scrape_errors"] for a in audit), "total_vip_missing": sum(a["vip_missing"] for a in audit),
        "all_success_tls_verified": all_tls_ok, "bad_tls_rows": bad_tls_rows,
        "total_outage_duration_s": round(sum(durs), 3), "mean_outage_duration_s": round(statistics.mean(durs), 3),
        "min_outage_duration_s": round(min(durs), 3), "max_outage_duration_s": round(max(durs), 3),
    },
    "policy_summary": policy_summary, "paired_tests": paired_tests,
    "error_taxonomy_all": {pol: dict(c) for pol, c in error_counts.items()},
    "error_taxonomy_outage": {pol: dict(c) for pol, c in outage_error_counts.items()},
    "non_outage_fallback_fails": non_outage_fails,
    "recovery_lags_summary": {pol: {"vs_ns_last_fail_s_mean": round(statistics.mean(v), 3), "vs_ns_last_fail_s_range": [round(min(v), 3), round(max(v), 3)]}
                              for pol, v in recovery_lags.items() if v},
}
(OUT / "step10-c3-summary.json").write_text(json.dumps(summary_json, indent=2))

manifest_lines = [f"{hashlib.sha256(f.read_bytes()).hexdigest()}  {f.relative_to(BASE)}"
                  for f in sorted(BASE.rglob("*"))
                  if f.is_file() and f.name != "SHA256SUMS.txt" and ("trial-" in str(f) or "summary/" in str(f) or f.name.startswith("rtt-"))]
(OUT / "SHA256SUMS.txt").write_text("\n".join(manifest_lines) + "\n")

a = summary_json["audit"]
print("=== STEP 10 CONDITION 3 INTEGRITY AUDIT (n = 10 PAIRED TRIALS, ~62.4ms RTT) ===")
print(f"All 40 JSONLs == 720 rows : {a['all_counts_720']}")
print(f"SCRAPE_ERROR / VIP_MISSING: {a['total_scrape_errors']} / {a['total_vip_missing']}")
print(f"All OK rows tls_verified  : {a['all_success_tls_verified']} (bad={a['bad_tls_rows']})")
print(f"Outage duration (s)       : total={a['total_outage_duration_s']:.1f} | mean={a['mean_outage_duration_s']:.1f} | range={a['min_outage_duration_s']:.1f}-{a['max_outage_duration_s']:.1f}")
print(f"Pre/Out/Post snapshot cnts: {sorted({(x['pre_cnt'], x['out_cnt'], x['post_cnt']) for x in audit})}")
print("\n=== RTT CALIBRATION AUDIT (baseline -> calibrated -> restored) ===")
for ph in ("baseline", "calibrated", "restored"):
    if ph in rtt_phases:
        r, h = rtt_phases[ph]["tcp_rtt_ms"], rtt_phases[ph]["http_total_ms"]
        print(f"  {ph:10s}: tcp_p50={r['p50']:6.3f} ms (mean={r['mean']:6.3f}, p95={r['p95']:6.3f}) | http_p50={h['p50']:7.3f} ms")
print("\n=== CORE OUTAGE POLICY SUMMARY (+2s after ZERO to -4s before 34/34) ===")
print(f"{'Policy':14s} | {'Total OK':11s} | {'Core OK':11s} | {'Mean% (95% CI)':21s} | {'p50 mean (95% CI)':21s} | {'p95 pooled':10s} | {'p99 pooled':10s} | {'1-Att%':6s}")
print("-" * 124)
for p in policy_summary:
    print(f"{p['policy']:14s} | {p['total_ok']:4d}/{p['total_n']:<6d} | {p['core_outage_ok']:4d}/{p['core_outage_n']:<6d} | {p['core_avail_mean']:5.2f} [{p['core_avail_ci95_lo']:5.2f},{p['core_avail_ci95_hi']:5.2f}] | {p['core_p50_mean_ms']:5.2f} [{p['core_p50_ci95_lo']:5.2f},{p['core_p50_ci95_hi']:5.2f}] | {p['core_pooled_p95_ms']:7.2f} ms | {p['core_pooled_p99_ms']:7.2f} ms | {p['core_1att_bypass_pct_mean']:5.1f}%")
print("\n=== PAIRED EXACT PERMUTATION TESTS (n = 10, 2^10 = 1024 flips) ===")
print(f"{'Metric':16s} | {'Comparison (A - B)':31s} | {'Mean Diff':10s} | {'95% CI':19s} | {'Exact p':9s}")
print("-" * 97)
for t in paired_tests:
    print(f"{t['metric']:16s} | {t['policy_a']} - {t['policy_b']:14s} | {t['mean_diff_a_minus_b']:+10.3f} | [{t['ci95_lo']:+7.3f}, {t['ci95_hi']:+7.3f}] | {t['exact_perm_p_two_sided']:.6f}")
print("\n=== ERROR TAXONOMY (outage vs all) ===")
for pol in POLICIES:
    print(f"  {pol:14s}: outage={dict(outage_error_counts[pol]) or 'none'} | all={dict(error_counts[pol]) or 'none'}")
if non_outage_fails:
    print("\n=== NON-OUTAGE FALLBACK MISSES ===")
    for item in non_outage_fails: print(" ", item)
print(f"\nExported summary JSON/CSVs + SHA256SUMS.txt ({len(manifest_lines)} files) -> {OUT}")
