"use client";

import { useMemo, useState } from "react";
import type {
  ConditionSummary,
  PolicySummaryRow,
  Step10Dataset,
} from "@/lib/step10-data";

const POLICY_META: Record<
  string,
  { label: string; color: string; badge: string }
> = {
  "native-single": {
    label: "native-single",
    color: "#f43f5e",
    badge: "border-rose-500/40 bg-rose-500/15 text-rose-200",
  },
  "native-retry": {
    label: "native-retry",
    color: "#f59e0b",
    badge: "border-amber-500/40 bg-amber-500/15 text-amber-200",
  },
  "cached-retry": {
    label: "cached-retry",
    color: "#38bdf8",
    badge: "border-sky-500/40 bg-sky-500/15 text-sky-200",
  },
  "active-check": {
    label: "active-check",
    color: "#10b981",
    badge: "border-emerald-500/40 bg-emerald-500/15 text-emerald-200",
  },
};

const POLICY_ORDER = [
  "native-single",
  "native-retry",
  "cached-retry",
  "active-check",
];

function fmtNum(v: number | null | undefined, digits = 2): string {
  if (v === null || v === undefined || Number.isNaN(v)) return "â€”";
  return v.toFixed(digits);
}

function fmtErrors(raw: string): string {
  try {
    const parsed = JSON.parse(raw) as Record<string, number>;
    const entries = Object.entries(parsed);
    if (entries.length === 0) return "none";
    return entries.map(([k, v]) => `${k}: ${v}`).join(", ");
  } catch {
    return raw || "none";
  }
}

function GroupedBarChart({
  title,
  subtitle,
  conditions,
  getValue,
  unit,
  maxOverride,
}: {
  title: string;
  subtitle: string;
  conditions: ConditionSummary[];
  getValue: (row: PolicySummaryRow) => number;
  unit: string;
  maxOverride?: number;
}) {
  const width = 640;
  const height = 240;
  const pad = { top: 20, right: 20, bottom: 38, left: 52 };
  const plotW = width - pad.left - pad.right;
  const plotH = height - pad.top - pad.bottom;

  const allVals = conditions.flatMap((c) => c.policy_summary.map(getValue));
  const rawMax = Math.max(1, ...allVals);
  const yMax = maxOverride ?? Math.ceil(rawMax / 20) * 20;
  const ticks = [0, 0.25, 0.5, 0.75, 1].map((t) => t * yMax);

  const groupW = plotW / Math.max(1, conditions.length);
  const barGap = 6;
  const barW = Math.min(30, (groupW - 36 - barGap * 3) / 4);

  return (
    <div className="rounded-xl border border-slate-800 bg-slate-900/70 p-4">
      <div className="mb-3 flex flex-wrap items-baseline justify-between gap-2">
        <div>
          <h3 className="text-sm font-semibold text-slate-100">{title}</h3>
          <p className="text-xs text-slate-400">{subtitle}</p>
        </div>
        <div className="flex flex-wrap items-center gap-3 text-[11px] font-mono text-slate-300">
          {POLICY_ORDER.map((pol) => (
            <span key={pol} className="inline-flex items-center gap-1.5">
              <span
                className="h-2.5 w-2.5 rounded-sm"
                style={{ backgroundColor: POLICY_META[pol].color }}
              />
              {pol}
            </span>
          ))}
        </div>
      </div>

      <svg
        viewBox={`0 0 ${width} ${height}`}
        className="w-full h-auto overflow-visible"
        role="img"
        aria-label={title}
      >
        {ticks.map((t) => {
          const y = pad.top + plotH - (t / yMax) * plotH;
          return (
            <g key={t}>
              <line
                x1={pad.left}
                x2={width - pad.right}
                y1={y}
                y2={y}
                stroke="#1e293b"
                strokeDasharray="3 3"
              />
              <text
                x={pad.left - 8}
                y={y + 4}
                textAnchor="end"
                className="fill-slate-400 text-[10px] font-mono"
              >
                {t.toFixed(0)}
                {unit}
              </text>
            </g>
          );
        })}

        {conditions.map((cond, ci) => {
          const groupStart = pad.left + ci * groupW;
          const totalBarsW = barW * 4 + barGap * 3;
          const offsetX = groupStart + (groupW - totalBarsW) / 2;

          return (
            <g key={cond.id}>
              {POLICY_ORDER.map((pol, pi) => {
                const row = cond.policy_summary.find((p) => p.policy === pol);
                const val = row ? getValue(row) : 0;
                const clamped = Math.min(val, yMax);
                const barH = Math.max(1.5, (clamped / yMax) * plotH);
                const x = offsetX + pi * (barW + barGap);
                const y = pad.top + plotH - barH;
                return (
                  <g key={pol}>
                    <rect
                      x={x}
                      y={y}
                      width={barW}
                      height={barH}
                      rx={3}
                      fill={POLICY_META[pol].color}
                      opacity={0.9}
                    />
                    <text
                      x={x + barW / 2}
                      y={y - 4}
                      textAnchor="middle"
                      className="fill-slate-300 text-[9px] font-mono"
                    >
                      {val >= 100 ? val.toFixed(0) : val.toFixed(1)}
                    </text>
                  </g>
                );
              })}

              <text
                x={groupStart + groupW / 2}
                y={height - 12}
                textAnchor="middle"
                className="fill-slate-200 text-[11px] font-mono font-semibold"
              >
                {cond.shortLabel}
              </text>
            </g>
          );
        })}
      </svg>
    </div>
  );
}

export function CompareView({ data }: { data: Step10Dataset }) {
  const [activeTab, setActiveTab] = useState<"overview" | "detail" | "rq1">(
    "overview",
  );
  const [selectedCondId, setSelectedCondId] = useState<"C1" | "C2" | "C3">(
    "C1",
  );
  const [rq1TtlFilter, setRq1TtlFilter] = useState<"all" | "30s" | "0s">("all");
  const [rq1FaultFilter, setRq1FaultFilter] = useState<
    "all" | "mesh-only" | "full-B"
  >("all");

  const selectedCond = useMemo(
    () =>
      data.conditions.find((c) => c.id === selectedCondId) ??
      data.conditions[0] ??
      null,
    [data.conditions, selectedCondId],
  );

  const filteredRq1 = useMemo(() => {
    if (!data.rq1) return [];
    return data.rq1.matrix.filter((row) => {
      if (rq1TtlFilter !== "all" && row.ttl !== rq1TtlFilter) return false;
      if (rq1FaultFilter !== "all" && row.fault_mode !== rq1FaultFilter)
        return false;
      return true;
    });
  }, [data.rq1, rq1TtlFilter, rq1FaultFilter]);

  const totalRq2Requests = useMemo(
    () =>
      data.conditions.reduce(
        (acc, c) =>
          acc + c.policy_summary.reduce((sum, p) => sum + p.total_n, 0),
        0,
      ),
    [data.conditions],
  );

  const c1BypassP50 = data.conditions
    .find((c) => c.id === "C1")
    ?.paired_tests.find(
      (t) =>
        t.metric === "core_p50_ms" &&
        t.policy_a === "active-check" &&
        t.policy_b === "cached-retry",
    );

  const c3BypassP50 = data.conditions
    .find((c) => c.id === "C3")
    ?.paired_tests.find(
      (t) =>
        t.metric === "core_p50_ms" &&
        t.policy_a === "active-check" &&
        t.policy_b === "cached-retry",
    );

  if (data.conditions.length === 0 && !data.rq1) {
    return (
      <div className="rounded-xl border border-amber-500/40 bg-amber-500/10 p-6 text-sm text-amber-200">
        No Step 10 summary JSON files found under{" "}
        <code className="font-mono">docs/evidence/step10*/summary/</code>.
      </div>
    );
  }

  return (
    <div className="space-y-6">
      {/* Header */}
      <div className="flex flex-wrap items-end justify-between gap-4">
        <div>
          <div className="text-xs font-mono uppercase tracking-wider text-sky-400">
            Step 10 Â· Empirical Evaluation
          </div>
          <h1 className="mt-1 text-2xl font-bold tracking-tight text-slate-100">
            RQ1 &amp; RQ2 Policy Comparison
          </h1>
          <p className="mt-1 text-sm text-slate-400">
            Archived ClusterMesh failover evidence loaded directly from
            SHA-256-locked Step 10 summaries.
          </p>
        </div>

        {/* Top-level view tabs */}
        <div className="inline-flex rounded-lg border border-slate-800 bg-slate-900 p-1 text-xs font-medium">
          {(
            [
              ["overview", "RQ2 Overview (C1â€“C3)"],
              ["detail", "Condition Drill-Down"],
              ["rq1", "RQ1 Matrix (R1â€“R8)"],
            ] as const
          ).map(([id, label]) => (
            <button
              key={id}
              type="button"
              onClick={() => setActiveTab(id)}
              className={`rounded-md px-3 py-1.5 transition ${
                activeTab === id
                  ? "bg-sky-500/20 text-sky-200"
                  : "text-slate-400 hover:text-slate-200"
              }`}
            >
              {label}
            </button>
          ))}
        </div>
      </div>

      {/* KPI Strip */}
      <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
        <div className="rounded-xl border border-slate-800 bg-slate-900/70 p-4">
          <div className="text-xs font-mono text-slate-400">
            RQ2 Paired Corpus
          </div>
          <div className="mt-1 text-2xl font-bold font-mono text-slate-100">
            {totalRq2Requests.toLocaleString()}
          </div>
          <div className="mt-1 text-xs text-slate-400">
            {data.conditions.length} conditions Ã— 10 paired outages Ã— 4 policies
          </div>
        </div>

        <div className="rounded-xl border border-slate-800 bg-slate-900/70 p-4">
          <div className="text-xs font-mono text-slate-400">
            Post-Revocation Fallback Avail
          </div>
          <div className="mt-1 text-2xl font-bold font-mono text-emerald-300">
            100.0%
          </div>
          <div className="mt-1 text-xs text-slate-400">
            cached-retry &amp; active-check across all 30 outages (vs 0.0%
            native)
          </div>
        </div>

        <div className="rounded-xl border border-slate-800 bg-slate-900/70 p-4">
          <div className="text-xs font-mono text-slate-400">
            Active-Check p50 Savings
          </div>
          <div className="mt-1 text-2xl font-bold font-mono text-sky-300">
            {c1BypassP50
              ? `${c1BypassP50.mean_diff_a_minus_b.toFixed(2)} ms`
              : "â€”"}
          </div>
          <div className="mt-1 text-xs text-slate-400">
            C1 LAN (C3 WAN:{" "}
            {c3BypassP50
              ? `${c3BypassP50.mean_diff_a_minus_b.toFixed(2)} ms`
              : "â€”"}
            , p = 0.001953)
          </div>
        </div>

        <div className="rounded-xl border border-slate-800 bg-slate-900/70 p-4">
          <div className="text-xs font-mono text-slate-400">
            RQ1 Native Matrix
          </div>
          <div className="mt-1 text-2xl font-bold font-mono text-amber-300">
            8 / 8 Cells
          </div>
          <div className="mt-1 text-xs text-slate-400">
            30s vs 0s TTL Ã— mesh-only vs full-B Ã— remote vs mixed
          </div>
        </div>
      </div>

      {/* TAB 1: RQ2 OVERVIEW */}
      {activeTab === "overview" ? (
        <div className="space-y-6">
          <div className="grid gap-4 lg:grid-cols-2">
            <GroupedBarChart
              title="Core Outage Availability (%) â€” C1 vs C2 vs C3"
              subtitle="Mean paired core-window availability (+2s after ZERO to -4s before 34/34 recovery)"
              conditions={data.conditions}
              getValue={(r) => r.core_avail_mean}
              unit="%"
              maxOverride={100}
            />
            <GroupedBarChart
              title="Core Outage Median Latency (p50 ms) â€” C1 vs C2 vs C3"
              subtitle="Mean of per-trial core-window p50 latency across all 4 policies"
              conditions={data.conditions}
              getValue={(r) => r.core_p50_mean_ms}
              unit="ms"
            />
          </div>

          <GroupedBarChart
            title="Core Outage Tail Latency (Pooled p95 ms) â€” C1 vs C2 vs C3"
            subtitle="Pooled p95 latency across all 10 paired outages per condition"
            conditions={data.conditions}
            getValue={(r) => r.core_pooled_p95_ms}
            unit="ms"
          />

          {/* Cross-condition comparison table */}
          <div className="rounded-xl border border-slate-800 bg-slate-900/70 overflow-hidden">
            <div className="border-b border-slate-800 px-4 py-3">
              <h2 className="text-sm font-semibold text-slate-100">
                Cross-Condition RQ2 Matrix (n = 10 Paired Trials per Condition)
              </h2>
            </div>
            <div className="overflow-x-auto">
              <table className="w-full text-left text-xs">
                <thead className="border-b border-slate-800 bg-slate-950/60 font-mono text-slate-400">
                  <tr>
                    <th className="px-4 py-2.5">Condition</th>
                    <th className="px-4 py-2.5">Policy</th>
                    <th className="px-4 py-2.5">Core Avail (95% CI)</th>
                    <th className="px-4 py-2.5">p50 Mean (95% CI)</th>
                    <th className="px-4 py-2.5">Pooled p95 / p99</th>
                    <th className="px-4 py-2.5">1-Att Bypass</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-slate-800/80 font-mono">
                  {data.conditions.flatMap((cond) =>
                    cond.policy_summary.map((p, idx) => (
                      <tr
                        key={`${cond.id}-${p.policy}`}
                        className="hover:bg-slate-800/30"
                      >
                        <td className="px-4 py-2 text-slate-300">
                          {idx === 0 ? cond.shortLabel : ""}
                        </td>
                        <td className="px-4 py-2">
                          <span
                            className={`inline-flex rounded border px-2 py-0.5 text-[11px] ${
                              POLICY_META[p.policy]?.badge ??
                              "border-slate-700 text-slate-300"
                            }`}
                          >
                            {p.policy}
                          </span>
                        </td>
                        <td className="px-4 py-2 text-slate-100">
                          {fmtNum(p.core_avail_mean)}%{" "}
                          <span className="text-slate-500">
                            [{fmtNum(p.core_avail_ci95_lo)},{" "}
                            {fmtNum(p.core_avail_ci95_hi)}]
                          </span>
                        </td>
                        <td className="px-4 py-2 text-slate-100">
                          {fmtNum(p.core_p50_mean_ms)} ms{" "}
                          <span className="text-slate-500">
                            [{fmtNum(p.core_p50_ci95_lo)},{" "}
                            {fmtNum(p.core_p50_ci95_hi)}]
                          </span>
                        </td>
                        <td className="px-4 py-2 text-slate-200">
                          {fmtNum(p.core_pooled_p95_ms)} /{" "}
                          {fmtNum(p.core_pooled_p99_ms)} ms
                        </td>
                        <td className="px-4 py-2 text-slate-300">
                          {fmtNum(p.core_1att_bypass_pct_mean, 1)}%
                        </td>
                      </tr>
                    )),
                  )}
                </tbody>
              </table>
            </div>
          </div>
        </div>
      ) : null}

      {/* TAB 2: CONDITION DRILL-DOWN */}
      {activeTab === "detail" && selectedCond ? (
        <div className="space-y-6">
          <div className="flex flex-wrap items-center gap-2">
            {data.conditions.map((c) => (
              <button
                key={c.id}
                type="button"
                onClick={() => setSelectedCondId(c.id)}
                className={`rounded-lg border px-3.5 py-2 text-xs font-mono transition ${
                  selectedCond.id === c.id
                    ? "border-sky-500/50 bg-sky-500/15 text-sky-200"
                    : "border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-200"
                }`}
              >
                {c.shortLabel}
              </button>
            ))}
          </div>

          <div className="rounded-xl border border-slate-800 bg-slate-900/70 p-4">
            <h2 className="text-base font-semibold text-slate-100">
              {selectedCond.title}
            </h2>
            <p className="mt-1 text-xs text-slate-400">
              {selectedCond.description}
            </p>
            <div className="mt-3 flex flex-wrap gap-3 text-xs font-mono text-slate-300">
              <span className="rounded bg-slate-950 px-2.5 py-1 border border-slate-800">
                SCRAPE_ERROR: {selectedCond.audit.total_scrape_errors ?? 0}
              </span>
              <span className="rounded bg-slate-950 px-2.5 py-1 border border-slate-800">
                VIP_MISSING: {selectedCond.audit.total_vip_missing ?? 0}
              </span>
              {selectedCond.audit.total_outage_duration_s ? (
                <span className="rounded bg-slate-950 px-2.5 py-1 border border-slate-800">
                  Total Outage:{" "}
                  {selectedCond.audit.total_outage_duration_s.toFixed(1)}s (mean{" "}
                  {selectedCond.audit.mean_outage_duration_s?.toFixed(1)}s)
                </span>
              ) : null}
            </div>
          </div>

          {/* C3 RTT calibration panel */}
          {selectedCond.rtt_calibration ? (
            <div className="rounded-xl border border-sky-500/30 bg-sky-500/5 p-4">
              <h3 className="text-xs font-mono uppercase tracking-wider text-sky-300">
                tc netem RTT Calibration Audit (baseline â†’ calibrated â†’
                restored)
              </h3>
              <div className="mt-3 grid gap-3 sm:grid-cols-3 font-mono text-xs">
                {(["baseline", "calibrated", "restored"] as const).map((ph) => {
                  const s = selectedCond.rtt_calibration?.[ph];
                  if (!s?.tcp_rtt_ms) return null;
                  return (
                    <div
                      key={ph}
                      className="rounded-lg border border-slate-800 bg-slate-950/70 p-3"
                    >
                      <div className="uppercase text-slate-400">{ph}</div>
                      <div className="mt-1 text-base font-bold text-slate-100">
                        {s.tcp_rtt_ms.p50.toFixed(3)} ms{" "}
                        <span className="text-[11px] font-normal text-slate-400">
                          TCP p50
                        </span>
                      </div>
                      <div className="mt-1 text-slate-400">
                        HTTP p50: {s.http_total_ms?.p50.toFixed(3) ?? "â€”"} ms Â·
                        n={s.samples ?? 30}
                      </div>
                    </div>
                  );
                })}
              </div>
            </div>
          ) : null}

          {/* Policy table */}
          <div className="rounded-xl border border-slate-800 bg-slate-900/70 overflow-hidden">
            <div className="border-b border-slate-800 px-4 py-3 text-sm font-semibold text-slate-100">
              Policy Summary ({selectedCond.id})
            </div>
            <div className="overflow-x-auto">
              <table className="w-full text-left text-xs font-mono">
                <thead className="border-b border-slate-800 bg-slate-950/60 text-slate-400">
                  <tr>
                    <th className="px-4 py-2.5">Policy</th>
                    <th className="px-4 py-2.5">Total OK</th>
                    <th className="px-4 py-2.5">Core Outage OK</th>
                    <th className="px-4 py-2.5">Core Avail %</th>
                    <th className="px-4 py-2.5">p50 Mean (ms)</th>
                    <th className="px-4 py-2.5">p95 / p99 / Max (ms)</th>
                    <th className="px-4 py-2.5">1-Att Bypass</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-slate-800/80">
                  {selectedCond.policy_summary.map((p) => (
                    <tr key={p.policy} className="hover:bg-slate-800/30">
                      <td className="px-4 py-2.5">
                        <span
                          className={`inline-flex rounded border px-2 py-0.5 text-[11px] ${
                            POLICY_META[p.policy]?.badge ??
                            "border-slate-700 text-slate-300"
                          }`}
                        >
                          {p.policy}
                        </span>
                      </td>
                      <td className="px-4 py-2.5 text-slate-200">
                        {p.total_ok}/{p.total_n} ({fmtNum(p.total_avail_pct, 2)}
                        %)
                      </td>
                      <td className="px-4 py-2.5 text-slate-200">
                        {p.core_outage_ok}/{p.core_outage_n}
                      </td>
                      <td className="px-4 py-2.5 text-slate-100">
                        {fmtNum(p.core_avail_mean)}%
                      </td>
                      <td className="px-4 py-2.5 text-slate-100">
                        {fmtNum(p.core_p50_mean_ms)}
                      </td>
                      <td className="px-4 py-2.5 text-slate-300">
                        {fmtNum(p.core_pooled_p95_ms)} /{" "}
                        {fmtNum(p.core_pooled_p99_ms)} /{" "}
                        {fmtNum(p.core_pooled_max_ms)}
                      </td>
                      <td className="px-4 py-2.5 text-slate-200">
                        {fmtNum(p.core_1att_bypass_pct_mean, 1)}%
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </div>

          {/* Paired exact permutation tests */}
          <div className="rounded-xl border border-slate-800 bg-slate-900/70 overflow-hidden">
            <div className="border-b border-slate-800 px-4 py-3">
              <h3 className="text-sm font-semibold text-slate-100">
                Paired Exact Permutation Tests (n = 10, 2Â¹â° = 1,024 sign-flips)
              </h3>
            </div>
            <div className="overflow-x-auto">
              <table className="w-full text-left text-xs font-mono">
                <thead className="border-b border-slate-800 bg-slate-950/60 text-slate-400">
                  <tr>
                    <th className="px-4 py-2.5">Metric</th>
                    <th className="px-4 py-2.5">Comparison (A âˆ’ B)</th>
                    <th className="px-4 py-2.5">Mean Diff</th>
                    <th className="px-4 py-2.5">95% CI</th>
                    <th className="px-4 py-2.5">Exact p (two-sided)</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-slate-800/80">
                  {selectedCond.paired_tests.map((t, i) => {
                    const sig = t.exact_perm_p_two_sided < 0.01;
                    return (
                      <tr
                        key={`${t.metric}-${t.policy_a}-${t.policy_b}-${i}`}
                        className="hover:bg-slate-800/30"
                      >
                        <td className="px-4 py-2 text-slate-300">{t.metric}</td>
                        <td className="px-4 py-2 text-slate-100">
                          {t.policy_a} âˆ’ {t.policy_b}
                        </td>
                        <td className="px-4 py-2 text-slate-100">
                          {t.mean_diff_a_minus_b >= 0 ? "+" : ""}
                          {fmtNum(t.mean_diff_a_minus_b, 3)}
                        </td>
                        <td className="px-4 py-2 text-slate-400">
                          [{t.ci95_lo >= 0 ? "+" : ""}
                          {fmtNum(t.ci95_lo, 3)}, {t.ci95_hi >= 0 ? "+" : ""}
                          {fmtNum(t.ci95_hi, 3)}]
                        </td>
                        <td className="px-4 py-2">
                          <span
                            className={`rounded px-2 py-0.5 text-[11px] ${
                              sig
                                ? "bg-emerald-500/15 text-emerald-300 border border-emerald-500/30"
                                : "bg-slate-800 text-slate-400"
                            }`}
                          >
                            {t.exact_perm_p_two_sided.toFixed(6)}
                          </span>
                        </td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>
          </div>
        </div>
      ) : null}

      {/* TAB 3: RQ1 MATRIX */}
      {activeTab === "rq1" && data.rq1 ? (
        <div className="space-y-4">
          <div className="rounded-xl border border-amber-500/30 bg-amber-500/5 p-4 text-xs text-amber-100/90 leading-relaxed">
            <strong className="text-amber-200">RQ1 Core Finding:</strong> No
            native <code className="font-mono">kvstoremesh</code> TTL resolves
            both fault classes. Setting <code className="font-mono">30s</code>{" "}
            evicts remote backends and collapses{" "}
            <code className="font-mono">mesh-only</code> remote-only services to
            0% (<strong>R1</strong>), while setting{" "}
            <code className="font-mono">0s</code> pins stale endpoints forever â€”
            trapping <code className="font-mono">full-B</code> partitions in an
            unbounded 1,000 ms timeout storm even when healthy local pods exist
            (<strong>R6, R8</strong>).
          </div>

          {/* Filters */}
          <div className="flex flex-wrap items-center gap-4 text-xs font-mono">
            <div className="flex items-center gap-1.5">
              <span className="text-slate-400">TTL:</span>
              {(["all", "30s", "0s"] as const).map((v) => (
                <button
                  key={v}
                  type="button"
                  onClick={() => setRq1TtlFilter(v)}
                  className={`rounded border px-2.5 py-1 ${
                    rq1TtlFilter === v
                      ? "border-sky-500/50 bg-sky-500/15 text-sky-200"
                      : "border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-200"
                  }`}
                >
                  {v}
                </button>
              ))}
            </div>
            <div className="flex items-center gap-1.5">
              <span className="text-slate-400">Fault:</span>
              {(["all", "mesh-only", "full-B"] as const).map((v) => (
                <button
                  key={v}
                  type="button"
                  onClick={() => setRq1FaultFilter(v)}
                  className={`rounded border px-2.5 py-1 ${
                    rq1FaultFilter === v
                      ? "border-sky-500/50 bg-sky-500/15 text-sky-200"
                      : "border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-200"
                  }`}
                >
                  {v}
                </button>
              ))}
            </div>
          </div>

          <div className="rounded-xl border border-slate-800 bg-slate-900/70 overflow-hidden">
            <div className="overflow-x-auto">
              <table className="w-full text-left text-xs font-mono">
                <thead className="border-b border-slate-800 bg-slate-950/60 text-slate-400">
                  <tr>
                    <th className="px-3 py-2.5">Cell</th>
                    <th className="px-3 py-2.5">TTL</th>
                    <th className="px-3 py-2.5">Fault / Layout</th>
                    <th className="px-3 py-2.5">Policy</th>
                    <th className="px-3 py-2.5">Revoked?</th>
                    <th className="px-3 py-2.5">Phase 1 (Grace / Fault)</th>
                    <th className="px-3 py-2.5">Phase 2 (Post-Rev)</th>
                    <th className="px-3 py-2.5">Errors (P1 â†’ P2)</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-slate-800/80">
                  {filteredRq1.map((r) => (
                    <tr
                      key={`${r.cell_id}-${r.policy}`}
                      className="hover:bg-slate-800/30"
                    >
                      <td className="px-3 py-2 font-bold text-slate-100">
                        {r.cell_id}
                      </td>
                      <td className="px-3 py-2 text-slate-300">{r.ttl}</td>
                      <td className="px-3 py-2 text-slate-300">
                        {r.fault_mode} Â· {r.layout}
                      </td>
                      <td className="px-3 py-2">
                        <span
                          className={`inline-flex rounded border px-1.5 py-0.5 text-[11px] ${
                            POLICY_META[r.policy]?.badge ??
                            "border-slate-700 text-slate-300"
                          }`}
                        >
                          {r.policy}
                        </span>
                      </td>
                      <td className="px-3 py-2">
                        <span
                          className={`rounded px-1.5 py-0.5 text-[11px] ${
                            r.revoked
                              ? "bg-amber-500/15 text-amber-200 border border-amber-500/30"
                              : "bg-sky-500/15 text-sky-200 border border-sky-500/30"
                          }`}
                        >
                          {r.revoked
                            ? r.fault_to_revoked_s
                              ? `Yes (${r.fault_to_revoked_s}s)`
                              : "Yes (C1)"
                            : "No (Pinned)"}
                        </span>
                      </td>
                      <td className="px-3 py-2 text-slate-100">
                        {fmtNum(r.phase1_avail_pct, 1)}%{" "}
                        {r.phase1_p50_ms !== null ? (
                          <span className="text-slate-400">
                            ({fmtNum(r.phase1_p50_ms, 1)} ms)
                          </span>
                        ) : null}
                      </td>
                      <td className="px-3 py-2 text-slate-100">
                        {r.phase2_avail_pct !== null ? (
                          <>
                            {fmtNum(r.phase2_avail_pct, 1)}%{" "}
                            <span className="text-slate-400">
                              ({fmtNum(r.phase2_p50_ms, 1)} ms)
                            </span>
                          </>
                        ) : (
                          <span className="text-slate-500">n/a</span>
                        )}
                      </td>
                      <td className="px-3 py-2 text-[11px] text-slate-400">
                        {fmtErrors(r.phase1_errors)}
                        {r.phase2_avail_pct !== null
                          ? ` â†’ ${fmtErrors(r.phase2_errors)}`
                          : ""}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </div>
        </div>
      ) : null}
    </div>
  );
}

