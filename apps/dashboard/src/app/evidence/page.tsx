"use client";

import Link from "next/link";
import { useCallback, useEffect, useMemo, useState } from "react";
import {
  formatCheckLabel,
  formatDuration,
  formatUtcShort,
  statusBadgeClasses,
} from "@/lib/format";
import type { RunEvidence, RunsListResponse } from "@/lib/types";

export default function EvidencePage() {
  const [runs, setRuns] = useState<RunEvidence[]>([]);
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [typeFilter, setTypeFilter] = useState<string>("ALL");
  const [statusFilter, setStatusFilter] = useState<string>("ALL");
  const [query, setQuery] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [copied, setCopied] = useState(false);

  const loadRuns = useCallback(async () => {
    try {
      const res = await fetch("/api/orchestrator/runs", { cache: "no-store" });
      if (!res.ok) {
        const text = await res.text();
        throw new Error(`Failed to load runs (${res.status}): ${text}`);
      }
      const data = (await res.json()) as RunsListResponse;
      setRuns(data.runs);
      setSelectedId((prev) =>
        prev && data.runs.some((r) => r.run_id === prev)
          ? prev
          : data.runs[0]?.run_id ?? null,
      );
      setError(null);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to load evidence archive");
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    const t = setTimeout(() => void loadRuns(), 0);
    return () => clearTimeout(t);
  }, [loadRuns]);

  const filtered = useMemo(() => {
    const q = query.trim().toLowerCase();
    return runs.filter((r) => {
      if (typeFilter !== "ALL" && r.run_type !== typeFilter) return false;
      if (statusFilter !== "ALL" && r.overall_status !== statusFilter) return false;
      if (!q) return true;
      return (
        r.run_id.toLowerCase().includes(q) ||
        r.git_sha.toLowerCase().includes(q) ||
        r.image_digest.toLowerCase().includes(q)
      );
    });
  }, [runs, typeFilter, statusFilter, query]);

  const selected = useMemo(
    () =>
      filtered.find((r) => r.run_id === selectedId) ??
      runs.find((r) => r.run_id === selectedId) ??
      null,
    [filtered, runs, selectedId],
  );

  function downloadSelected() {
    if (!selected) return;
    const blob = new Blob([JSON.stringify(selected, null, 2)], {
      type: "application/json",
    });
    const url = URL.createObjectURL(blob);
    const a = document.createElement("a");
    a.href = url;
    a.download = `${selected.run_id}.json`;
    a.click();
    URL.revokeObjectURL(url);
  }

  async function copySelected() {
    if (!selected) return;
    try {
      await navigator.clipboard.writeText(JSON.stringify(selected, null, 2));
      setCopied(true);
      setTimeout(() => setCopied(false), 1800);
    } catch {
      // Clipboard API may be unavailable in restricted contexts.
    }
  }

  function summarizeRun(r: RunEvidence): string {
    if (r.run_type === "PREFLIGHT") {
      const total = (r.passed_count ?? 0) + (r.failed_count ?? 0);
      return `${r.passed_count ?? 0}/${total} checks`;
    }
    if (r.run_type === "REHEARSAL") {
      const total = (r.passed_count ?? 0) + (r.failed_count ?? 0);
      return `${r.passed_count ?? 0}/${total} ticks`;
    }
    if (r.run_type === "RESTORE") {
      return `${r.synced_backends ?? 0}/34 backends`;
    }
    return "—";
  }

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <div>
          <h1 className="text-xl font-semibold tracking-tight text-slate-100">
            Evidence Vault &amp; Audit Trail
          </h1>
          <p className="mt-1 text-sm text-slate-400">
            Immutable JSON archives saved under <span className="font-mono text-slate-300">$HOME/step6-evidence/</span> on <span className="font-mono text-slate-300">cluster-a-cp</span>, linking run IDs to <span className="font-mono text-slate-300">chrony</span> offsets, <span className="font-mono text-slate-300">git_sha</span>, and GHCR digests.
          </p>
        </div>
        <button
          type="button"
          onClick={() => void loadRuns()}
          className="rounded-md border border-slate-700 bg-slate-900 px-3 py-1.5 text-sm font-medium text-slate-200 hover:bg-slate-800"
        >
          Refresh Archive
        </button>
      </div>

      {error ? (
        <div className="rounded-lg border border-rose-500/40 bg-rose-500/10 p-4 text-xs font-mono text-rose-200 break-all">
          {error}
        </div>
      ) : null}

      {/* Filters */}
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex flex-wrap items-center gap-2">
          {["ALL", "PREFLIGHT", "REHEARSAL", "RESTORE"].map((t) => (
            <button
              key={t}
              type="button"
              onClick={() => setTypeFilter(t)}
              className={`rounded-md border px-2.5 py-1 text-xs font-mono ${
                typeFilter === t
                  ? "border-sky-500 bg-sky-500/15 text-sky-200"
                  : "border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-200"
              }`}
            >
              {t}
            </button>
          ))}
          <span className="mx-1 text-slate-700">|</span>
          {["ALL", "PASS", "FAIL"].map((s) => (
            <button
              key={s}
              type="button"
              onClick={() => setStatusFilter(s)}
              className={`rounded-md border px-2.5 py-1 text-xs font-mono ${
                statusFilter === s
                  ? "border-emerald-500/60 bg-emerald-500/15 text-emerald-200"
                  : "border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-200"
              }`}
            >
              {s}
            </button>
          ))}
        </div>

        <input
          type="search"
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          placeholder="Filter run_id, git_sha, digest..."
          className="w-full sm:w-64 rounded-md border border-slate-700 bg-slate-950 px-3 py-1.5 font-mono text-xs text-slate-200 focus:border-sky-500 focus:outline-none"
        />
      </div>

      <div className="grid gap-6 lg:grid-cols-5">
        {/* Table */}
        <div className="rounded-xl border border-slate-800 bg-slate-900/60 overflow-hidden lg:col-span-3">
          <div className="overflow-x-auto">
            <table className="w-full text-left text-xs">
              <thead className="border-b border-slate-800 bg-slate-950/70 text-[11px] uppercase tracking-wider text-slate-400">
                <tr>
                  <th className="px-4 py-3">Run ID</th>
                  <th className="px-3 py-3">Type</th>
                  <th className="px-3 py-3">Status</th>
                  <th className="px-3 py-3">Result</th>
                  <th className="px-3 py-3">Duration</th>
                  <th className="px-3 py-3">Started (UTC)</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-slate-800/70 font-mono">
                {loading ? (
                  <tr>
                    <td colSpan={6} className="px-4 py-8 text-center text-slate-500">
                      Loading archive...
                    </td>
                  </tr>
                ) : filtered.length === 0 ? (
                  <tr>
                    <td colSpan={6} className="px-4 py-8 text-center text-slate-500">
                      No matching runs found.
                    </td>
                  </tr>
                ) : (
                  filtered.map((r) => {
                    const isSelected = selected?.run_id === r.run_id;
                    return (
                      <tr
                        key={r.run_id}
                        onClick={() => setSelectedId(r.run_id)}
                        className={`cursor-pointer transition ${
                          isSelected ? "bg-sky-500/10" : "hover:bg-slate-800/40"
                        }`}
                      >
                        <td className="px-4 py-2.5 text-slate-100 whitespace-nowrap">
                          {r.run_id}
                        </td>
                        <td className="px-3 py-2.5 text-sky-300">{r.run_type}</td>
                        <td className="px-3 py-2.5">
                          <span
                            className={`rounded-full border px-2 py-0.5 text-[10px] ${statusBadgeClasses(
                              r.overall_status,
                            )}`}
                          >
                            {r.overall_status}
                          </span>
                        </td>
                        <td className="px-3 py-2.5 text-slate-300 whitespace-nowrap">
                          {summarizeRun(r)}
                        </td>
                        <td className="px-3 py-2.5 text-slate-400 whitespace-nowrap">
                          {formatDuration(r.duration_ms)}
                        </td>
                        <td className="px-3 py-2.5 text-slate-400 whitespace-nowrap">
                          {formatUtcShort(r.started_utc)}
                        </td>
                      </tr>
                    );
                  })
                )}
              </tbody>
            </table>
          </div>
        </div>

        {/* Detail Inspector */}
        <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-5 lg:col-span-2 space-y-4">
          {selected ? (
            <>
              <div className="flex flex-wrap items-start justify-between gap-2">
                <div>
                  <div className="text-xs uppercase tracking-wider text-slate-400">
                    Selected Run
                  </div>
                  <h2 className="mt-0.5 font-mono text-sm font-semibold text-slate-100 break-all">
                    {selected.run_id}
                  </h2>
                </div>
                <span
                  className={`rounded-full border px-2.5 py-0.5 text-xs font-mono ${statusBadgeClasses(
                    selected.overall_status,
                  )}`}
                >
                  {selected.overall_status}
                </span>
              </div>

              <dl className="grid grid-cols-2 gap-3 text-xs border-y border-slate-800 py-3 font-mono">
                <div>
                  <dt className="text-slate-500 font-sans">git_sha</dt>
                  <dd className="text-slate-200 break-all">{selected.git_sha}</dd>
                </div>
                <div>
                  <dt className="text-slate-500 font-sans">image_digest</dt>
                  <dd className="text-slate-200 break-all">{selected.image_digest}</dd>
                </div>
                <div>
                  <dt className="text-slate-500 font-sans">Host</dt>
                  <dd className="text-slate-200">{selected.host}</dd>
                </div>
                <div>
                  <dt className="text-slate-500 font-sans">NTP Offset</dt>
                  <dd className="text-emerald-300">{selected.ntp_offset}</dd>
                </div>
              </dl>

              {selected.checks && selected.checks.length > 0 ? (
                <div className="space-y-1.5">
                  <div className="text-xs font-semibold text-slate-300">Checks</div>
                  {selected.checks.map((c) => (
                    <div
                      key={c.name}
                      className="flex items-center justify-between gap-2 rounded border border-slate-800 bg-slate-950/70 px-2.5 py-1.5 text-[11px]"
                    >
                      <span className="text-slate-300 truncate">
                        {formatCheckLabel(c.name)}
                      </span>
                      <span className="font-mono text-slate-500 shrink-0">
                        {c.latency_ms}ms · {c.status}
                      </span>
                    </div>
                  ))}
                </div>
              ) : null}

              {selected.samples && selected.samples.length > 0 ? (
                <div className="text-xs text-slate-300">
                  <span className="font-semibold">Rehearsal Samples:</span>{" "}
                  <span className="font-mono text-slate-400">
                    {selected.samples.length} ticks · min{" "}
                    {Math.min(...selected.samples.map((s) => s.a_eligible))}/34 · max{" "}
                    {Math.max(...selected.samples.map((s) => s.a_eligible))}/34
                  </span>
                </div>
              ) : null}

              <div className="flex flex-wrap gap-2">
                <button
                  type="button"
                  onClick={downloadSelected}
                  className="rounded-md bg-sky-500 px-3 py-1.5 text-xs font-semibold text-slate-950 hover:bg-sky-400"
                >
                  Download JSON
                </button>
                <button
                  type="button"
                  onClick={() => void copySelected()}
                  className="rounded-md border border-slate-700 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 hover:bg-slate-800"
                >
                  {copied ? "Copied!" : "Copy JSON"}
                </button>
                <Link
                  href={`/runs/${encodeURIComponent(selected.run_id)}/live`}
                  className="rounded-md border border-slate-700 bg-slate-950 px-3 py-1.5 text-xs text-sky-300 hover:bg-slate-800"
                >
                  Open Run View
                </Link>
              </div>

              <pre className="max-h-72 overflow-auto rounded-lg border border-slate-800 bg-slate-950 p-3 font-mono text-[10px] text-slate-300">
                {JSON.stringify(selected, null, 2)}
              </pre>
            </>
          ) : (
            <div className="py-12 text-center text-sm text-slate-500">
              Select a run from the table to inspect its archived JSON.
            </div>
          )}
        </div>
      </div>
    </div>
  );
}
