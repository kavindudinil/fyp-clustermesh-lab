#!/usr/bin/env python3
import csv
import json
import sys
from datetime import datetime
from pathlib import Path
import numpy as np

def parse_ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()

def load_jsonl(p):
    return [json.loads(l) for l in p.read_text().splitlines() if l.strip()]

base = Path(sys.argv[1]) if len(sys.argv) > 1 else Path.home() / "rq3-strengthening"
runs_dir = base / "runs"
summary_dir = base / "summary"
summary_dir.mkdir(parents=True, exist_ok=True)

ROLES = ["warm", "fresh", "fresh-dual"]
results = []

for meta_file in sorted(runs_dir.glob("*/trial-meta.json")):
    d = meta_file.parent
    m = json.loads(meta_file.read_text())
    rid = m["run_id"]
    restore_t = parse_ts(m["restore_utc"])
    vip_rec_t = parse_ts(m["vip_recovered_utc"]) if m.get("vip_recovered_utc") else None
    vip_rec_s = (vip_rec_t - restore_t) if vip_rec_t is not None else None

    cons_rows = load_jsonl(d / f"consumer-{rid}.jsonl")
    cons_ids = {r: set() for r in ROLES}
    for row in cons_rows:
        if row.get("event") == "consumed" and row.get("phase") == "measured":
            role = row.get("producer_role")
            if role in cons_ids:
                cons_ids[role].add(int(row["msg_id"]))

    role_stats = {}
    for role in ROLES:
        prows = load_jsonl(d / f"producer-{rid}-{role}.jsonl")
        acked_rows = [r for r in prows if r.get("event") == "acked"]
        acked_by_id = {int(r["msg_id"]): r for r in acked_rows}
        acked_ids = set(acked_by_id.keys())
        verified_ids = acked_ids & cons_ids[role]

        fault_acked = sum(1 for mid in range(1, 31) if mid in verified_ids)
        total_acked = len(verified_ids)
        missing_in_cons = len(acked_ids - cons_ids[role])
        unacked_in_cons = len(cons_ids[role] - acked_ids)

        # First consumer-verified acked record at or after restore_utc
        post_restore = sorted(
            (parse_ts(r["utc"]), int(r["msg_id"]))
            for mid, r in acked_by_id.items()
            if mid in verified_ids and parse_ts(r["utc"]) >= restore_t
        )
        first_post_t, first_post_id = (post_restore[0] if post_restore else (None, None))
        rec_s = (first_post_t - restore_t) if first_post_t is not None else None
        after_vip_s = (first_post_t - vip_rec_t) if (first_post_t is not None and vip_rec_t is not None) else None

        ack_lats = [float(r["ack_ms"]) for mid, r in acked_by_id.items() if mid in verified_ids]
        role_stats[role] = {
            "fault_1_30_acked": fault_acked,
            "total_acked_verified": total_acked,
            "missing_in_consumer": missing_in_cons,
            "unacked_in_consumer": unacked_in_cons,
            "first_post_restore_msg_id": first_post_id,
            "recovery_s_from_restore": rec_s,
            "recovery_s_after_vip": after_vip_s,
            "p50_ack_ms": float(np.percentile(ack_lats, 50)) if ack_lats else None,
            "p95_ack_ms": float(np.percentile(ack_lats, 95)) if ack_lats else None,
        }

    results.append({
        "run_id": rid,
        "is_rehearsal": "rehearsal" in rid,
        "revocation_status": m["revocation_status"],
        "vip_recover_s": vip_rec_s,
        "roles": role_stats,
    })

prod = [r for r in results if not r["is_rehearsal"]]
target = prod if prod else results

print(f"\n=== RQ3 STRENGTHENING SUMMARY ({len(results)} total runs | {len(prod)} batch trials) ===")
print(f"{'Run ID':18s} {'VIPRec':>7s} | {'Warm(1-30 / All / Rec)':>22s} | {'Fresh(1-30 / All / Rec)':>24s} | {'Dual(1-30 / All / Rec)':>22s} | {'ConsErr'}")
print("-" * 108)
for r in target:
    vr = f"{r['vip_recover_s']:5.1f}s" if r["vip_recover_s"] is not None else "  N/A "
    def fmt(role):
        s = r["roles"][role]
        rt = f"{s['recovery_s_from_restore']:.1f}s" if s["recovery_s_from_restore"] is not None else "NONE"
        return f"{s['fault_1_30_acked']:2d}/30 {s['total_acked_verified']:3d}/180 {rt:>6s}"
    cerr = sum(r["roles"][ro]["missing_in_consumer"] + r["roles"][ro]["unacked_in_consumer"] for ro in ROLES)
    print(f"{r['run_id']:18s} {vr:>7s} | {fmt('warm'):>22s} | {fmt('fresh'):>24s} | {fmt('fresh-dual'):>22s} | {cerr}")

if len(target) >= 1:
    print("\n=== POOLED BY ROLE ===")
    print(f"{'Role':12s} {'n':>3s} | {'Fault(1-30)':>12s} | {'Total(1-180)':>13s} | {'RecFromRestore(s)':>19s} | {'RecAfterVIP(s)':>15s} | {'ConsMismatch'}")
    print("-" * 92)
    for role in ROLES:
        f30 = [r["roles"][role]["fault_1_30_acked"] for r in target]
        tot = [r["roles"][role]["total_acked_verified"] for r in target]
        rec = [r["roles"][role]["recovery_s_from_restore"] for r in target if r["roles"][role]["recovery_s_from_restore"] is not None]
        avip = [r["roles"][role]["recovery_s_after_vip"] for r in target if r["roles"][role]["recovery_s_after_vip"] is not None]
        mis = sum(r["roles"][role]["missing_in_consumer"] + r["roles"][role]["unacked_in_consumer"] for r in target)
        rec_s = f"{np.mean(rec):5.2f}±{np.std(rec,ddof=1) if len(rec)>1 else 0:4.2f} [{min(rec):.1f}-{max(rec):.1f}]" if rec else "NONE"
        avip_s = f"{np.mean(avip):5.2f}±{np.std(avip,ddof=1) if len(avip)>1 else 0:4.2f}" if avip else "NONE"
        print(f"{role:12s} {len(target):3d} | {np.mean(f30):5.2f}/30     | {np.mean(tot):6.2f}/180    | {rec_s:>19s} | {avip_s:>15s} | {mis}")

with (summary_dir / "rq3-strengthening-per-trial.csv").open("w", newline="") as f:
    w = csv.writer(f)
    w.writerow(["run_id","vip_recover_s","role","fault_1_30_acked","total_acked_verified","missing_in_consumer","unacked_in_consumer","first_post_restore_msg_id","recovery_s_from_restore","recovery_s_after_vip","p50_ack_ms","p95_ack_ms"])
    for r in target:
        for role in ROLES:
            s = r["roles"][role]
            w.writerow([
                r["run_id"],
                f"{r['vip_recover_s']:.3f}" if r["vip_recover_s"] is not None else "",
                role, s["fault_1_30_acked"], s["total_acked_verified"],
                s["missing_in_consumer"], s["unacked_in_consumer"],
                s["first_post_restore_msg_id"] or "",
                f"{s['recovery_s_from_restore']:.3f}" if s["recovery_s_from_restore"] is not None else "",
                f"{s['recovery_s_after_vip']:.3f}" if s["recovery_s_after_vip"] is not None else "",
                f"{s['p50_ack_ms']:.3f}" if s["p50_ack_ms"] is not None else "",
                f"{s['p95_ack_ms']:.3f}" if s["p95_ack_ms"] is not None else "",
            ])

(summary_dir / "rq3-strengthening-summary.json").write_text(json.dumps({"trials": results}, indent=2))
print(f"\n[OK] Wrote {summary_dir / 'rq3-strengthening-summary.json'} and rq3-strengthening-per-trial.csv")
