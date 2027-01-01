# Strengthening Protocol Addendum (Pre-Specified 2027-01-01)

Committed to Git prior to executing Fix 1, Fix 4, Item 8 (ML gate vs. simple breakers), and Item 9 (RQ2 C2 variants). Existing evidence from the 80-outage RQ1 matrix (`post-strengthening-2027-01-01-r2`), original 5-request rogue-CA quarantine run, and 10-trial RQ3 batch remains immutable.

---

## 1. Fix 1 — Paired Fair-Baseline Comparison (`native-retry` vs. `cached-retry` at 300 ms)

- **Objective:** Isolate whether the 100.0% availability observed in R4 and R8 (`full-B`, `mixed`) is caused by the `300 ms` per-attempt timeout alone or by snapshot-backed client fallback.
- **Schedule:** 20 new `300 s` `full-B` `mixed` outages (`echo-mixed`, 1 local / 1 remote) ordered in split TTL blocks:
  - Block 1: 5 × R4 (`30s` TTL)
  - Block 2: 10 × R8 (`0s` TTL, Cilium default)
  - Block 3: 5 × R4 (`30s` TTL)
- **Run IDs & Isolation:** `fix1-b1-R4-rep01..05`, `fix1-b2-R8-rep01..10`, `fix1-b3-R4-rep06..10` stored under `~/rq1-fix1-retry-fair/` (original 80 outages untouched).
- **Timeline:** 15 s healthy baseline -> 300 s active `tc netem` 100% loss on `10.100.1.10` & `10.100.1.11` -> restore -> full recovery + 15 s post-recovery hold. Wall-clock clients (`--count 0 --interval 500ms --deadline=1s`).
- **Concurrent Clients per Outage:**
  1. `native-single` (reference): `--policy native-single`
  2. `native-retry-300ms`: `--policy native-retry --attempt-timeout=300ms --max-native-retries=3 --retry-backoff=50ms`
  3. `cached-retry-300ms`: `--policy cached-retry --attempt-timeout=300ms --max-fallback-attempts=2 --snapshot-ttl=240s --quarantine-ttl=6s --snapshot-file <atomic 30s refresh>`
- **Exclusion Rules:** Same four rules as the 80-outage matrix (`1L/1R` start state, live `tc` confirmation on both nodes, `max_watcher_gap_s <= 10`, complete non-corrupt JSONL logs).
- **Primary Endpoint & Statistical Test:** 10-second time-slice availability during the 300 s fault window. Within each outage, compute paired difference `cached-retry-300ms - native-retry-300ms` and run the exact two-sided paired sign-flip test (`2^10 = 1,024` sign flips) separately for R4 and R8 with Holm-Bonferroni correction across the two families. Also report plain availability, `p50`, and `p95` latency for all three clients.

---

## 2. Fix 4 — 20-Request Unquarantined Rogue-CA Certificate Verification

- **Objective:** Verify that every individual request performs a live TLS chain check against an untrusted CA (`CN=rogue-ca`) presenting the exact legitimate SAN (`DNS:echo-tls.fyp-mesh.svc.cluster.local`), independent of quarantine suppression.
- **Flags:** `--policy cached-retry --count 20 --interval 7s --quarantine-ttl=6s --max-fallback-attempts=1 --snapshot-ttl=240s --deadline=1s` (interval `7s > quarantine-ttl 6s`).
- **Acceptance Criteria:** 20/20 fallback attempts executed, 20/20 rejected with `tls_ca_untrusted`, 0/20 accepted. Original 5-request run (`run-20261231-201530Z`) is retained separately as the quarantine containment test.

---

## 3. Item 8 — ML Gate vs. Simple Circuit Breakers (Thresholds 1, 2, 3)

- **Model Freeze:** Keep `/etc/fyp-model/model-weights.json` unchanged (no retraining, no threshold tuning).
- **Concurrent Clients (6 per outage, distinct output files):**
  1. `cached-retry`
  2. `active-check` (`--probe-interval=1s --probe-timeout=300ms`)
  3. `ml-gate` (`--model-file /etc/fyp-model/model-weights.json --gate-cooldown=5s`)
  4. `cb-1` (`--policy circuit-breaker --cb-fail-threshold=1 --gate-cooldown=5s`)
  5. `cb-2` (`--policy circuit-breaker --cb-fail-threshold=2 --gate-cooldown=5s`)
  6. `cb-3` (`--policy circuit-breaker --cb-fail-threshold=3 --gate-cooldown=5s`)
- **Matrix:** 40 outages total (`n = 10` per regime: `mesh`, `churn`, `fullb`, `recover`) with fixed wall-clock evaluation window (`60 s` per outage after revocation), `--snapshot-ttl=240s` with `30 s` healthy refresh prior to fault.
- **Pre-Drawn Randomized Restore Times for `recover` (`random.Random(20270101).randint(20, 40)`):**
  - Trials 01–10 (seconds): `[37, 27, 40, 35, 20, 27, 31, 39, 23, 28]`
- **Primary Comparison & Equivalence Margin:** Paired comparison of `ml-gate` vs. `cb-2` via exact paired sign-flip test across all 4 regimes (Holm-corrected). Practical equivalence margin pre-specified as `|mean latency diff| <= 10 ms` and `|availability diff| <= 1.0 percentage point`.

---

## 4. Item 9 — RQ2 Retry & Probing Variants in C2 (10 Outages)

- **Concurrent Clients (5 per outage, 10 C2 churn outages):**
  1. `cr-orig`: `cached-retry`, 1 fallback attempt, no `--attempt-timeout`, `--quarantine-ttl=6s`
  2. `cr-q30`: `cached-retry`, 1 fallback attempt, no `--attempt-timeout`, `--quarantine-ttl=30s`
  3. `cr-imp`: `cached-retry`, `--max-fallback-attempts=2 --attempt-timeout=300ms --quarantine-ttl=6s`
  4. `ac-orig`: `active-check`, `--probe-max-endpoints=0` (all 34 pods)
  5. `ac-light`: `active-check`, `--probe-max-endpoints=3`
- **Reported Metrics:** Success rate (%), `p50` and `p95` latency (ms), and extra requests (retries + background probes) per application request.
