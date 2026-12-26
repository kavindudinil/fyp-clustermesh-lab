# Protocol Amendment — Step 10 Empirical Evaluation

- **Date:** 2026-12-25
- **Applies To:** Step 1 Frozen Experiment Protocol (`RQ1` & `RQ2`)
- **Status:** Active (Step 10 Closed; Cleared for Step 11)

## Summary of Approved Deviations

| Parameter | Step 1 Frozen Baseline | Executed Step 10 Setting | Rationale & Impact |
| :--- | :--- | :--- | :--- |
| **RQ1 Replication (`R2–R8`)** | `>= 10` outages per cell (`>= 80` runs) | `R1` backed by C1 (`n = 10`); `R2–R8` executed at `n = 1` (`7` runs) | `R2–R8` characterize coarse, deterministic failure regimes (`0%` vs. `~50%` vs. `100%`; `connect_refused` vs. `1,000 ms` `deadline_exceeded`; revoked vs. pinned BPF state). Full inferential replication (`n = 10`, exact `p = 0.001953`) is concentrated on `RQ2` (`C1–C3`, 30 outages) and `R1`. `R2–R8` are formally scoped as deterministic regime characterizations; scripts remain archived in `scripts/step10-rq1/` if `n = 3` repeatability is later requested. |
| **Client Request Rate** | `1 req/s` (`1,000 ms` interval) | `2 req/s` (`--interval 500ms`) | Doubles per-outage sample density for tighter percentile estimation. Stage 10.1 solo-vs-concurrent rehearsal (`240/240` OK, `p50` within `0.4 ms`) verified zero socket contention or CPU throttling at `8 req/s` aggregate across 4 concurrent policies. |
| **Fault Window Duration** | Fixed `240 s` fault window | Event-driven (`Grace` + `45 s` post-revocation hold) for `30s` TTL; fixed `120 s` window (`+10s..120s` steady slice) for `0s` TTL | Under Cilium `1.20.6` `kvstoremesh`, `30s` TTL revocation varies naturally (`~135–168 s`), making an event-driven post-revocation hold cleaner than a fixed wall-clock cutoff. Under `0s` TTL, revocation is disabled indefinitely, so a fixed `120 s` fault window with continuous `3 s` watcher polling cleanly proves non-revocation and steady-state failure behavior. |
| **Availability Window Label** | "Outage availability" | Explicitly labeled **Post-Revocation Core Outage `[+2s after VERIFIED_ZERO, -4s before 34/34 recovery]`** vs. **Full-Fault / Grace Window** | Prevents conflating `0.0%` post-revocation native availability with full-fault availability (which includes the pre-revocation grace window where `mesh-only` traffic stays at `100%`). |
