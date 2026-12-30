# Pre-Registered Experimental Strengthening Protocol

- **Date Locked (UTC):** 2026-12-30
- **Baseline Commit SHA:** `450d5c70e9179858354d3b8a6f50742171946905`
- **Fallback Client Image Digest:** `sha256:89e5d5c9296bc6c36b0c4ea88b52a99ddc942e7fa596417b94753cc044ce06e4`
- **Raw Evidence Backup SHA-256:** `5bdd1a31a3d178c5681a7b3fdadc36625c38888341f844713714e32c2df7cb36`
- **Testbed Scope Boundary:** Two-cluster OCI testbed (4 Ubuntu 24.04 `linux/amd64` VMs), Cilium 1.20.6 ClusterMesh (KVStoreMesh), single HTTPS target service (`echo-tls` / `echo-mixed`), Strimzi KRaft Apache Kafka 4.4.0, and low client request rates.

## 1. Objective Exclusion Rules (Applied Identically Across All Experiments)
A run is excluded **only** for one of these pre-specified technical causes unrelated to outcome values:
1. Starting state was not `34/34` active backends for `echo-tls`, or not `1 local + 1 remote` for `echo-mixed`.
2. The target fault was not applied, confirmed via live check (`tc qdisc show` or ClusterMesh state watcher).
3. The ClusterMesh state watcher failed or stalled for more than `10 s`.
4. A client process crashed or produced an incomplete JSONL log.

Every excluded run is preserved on disk with its documented exclusion reason and replaced by a fresh run. No run is ever repeated because of its measured metric value.

## 2. Planned Conditions, Primary Measures & Statistical Tests

| Experiment | Conditions & Runs | Primary Measure | Statistical / Decision Rule |
| :--- | :--- | :--- | :--- |
| **RQ1: TTL x Faults** | 8 conditions (R1-R8: `30s` vs `0s` TTL across 4 fault/layout pairs); target `n = 10` outages/condition (80 total; minimum `n = 5` / 40 total if time-constrained); uniform `15 s` healthy -> `300 s` fault -> restore -> full recovery; split TTL blocks (5x `30s`, 10x `0s`, 5x `30s`) with shuffled pairs per round; clients run by wall-clock time (`--count 0`). | Mean of 10-second slice success rates averaged across the `300 s` fault window (also report plain success rate, revocation time, median & p95 latency). | Exact two-sample permutation test (`30s` vs `0s`) for each of the 4 pairs with Holm correction (alpha = `0.05`). |
| **RQ2: Fallback Variants (Additional Analysis)** | 5 variants run concurrently in 10 paired C2 outages: `cached-retry` (original 6 s quarantine; 30 s quarantine; 2-pod + 300 ms `--attempt-timeout`) and `active-check` (all 34 pods; light 3 pods via `--probe-max-endpoints=3`). Original Step 10 runs remain primary result. | Success rate, median & p95 latency, and extra background/retry requests per application request. | Paired descriptive comparison across the 10 C2 outages; highlight probe-cost trade-off. |
| **RQ3: Kafka Dual-Bootstrap & Recovery** | 10 outages with 3 concurrent producers: `warm`, `fresh` (mesh VIP only), and `fresh-dual` (`kafka-mesh-bootstrap:9094,10.100.2.11:32095`); `--count 180` with restore triggered `35 s` post-fault. | Fault-phase acknowledged count (records 1-30) and post-restore recovery time (seconds from UTC restore to first acknowledged record, verified against consumer log). | Descriptive summary across 10 outages per producer. |
| **Security: Untrusted CA** | 1 rogue pod serving valid SAN (`echo-tls.fyp-mesh.svc.cluster.local`) signed by an untrusted CA; 5 requests via `cached-retry`. | Acceptance count (target `0/5`), first error class (`tls_ca_untrusted`), and immediate quarantine confirmation. | Pass/fail verification with raw JSONL logs archived under `docs/evidence/step9/`. |
| **ML Gate vs. Simple Rules (Optional)** | Frozen `model-weights.json` (no retraining); 6 concurrent clients (`cached-retry`, `circuit-breaker` at thresholds 1, 2, 3, `ml-gate`, `active-check`) across 40 fixed-duration outages (10 each of `mesh`, `churn`, `fullb`, `recover`); `240 s` snapshot TTL refreshed every `30 s` while healthy. | Paired difference in `fullb` mean request latency between `ml-gate` and threshold-2 `circuit-breaker` (also report `churn` availability and `recover` lag). | **ML helps:** >= 10 ms lower mean latency in `fullb` with 95% CI excluding 0 and no loss in `churn`. **No practical difference:** full 95% CI within +/- 10 ms. |

## 3. Pre-Generated Randomized Restore Times for ML `recover` Regime (20-40 s, Seed 20261230)
Committed prior to any new `recover` execution to eliminate half-open cooldown timer phase alignment:
`[27, 34, 21, 38, 25, 31, 23, 39, 29, 36]` seconds.
