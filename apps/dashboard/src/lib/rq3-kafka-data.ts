import fs from "node:fs";
import path from "node:path";

export interface Rq3TrialRow {
  run_id: string;
  revocation: string;
  rev_sec: number | null;
  nodeport_ok: boolean;
  warm_acked: number;
  warm_consumed: number;
  warm_p50_ms: number | null;
  warm_p95_ms: number | null;
  fresh_submitted: number;
  fresh_pre_err: number;
  fresh_acked: number;
  fresh_consumed: number;
  dups: number;
  timeout_but_cons: number;
}

export interface Rq3SummaryFile {
  total_trials: number;
  verified_zero_trials: number;
  unobserved_timeout_count: number;
  mean_paired_diff: number;
  exact_perm_p_two_sided: number;
  trials: Rq3TrialRow[];
}

export interface Rq3KafkaDashboardData {
  source: "disk" | "embedded";
  summary: Rq3SummaryFile;
  lockedFileCount: number;
  baseline: {
    sent: number;
    acked: number;
    consumed: number;
    errors: number;
    duplicates: number;
  };
  rehearsal: {
    runId: string;
    warmAcked: number;
    warmConsumed: number;
    freshSubmitted: number;
    freshPreSubmitErrors: number;
    freshConsumed: number;
  };
  aggregates: {
    warmScheduledTotal: number;
    warmAckedTotal: number;
    warmConsumedTotal: number;
    freshScheduledTotal: number;
    freshSubmittedTotal: number;
    freshPreErrTotal: number;
    freshAckedTotal: number;
    freshConsumedTotal: number;
    dupsTotal: number;
    timeoutButConsTotal: number;
    nodeportOkCount: number;
    revSecMin: number;
    revSecMax: number;
    revSecMean: number;
    warmP50Min: number;
    warmP50Max: number;
    warmP95Min: number;
    warmP95Max: number;
  };
}

const EMBEDDED_SUMMARY: Rq3SummaryFile = {
  total_trials: 10,
  verified_zero_trials: 10,
  unobserved_timeout_count: 0,
  mean_paired_diff: 30,
  exact_perm_p_two_sided: 0.001953125,
  trials: [
    { run_id: "rq3-trial-01", revocation: "VERIFIED_ZERO", rev_sec: 117, nodeport_ok: true, warm_acked: 30, warm_consumed: 30, warm_p50_ms: 2.998, warm_p95_ms: 5.567, fresh_submitted: 0, fresh_pre_err: 30, fresh_acked: 0, fresh_consumed: 0, dups: 0, timeout_but_cons: 0 },
    { run_id: "rq3-trial-02", revocation: "VERIFIED_ZERO", rev_sec: 102, nodeport_ok: true, warm_acked: 30, warm_consumed: 30, warm_p50_ms: 2.977, warm_p95_ms: 7.485, fresh_submitted: 0, fresh_pre_err: 30, fresh_acked: 0, fresh_consumed: 0, dups: 0, timeout_but_cons: 0 },
    { run_id: "rq3-trial-03", revocation: "VERIFIED_ZERO", rev_sec: 103, nodeport_ok: true, warm_acked: 30, warm_consumed: 30, warm_p50_ms: 2.829, warm_p95_ms: 3.421, fresh_submitted: 0, fresh_pre_err: 30, fresh_acked: 0, fresh_consumed: 0, dups: 0, timeout_but_cons: 0 },
    { run_id: "rq3-trial-04", revocation: "VERIFIED_ZERO", rev_sec: 132, nodeport_ok: true, warm_acked: 30, warm_consumed: 30, warm_p50_ms: 2.949, warm_p95_ms: 3.767, fresh_submitted: 0, fresh_pre_err: 30, fresh_acked: 0, fresh_consumed: 0, dups: 0, timeout_but_cons: 0 },
    { run_id: "rq3-trial-05", revocation: "VERIFIED_ZERO", rev_sec: 139, nodeport_ok: true, warm_acked: 30, warm_consumed: 30, warm_p50_ms: 3.027, warm_p95_ms: 4.79, fresh_submitted: 0, fresh_pre_err: 30, fresh_acked: 0, fresh_consumed: 0, dups: 0, timeout_but_cons: 0 },
    { run_id: "rq3-trial-06", revocation: "VERIFIED_ZERO", rev_sec: 139, nodeport_ok: true, warm_acked: 30, warm_consumed: 30, warm_p50_ms: 2.904, warm_p95_ms: 4.863, fresh_submitted: 0, fresh_pre_err: 30, fresh_acked: 0, fresh_consumed: 0, dups: 0, timeout_but_cons: 0 },
    { run_id: "rq3-trial-07", revocation: "VERIFIED_ZERO", rev_sec: 134, nodeport_ok: true, warm_acked: 30, warm_consumed: 30, warm_p50_ms: 3.064, warm_p95_ms: 4.98, fresh_submitted: 0, fresh_pre_err: 30, fresh_acked: 0, fresh_consumed: 0, dups: 0, timeout_but_cons: 0 },
    { run_id: "rq3-trial-08", revocation: "VERIFIED_ZERO", rev_sec: 128, nodeport_ok: true, warm_acked: 30, warm_consumed: 30, warm_p50_ms: 3.087, warm_p95_ms: 4.554, fresh_submitted: 0, fresh_pre_err: 30, fresh_acked: 0, fresh_consumed: 0, dups: 0, timeout_but_cons: 0 },
    { run_id: "rq3-trial-09", revocation: "VERIFIED_ZERO", rev_sec: 131, nodeport_ok: true, warm_acked: 30, warm_consumed: 30, warm_p50_ms: 2.869, warm_p95_ms: 4.912, fresh_submitted: 0, fresh_pre_err: 30, fresh_acked: 0, fresh_consumed: 0, dups: 0, timeout_but_cons: 0 },
    { run_id: "rq3-trial-10", revocation: "VERIFIED_ZERO", rev_sec: 132, nodeport_ok: true, warm_acked: 30, warm_consumed: 30, warm_p50_ms: 2.843, warm_p95_ms: 6.327, fresh_submitted: 0, fresh_pre_err: 30, fresh_acked: 0, fresh_consumed: 0, dups: 0, timeout_but_cons: 0 },
  ],
};

function resolveStep12Dir(): string | null {
  const candidates = [
    process.env.EVIDENCE_ROOT ? path.join(process.env.EVIDENCE_ROOT, "step12") : "",
    path.resolve(process.cwd(), "../../docs/evidence/step12"),
    path.resolve(process.cwd(), "docs/evidence/step12"),
    path.resolve(process.cwd(), "../docs/evidence/step12"),
  ].filter(Boolean);

  for (const dir of candidates) {
    if (fs.existsSync(path.join(dir, "rq3-summary.json"))) {
      return dir;
    }
  }
  return null;
}

export function loadRq3KafkaData(): Rq3KafkaDashboardData {
  const step12Dir = resolveStep12Dir();
  let source: "disk" | "embedded" = "embedded";
  let summary: Rq3SummaryFile = EMBEDDED_SUMMARY;
  let lockedFileCount = 108;
  let rehearsal = {
    runId: "rehearsal-02",
    warmAcked: 30,
    warmConsumed: 30,
    freshSubmitted: 0,
    freshPreSubmitErrors: 30,
    freshConsumed: 0,
  };

  if (step12Dir) {
    try {
      const raw = fs.readFileSync(path.join(step12Dir, "rq3-summary.json"), "utf8");
      summary = JSON.parse(raw.replace(/^\uFEFF/, "")) as Rq3SummaryFile;
      source = "disk";
    } catch {
      summary = EMBEDDED_SUMMARY;
    }

    const shaPath = path.join(step12Dir, "SHA256SUMS.txt");
    if (fs.existsSync(shaPath)) {
      try {
        lockedFileCount = fs
          .readFileSync(shaPath, "utf8")
          .split(/\r?\n/)
          .filter((l) => l.trim().length > 0).length;
      } catch {
        lockedFileCount = 108;
      }
    }

    const rehPath = path.join(step12Dir, "rehearsal", "rehearsal-02", "reconciliation-rehearsal-02.json");
    if (fs.existsSync(rehPath)) {
      try {
        const rehRaw = fs.readFileSync(rehPath, "utf8");
        const parsed = JSON.parse(rehRaw.replace(/^\uFEFF/, "")) as {
          run_id: string;
          warm: { acked_count: number; consumed_unique_count: number };
          fresh: { submitted_count: number; pre_submit_error_count: number; consumed_unique_count: number };
        };
        rehearsal = {
          runId: parsed.run_id,
          warmAcked: parsed.warm.acked_count,
          warmConsumed: parsed.warm.consumed_unique_count,
          freshSubmitted: parsed.fresh.submitted_count,
          freshPreSubmitErrors: parsed.fresh.pre_submit_error_count,
          freshConsumed: parsed.fresh.consumed_unique_count,
        };
      } catch {
      }
    }
  }

  const trials = summary.trials ?? [];
  const revSecs = trials.map((t) => t.rev_sec).filter((v): v is number => typeof v === "number");
  const p50s = trials.map((t) => t.warm_p50_ms).filter((v): v is number => typeof v === "number");
  const p95s = trials.map((t) => t.warm_p95_ms).filter((v): v is number => typeof v === "number");
  const sum = (arr: number[]) => arr.reduce((a, b) => a + b, 0);

  return {
    source,
    summary,
    lockedFileCount,
    baseline: {
      sent: 60,
      acked: 60,
      consumed: 60,
      errors: 0,
      duplicates: 0,
    },
    rehearsal,
    aggregates: {
      warmScheduledTotal: trials.length * 30,
      warmAckedTotal: sum(trials.map((t) => t.warm_acked)),
      warmConsumedTotal: sum(trials.map((t) => t.warm_consumed)),
      freshScheduledTotal: trials.length * 30,
      freshSubmittedTotal: sum(trials.map((t) => t.fresh_submitted)),
      freshPreErrTotal: sum(trials.map((t) => t.fresh_pre_err)),
      freshAckedTotal: sum(trials.map((t) => t.fresh_acked)),
      freshConsumedTotal: sum(trials.map((t) => t.fresh_consumed)),
      dupsTotal: sum(trials.map((t) => t.dups)),
      timeoutButConsTotal: sum(trials.map((t) => t.timeout_but_cons)),
      nodeportOkCount: trials.filter((t) => t.nodeport_ok).length,
      revSecMin: revSecs.length ? Math.min(...revSecs) : 0,
      revSecMax: revSecs.length ? Math.max(...revSecs) : 0,
      revSecMean: revSecs.length ? Math.round((sum(revSecs) / revSecs.length) * 10) / 10 : 0,
      warmP50Min: p50s.length ? Math.min(...p50s) : 0,
      warmP50Max: p50s.length ? Math.max(...p50s) : 0,
      warmP95Min: p95s.length ? Math.min(...p95s) : 0,
      warmP95Max: p95s.length ? Math.max(...p95s) : 0,
    },
  };
}