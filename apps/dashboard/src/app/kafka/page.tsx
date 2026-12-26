import { loadRq3KafkaData } from "@/lib/rq3-kafka-data";

function fmtMs(val: number | null): string {
  if (val === null || Number.isNaN(val)) return "â€”";
  return `${val.toFixed(3)} ms`;
}

export default function KafkaRq3Page() {
  const data = loadRq3KafkaData();
  const { summary, aggregates, baseline, rehearsal } = data;
  const warmPct =
    aggregates.warmScheduledTotal > 0
      ? ((aggregates.warmConsumedTotal / aggregates.warmScheduledTotal) * 100).toFixed(1)
      : "0.0";
  const freshPct =
    aggregates.freshScheduledTotal > 0
      ? ((aggregates.freshConsumedTotal / aggregates.freshScheduledTotal) * 100).toFixed(1)
      : "0.0";

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-start justify-between gap-4 border-b border-slate-800 pb-5">
        <div className="space-y-1.5">
          <div className="flex flex-wrap items-center gap-2 text-xs font-mono">
            <span className="rounded border border-sky-500/40 bg-sky-500/15 px-2 py-0.5 text-sky-300">
              RQ3 Â· STEP 11â€“12
            </span>
            <span className="rounded border border-emerald-500/40 bg-emerald-500/15 px-2 py-0.5 text-emerald-300">
              {summary.verified_zero_trials}/{summary.total_trials} VERIFIED_ZERO
            </span>
            <span className="rounded border border-slate-700 bg-slate-900 px-2 py-0.5 text-slate-300">
              {data.lockedFileCount} SHA-256 Locked Files
            </span>
            <span className="rounded border border-slate-700 bg-slate-900 px-2 py-0.5 text-slate-400">
              {data.source === "disk" ? "Live Disk Evidence" : "Verified Snapshot"}
            </span>
          </div>
          <h1 className="text-2xl font-semibold tracking-tight text-slate-100">
            Kafka Stateful Failover: Warm vs. Fresh Producers
          </h1>
          <p className="max-w-3xl text-sm text-slate-400">
            Dual-route Apache Kafka 4.4.0 (Strimzi 1.4.0) evaluation under live Cilium ClusterMesh
            revocation. Bootstrap VIP{" "}
            <span className="font-mono text-slate-200">10.11.81.214:9094</span> drops to{" "}
            <span className="font-mono text-rose-300">0 backends</span> while broker NodePort{" "}
            <span className="font-mono text-emerald-300">10.100.2.11:32095</span> stays reachable
            over the OCI VCN.
          </p>
        </div>
      </div>

      <section className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
        <div className="rounded-xl border border-emerald-500/30 bg-slate-900/60 p-4">
          <div className="text-xs font-mono uppercase tracking-wider text-emerald-300">
            Warm Producer Delivered
          </div>
          <div className="mt-2 flex items-baseline gap-2">
            <span className="text-3xl font-bold text-slate-100">
              {aggregates.warmConsumedTotal}/{aggregates.warmScheduledTotal}
            </span>
            <span className="text-sm font-mono text-emerald-400">{warmPct}%</span>
          </div>
          <div className="mt-1.5 text-xs text-slate-400 font-mono">
            Acked: {aggregates.warmAckedTotal} Â· p50: {aggregates.warmP50Min.toFixed(3)}â€“
            {aggregates.warmP50Max.toFixed(3)} ms
          </div>
        </div>

        <div className="rounded-xl border border-rose-500/30 bg-slate-900/60 p-4">
          <div className="text-xs font-mono uppercase tracking-wider text-rose-300">
            Fresh Producer Delivered
          </div>
          <div className="mt-2 flex items-baseline gap-2">
            <span className="text-3xl font-bold text-slate-100">
              {aggregates.freshConsumedTotal}/{aggregates.freshScheduledTotal}
            </span>
            <span className="text-sm font-mono text-rose-400">{freshPct}%</span>
          </div>
          <div className="mt-1.5 text-xs text-slate-400 font-mono">
            Submitted: {aggregates.freshSubmittedTotal} Â· Pre-submit errors:{" "}
            {aggregates.freshPreErrTotal}
          </div>
        </div>

        <div className="rounded-xl border border-sky-500/30 bg-slate-900/60 p-4">
          <div className="text-xs font-mono uppercase tracking-wider text-sky-300">
            Exact Paired Permutation Test
          </div>
          <div className="mt-2 flex items-baseline gap-2">
            <span className="text-3xl font-bold text-slate-100">
              +{summary.mean_paired_diff.toFixed(1)}
            </span>
            <span className="text-xs font-mono text-slate-400">records / trial</span>
          </div>
          <div className="mt-1.5 text-xs text-sky-300 font-mono">
            p = {summary.exact_perm_p_two_sided} (two-sided, n={summary.verified_zero_trials})
          </div>
        </div>

        <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-4">
          <div className="text-xs font-mono uppercase tracking-wider text-slate-400">
            Revocation &amp; Integrity
          </div>
          <div className="mt-2 flex items-baseline gap-2">
            <span className="text-3xl font-bold text-slate-100">{aggregates.revSecMean}s</span>
            <span className="text-xs font-mono text-slate-400">
              ({aggregates.revSecMin}â€“{aggregates.revSecMax}s)
            </span>
          </div>
          <div className="mt-1.5 text-xs text-slate-400 font-mono">
            NodePort OK: {aggregates.nodeportOkCount}/{summary.total_trials} Â· Dups:{" "}
            {aggregates.dupsTotal} Â· Phantom: {aggregates.timeoutButConsTotal}
          </div>
        </div>
      </section>

      <section className="grid gap-4 lg:grid-cols-2">
        <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-5 space-y-4">
          <div>
            <h2 className="text-base font-semibold text-slate-100">
              Delivery Outcome Breakdown (10 Paired Outages)
            </h2>
            <p className="text-xs text-slate-400">
              Each trial schedules 30 measured records at 1,000 ms intervals per producer after
              confirmed zero-backend bootstrap VIP revocation.
            </p>
          </div>

          <div className="space-y-3">
            <div>
              <div className="mb-1 flex justify-between text-xs font-mono">
                <span className="text-emerald-300">Warm Producer (cached broker metadata)</span>
                <span className="text-slate-200">
                  {aggregates.warmConsumedTotal} / {aggregates.warmScheduledTotal} consumed (
                  {warmPct}%)
                </span>
              </div>
              <div className="h-3 w-full overflow-hidden rounded-full bg-slate-800">
                <div
                  className="h-full rounded-full bg-emerald-500"
                  style={{ width: `${warmPct}%` }}
                />
              </div>
            </div>

            <div>
              <div className="mb-1 flex justify-between text-xs font-mono">
                <span className="text-rose-300">Fresh Producer (requires mesh bootstrap VIP)</span>
                <span className="text-slate-200">
                  {aggregates.freshConsumedTotal} / {aggregates.freshScheduledTotal} consumed (
                  {freshPct}%)
                </span>
              </div>
              <div className="h-3 w-full overflow-hidden rounded-full bg-slate-800">
                <div
                  className="h-full rounded-full bg-rose-500"
                  style={{ width: `${freshPct}%` }}
                />
              </div>
            </div>

            <div>
              <div className="mb-1 flex justify-between text-xs font-mono">
                <span className="text-amber-300">
                  Fresh Pre-Submit Metadata Timeouts (max.block.ms=900)
                </span>
                <span className="text-slate-200">
                  {aggregates.freshPreErrTotal} / {aggregates.freshScheduledTotal} (100.0%)
                </span>
              </div>
              <div className="h-3 w-full overflow-hidden rounded-full bg-slate-800">
                <div
                  className="h-full rounded-full bg-amber-500/80"
                  style={{
                    width: `${
                      aggregates.freshScheduledTotal > 0
                        ? (aggregates.freshPreErrTotal / aggregates.freshScheduledTotal) * 100
                        : 0
                    }%`,
                  }}
                />
              </div>
            </div>
          </div>

          <div className="grid grid-cols-2 gap-3 border-t border-slate-800 pt-3 text-xs font-mono">
            <div className="rounded-lg border border-slate-800 bg-slate-950/60 p-3">
              <div className="text-slate-400">Step 11 Healthy Baseline</div>
              <div className="mt-1 text-sm font-semibold text-emerald-300">
                {baseline.consumed}/{baseline.sent} reconciled
              </div>
              <div className="text-[11px] text-slate-500">
                {baseline.errors} errors Â· {baseline.duplicates} duplicates
              </div>
            </div>
            <div className="rounded-lg border border-slate-800 bg-slate-950/60 p-3">
              <div className="text-slate-400">Labelled Rehearsal ({rehearsal.runId})</div>
              <div className="mt-1 text-sm font-semibold text-sky-300">
                Warm {rehearsal.warmConsumed}/30 Â· Fresh {rehearsal.freshConsumed}/30
              </div>
              <div className="text-[11px] text-slate-500">
                Excluded from n=10 stats Â· {rehearsal.freshPreSubmitErrors} pre-submit errors
              </div>
            </div>
          </div>
        </div>

        <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-5 space-y-4">
          <div>
            <h2 className="text-base font-semibold text-slate-100">
              Revocation Convergence Time per Trial (240 s Guard)
            </h2>
            <p className="text-xs text-slate-400">
              Elapsed seconds from Cluster B <span className="font-mono">clustermesh-apiserver</span>{" "}
              scale-down until Cluster A BPF table reports 0 active backends on{" "}
              <span className="font-mono">10.11.81.214:9094</span>.
            </p>
          </div>

          <div className="space-y-2">
            {summary.trials.map((t) => {
              const sec = t.rev_sec ?? 0;
              const widthPct = Math.min(100, (sec / 240) * 100);
              return (
                <div key={t.run_id} className="grid grid-cols-[96px_1fr_54px] items-center gap-3 text-xs font-mono">
                  <span className="text-slate-300">{t.run_id}</span>
                  <div className="h-2.5 w-full overflow-hidden rounded-full bg-slate-800">
                    <div
                      className="h-full rounded-full bg-sky-400/80"
                      style={{ width: `${widthPct}%` }}
                    />
                  </div>
                  <span className="text-right text-slate-300">{sec}s</span>
                </div>
              );
            })}
          </div>

          <div className="flex items-center justify-between border-t border-slate-800 pt-2 text-[11px] font-mono text-slate-500">
            <span>0s</span>
            <span>Mean: {aggregates.revSecMean}s</span>
            <span>Guard: 240s</span>
          </div>
        </div>
      </section>

      <section className="rounded-xl border border-slate-800 bg-slate-900/60 overflow-hidden">
        <div className="flex flex-wrap items-center justify-between gap-2 border-b border-slate-800 px-5 py-4">
          <div>
            <h2 className="text-base font-semibold text-slate-100">
              Per-Trial Reconciliation Ledger (n = {summary.total_trials})
            </h2>
            <p className="text-xs text-slate-400">
              Independent paired outages reconciled by <span className="font-mono">run_id</span>,{" "}
              <span className="font-mono">producer_role</span>, and{" "}
              <span className="font-mono">msg_id 1..30</span> after 60 s post-restoration drain.
            </p>
          </div>
          <span className="rounded border border-slate-700 bg-slate-950 px-2.5 py-1 text-xs font-mono text-slate-300">
            acks=all Â· idempotent Â· max.block.ms=900 Â· delivery.timeout.ms=30000
          </span>
        </div>

        <div className="overflow-x-auto">
          <table className="w-full text-left text-xs font-mono">
            <thead className="border-b border-slate-800 bg-slate-950/70 text-slate-400">
              <tr>
                <th className="px-4 py-3">Trial</th>
                <th className="px-4 py-3">Revocation</th>
                <th className="px-4 py-3 text-right">Rev (s)</th>
                <th className="px-4 py-3 text-center">NodePort</th>
                <th className="px-4 py-3 text-right text-emerald-300">Warm Ack/Cons</th>
                <th className="px-4 py-3 text-right text-emerald-300">Warm p50 / p95</th>
                <th className="px-4 py-3 text-right text-rose-300">Fresh Sub / PreErr</th>
                <th className="px-4 py-3 text-right text-rose-300">Fresh Cons</th>
                <th className="px-4 py-3 text-right">Dups / Phantom</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-slate-800/70 text-slate-200">
              {summary.trials.map((t) => (
                <tr key={t.run_id} className="hover:bg-slate-800/30">
                  <td className="px-4 py-2.5 font-semibold text-slate-100">{t.run_id}</td>
                  <td className="px-4 py-2.5">
                    <span className="rounded border border-emerald-500/30 bg-emerald-500/10 px-2 py-0.5 text-[11px] text-emerald-300">
                      {t.revocation}
                    </span>
                  </td>
                  <td className="px-4 py-2.5 text-right">{t.rev_sec ?? "â€”"}</td>
                  <td className="px-4 py-2.5 text-center">
                    <span className={t.nodeport_ok ? "text-emerald-400" : "text-rose-400"}>
                      {t.nodeport_ok ? "OK" : "FAIL"}
                    </span>
                  </td>
                  <td className="px-4 py-2.5 text-right text-emerald-300">
                    {t.warm_acked} / {t.warm_consumed}
                  </td>
                  <td className="px-4 py-2.5 text-right text-slate-300">
                    {fmtMs(t.warm_p50_ms)} / {fmtMs(t.warm_p95_ms)}
                  </td>
                  <td className="px-4 py-2.5 text-right text-amber-300">
                    {t.fresh_submitted} / {t.fresh_pre_err}
                  </td>
                  <td className="px-4 py-2.5 text-right text-rose-300">{t.fresh_consumed}</td>
                  <td className="px-4 py-2.5 text-right text-slate-400">
                    {t.dups} / {t.timeout_but_cons}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </section>
    </div>
  );
}