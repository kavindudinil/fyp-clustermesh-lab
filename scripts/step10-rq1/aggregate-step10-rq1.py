#!/usr/bin/env python3
import csv, hashlib, json
from collections import Counter
from datetime import datetime, timedelta
from pathlib import Path

BASE = Path.home() / "step10-rq1-evidence"
OUT = BASE / "summary"
OUT.mkdir(parents=True, exist_ok=True)
CELLS = ["R2", "R3", "R4", "R5", "R6", "R7", "R8"]
POLICIES = ["native-single", "native-retry"]

ts = lambda s: datetime.fromisoformat(s.replace("Z", "+00:00"))
pct = lambda v, p: round(sorted(v)[min(len(v)-1, int(round((p/100.0)*(len(v)-1))))], 3) if v else None
is_ok = lambda r: bool(r.get("success")) and bool(r.get("tls_verified"))

def summarize_window(rows):
    ok = sum(1 for r in rows if is_ok(r))
    lats = [float(r["latency_ms"]) for r in rows]
    errs = dict(Counter((r.get("error_class") or "unknown") for r in rows if not is_ok(r)))
    return {
        "n": len(rows), "ok": ok, "avail_pct": round(100.0 * ok / len(rows), 2) if rows else None,
        "p50_ms": pct(lats, 50), "p95_ms": pct(lats, 95), "errors": errs
    }

matrix_rows, audit = [], []
bad_tls = 0

for cid in CELLS:
    cdir = BASE / cid
    meta = json.loads((cdir / "cell-meta.json").read_text())
    w_rows = [json.loads(l) for l in (cdir / "watcher.jsonl").read_text().splitlines() if l.strip()]
    w_states = Counter(r.get("state") for r in w_rows)
    ttl = meta["kvstoremesh_ttl"]
    revoked = True if ttl == "30s" else bool(meta.get("revoked"))
    fu = ts(meta["fault_prompt_utc"])
    rc = ts(meta["recovery_verified_utc"])
    f_to_r = round((ts(meta["remote_revoked_utc"]) - fu).total_seconds(), 2) if ttl == "30s" else None
    r_to_rec = round((rc - ts(meta["remote_revoked_utc"])).total_seconds(), 2) if ttl == "30s" else None

    audit.append({
        "cell_id": cid, "ttl": ttl, "fault": meta["fault_mode"], "layout": meta["backend_layout"],
        "watcher_polls": len(w_rows), "scrape_errors": w_states.get("SCRAPE_ERROR", 0),
        "vip_missing": w_states.get("VIP_MISSING", 0), "revoked": revoked
    })

    for pol in POLICIES:
        rows = [json.loads(l) for l in (cdir / f"{pol}.jsonl").read_text().splitlines() if l.strip()]
        bad_tls += sum(1 for r in rows if r.get("success") and not r.get("tls_verified"))
        if ttl == "30s":
            rv = ts(meta["remote_revoked_utc"])
            w1 = summarize_window([r for r in rows if fu <= ts(r["started_utc"]) < rv])
            w2 = summarize_window([r for r in rows if rv <= ts(r["started_utc"]) < rc])
        else:
            f_start, f_end = fu + timedelta(seconds=10), ts(meta["restore_prompt_utc"])
            w1 = summarize_window([r for r in rows if f_start <= ts(r["started_utc"]) < f_end])
            w2 = {"n": 0, "ok": 0, "avail_pct": None, "p50_ms": None, "p95_ms": None, "errors": {}}

        matrix_rows.append({
            "cell_id": cid, "ttl": ttl, "fault_mode": meta["fault_mode"], "layout": meta["backend_layout"],
            "policy": pol, "revoked": revoked, "fault_to_revoked_s": f_to_r, "revoked_to_recovery_s": r_to_rec,
            "min_remote_observed": 0 if ttl == "30s" else meta.get("min_remote_observed"),
            "phase1_label": "grace_F_to_R" if ttl == "30s" else "fault_10s_to_120s",
            "phase1_ok": w1["ok"], "phase1_n": w1["n"], "phase1_avail_pct": w1["avail_pct"],
            "phase1_p50_ms": w1["p50_ms"], "phase1_p95_ms": w1["p95_ms"], "phase1_errors": json.dumps(w1["errors"]),
            "phase2_ok": w2["ok"], "phase2_n": w2["n"], "phase2_avail_pct": w2["avail_pct"],
            "phase2_p50_ms": w2["p50_ms"], "phase2_p95_ms": w2["p95_ms"], "phase2_errors": json.dumps(w2["errors"]),
        })

with (OUT / "step10-rq1-matrix.csv").open("w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=list(matrix_rows[0].keys())); w.writeheader(); w.writerows(matrix_rows)

summary = {
    "experiment": "step10-rq1-matrix-R2-to-R8",
    "r1_reference": "RQ2 Condition 1 (step10-c1, n=10 paired trials, ttl=30s, fault=mesh-only, layout=remote-only)",
    "audit": {
        "cells_audited": len(audit), "total_scrape_errors": sum(a["scrape_errors"] for a in audit),
        "total_vip_missing": sum(a["vip_missing"] for a in audit), "bad_tls_rows": bad_tls, "cells": audit
    },
    "matrix": matrix_rows
}
(OUT / "step10-rq1-summary.json").write_text(json.dumps(summary, indent=2))

manifest = [f"{hashlib.sha256(f.read_bytes()).hexdigest()}  {f.relative_to(BASE)}"
            for f in sorted(BASE.rglob("*"))
            if f.is_file() and f.name != "SHA256SUMS.txt" and (any(f.relative_to(BASE).parts[0] == c for c in CELLS) or "summary/" in str(f))]
(OUT / "SHA256SUMS.txt").write_text("\n".join(manifest) + "\n")

a = summary["audit"]
print("=== STEP 10 RQ1 MATRIX AUDIT (R2-R8) ===")
print(f"Cells: {a['cells_audited']}/7 | SCRAPE_ERROR: {a['total_scrape_errors']} | VIP_MISSING: {a['total_vip_missing']} | bad_tls: {a['bad_tls_rows']}")
print(f"{'Cell':4s} | {'TTL':3s} | {'Fault':9s} | {'Layout':11s} | {'Policy':13s} | {'Rev':5s} | {'Phase1 OK% (p50)':18s} | {'Phase2 OK% (p50)':18s}")
print("-" * 100)
for r in matrix_rows:
    p1 = f"{r['phase1_avail_pct']:5.1f}% ({r['phase1_p50_ms']:6.1f}ms)"
    p2 = f"{r['phase2_avail_pct']:5.1f}% ({r['phase2_p50_ms']:6.1f}ms)" if r['phase2_avail_pct'] is not None else "n/a (never revoked)"
    print(f"{r['cell_id']:4s} | {r['ttl']:3s} | {r['fault_mode']:9s} | {r['layout']:11s} | {r['policy']:13s} | {str(r['revoked']):5s} | {p1:18s} | {p2:18s}")
print(f"\nExported summary JSON/CSV + SHA256SUMS.txt ({len(manifest)} files) -> {OUT}")
