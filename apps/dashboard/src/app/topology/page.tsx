"use client";

import Link from "next/link";
import { useCallback, useEffect, useState } from "react";
import { LAB_NODES, TopologyGraph } from "@/components/TopologyGraph";
import {
  formatCheckLabel,
  formatDuration,
  formatUtcShort,
  statusBadgeClasses,
} from "@/lib/format";
import type {
  HealthResponse,
  MeshStatusResponse,
  RunEvidence,
  RunsListResponse,
} from "@/lib/types";

export default function TopologyPage() {
  const [health, setHealth] = useState<HealthResponse | null>(null);
  const [mesh, setMesh] = useState<MeshStatusResponse | null>(null);
  const [latestPreflight, setLatestPreflight] = useState<RunEvidence | null>(null);
  const [selectedNodeId, setSelectedNodeId] = useState("cluster-a-cp");
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);

  const loadSnapshot = useCallback(async (isManual: boolean) => {
    if (isManual) setRefreshing(true);
    try {
      const [hRes, mRes, rRes] = await Promise.all([
        fetch("/api/orchestrator/health", { cache: "no-store" }),
        fetch("/api/orchestrator/mesh/status", { cache: "no-store" }),
        fetch("/api/orchestrator/runs", { cache: "no-store" }),
      ]);

      if (!hRes.ok || !mRes.ok) {
        const body = await (hRes.ok ? mRes : hRes).text();
        throw new Error(`Orchestrator check failed (${hRes.ok ? mRes.status : hRes.status}): ${body}`);
      }

      const [hData, mData] = (await Promise.all([
        hRes.json(),
        mRes.json(),
      ])) as [HealthResponse, MeshStatusResponse];

      setHealth(hData);
      setMesh(mData);

      if (rRes.ok) {
        const rData = (await rRes.json()) as RunsListResponse;
        const found = rData.runs.find((r) => r.run_type === "PREFLIGHT") ?? null;
        setLatestPreflight(found);
      }

      setError(null);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to reach orchestrator");
    } finally {
      setLoading(false);
      setRefreshing(false);
    }
  }, []);

  useEffect(() => {
    const t = setTimeout(() => void loadSnapshot(false), 0);
    const interval = setInterval(() => void loadSnapshot(false), 15000);
    return () => {
      clearTimeout(t);
      clearInterval(interval);
    };
  }, [loadSnapshot]);

  const selectedNode =
    LAB_NODES.find((n) => n.id === selectedNodeId) ?? LAB_NODES[0];

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <div>
          <h1 className="text-xl font-semibold tracking-tight text-slate-100">
            Lab Preflight &amp; Live Topology
          </h1>
          <p className="mt-1 text-sm text-slate-400">
            Live status pulled directly from <span className="font-mono text-slate-300">cluster-a-cp</span> over Tailscale with VM-side <span className="font-mono text-slate-300">chrony</span> UTC timestamps.
          </p>
        </div>
        <div className="flex items-center gap-2">
          <button
            type="button"
            onClick={() => void loadSnapshot(true)}
            disabled={refreshing}
            className="rounded-md border border-slate-700 bg-slate-900 px-3 py-1.5 text-sm font-medium text-slate-200 hover:bg-slate-800 disabled:opacity-60"
          >
            {refreshing ? "Refreshing..." : "Refresh"}
          </button>
          <Link
            href="/run/new"
            className="rounded-md bg-sky-500 px-3.5 py-1.5 text-sm font-medium text-slate-950 hover:bg-sky-400"
          >
            New Run
          </Link>
        </div>
      </div>

      {error ? (
        <div className="rounded-lg border border-rose-500/40 bg-rose-500/10 p-4 text-sm text-rose-200">
          <div className="font-semibold">Orchestrator Connection Issue</div>
          <p className="mt-1 font-mono text-xs break-all text-rose-300">{error}</p>
        </div>
      ) : null}

      {/* Summary KPI cards */}
      <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
        <div className="rounded-xl border border-slate-800 bg-slate-900/70 p-4">
          <div className="text-xs uppercase tracking-wider text-slate-400">Orchestrator</div>
          <div className="mt-2 flex items-center justify-between">
            <span className="text-lg font-semibold font-mono text-slate-100">
              {loading ? "..." : health?.hostname ?? "Offline"}
            </span>
            <span
              className={`rounded-full border px-2 py-0.5 text-xs font-mono ${statusBadgeClasses(
                health?.status ?? (error ? "DOWN" : "UNKNOWN"),
              )}`}
            >
              {health?.status ?? (error ? "DOWN" : "—")}
            </span>
          </div>
          <div className="mt-2 text-xs text-slate-400 font-mono truncate">
            {health ? formatUtcShort(health.utcNow) : "10.100.1.10:8080"}
          </div>
        </div>

        <div className="rounded-xl border border-slate-800 bg-slate-900/70 p-4">
          <div className="text-xs uppercase tracking-wider text-slate-400">NTP Clock Sync</div>
          <div className="mt-2 text-sm font-semibold font-mono text-emerald-300 leading-snug">
            {loading ? "..." : health?.ntpOffset ?? "—"}
          </div>
          <div className="mt-2 text-xs text-slate-400">
            chrony source on <span className="font-mono">cluster-a-cp</span>
          </div>
        </div>

        <div className="rounded-xl border border-slate-800 bg-slate-900/70 p-4">
          <div className="text-xs uppercase tracking-wider text-slate-400">ClusterMesh Link</div>
          <div className="mt-2 flex items-center justify-between">
            <span className="text-sm font-semibold font-mono text-slate-100">
              {mesh ? mesh.rawSummary : "—"}
            </span>
            <span
              className={`rounded-full border px-2 py-0.5 text-xs font-mono ${statusBadgeClasses(
                mesh ? (mesh.connected ? "CONNECTED" : "DEGRADED") : "UNKNOWN",
              )}`}
            >
              {mesh ? (mesh.connected ? "OK" : "DEGRADED") : "—"}
            </span>
          </div>
          <div className="mt-2 text-xs text-slate-400 font-mono">
            {mesh ? `checked ${formatUtcShort(mesh.checkedUtc)}` : "awaiting status"}
          </div>
        </div>

        <div className="rounded-xl border border-slate-800 bg-slate-900/70 p-4">
          <div className="text-xs uppercase tracking-wider text-slate-400">echo-tls Backends</div>
          <div className="mt-2 flex items-baseline justify-between">
            <span className="text-2xl font-bold font-mono text-slate-100">
              {mesh ? `${mesh.remoteBackends} / 34` : "—"}
            </span>
            {health?.activeRunId ? (
              <Link
                href={`/runs/${encodeURIComponent(health.activeRunId)}/live`}
                className="text-xs font-mono text-amber-300 underline"
              >
                Active run
              </Link>
            ) : (
              <span className="text-xs font-mono text-slate-400">Lock: idle</span>
            )}
          </div>
          <div className="mt-1 text-xs text-slate-400 font-mono">
            10.11.188.28:8443 synced on A
          </div>
        </div>
      </div>

      {/* Topology + Node Inspector */}
      <div className="grid gap-6 lg:grid-cols-3">
        <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-4 lg:col-span-2">
          <div className="mb-3 flex items-center justify-between">
            <h2 className="text-sm font-semibold text-slate-200">
              Interactive 4-VM Lab Topology
            </h2>
            <span className="text-xs text-slate-400">Click any VM to inspect specs</span>
          </div>
          <TopologyGraph
            connected={mesh ? mesh.connected : null}
            remoteBackends={mesh ? mesh.remoteBackends : null}
            selectedId={selectedNodeId}
            onSelect={setSelectedNodeId}
          />
        </div>

        <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-5 flex flex-col justify-between">
          <div>
            <div className="text-xs uppercase tracking-wider text-sky-400 font-mono">
              Selected Node
            </div>
            <h3 className="mt-1 text-lg font-semibold font-mono text-slate-100">
              {selectedNode.label}
            </h3>
            <p className="mt-1 text-sm text-slate-300">{selectedNode.role}</p>

            <dl className="mt-4 grid grid-cols-2 gap-3 text-xs border-t border-slate-800 pt-4">
              <div>
                <dt className="text-slate-500">Private IP</dt>
                <dd className="mt-0.5 font-mono text-slate-200">{selectedNode.ip}</dd>
              </div>
              <div>
                <dt className="text-slate-500">Zone</dt>
                <dd className="mt-0.5 font-mono text-slate-200">{selectedNode.zone}</dd>
              </div>
              <div>
                <dt className="text-slate-500">Compute</dt>
                <dd className="mt-0.5 font-mono text-slate-200">{selectedNode.shape}</dd>
              </div>
              <div>
                <dt className="text-slate-500">Memory / Disk</dt>
                <dd className="mt-0.5 font-mono text-slate-200">
                  {selectedNode.ram} · {selectedNode.disk}
                </dd>
              </div>
            </dl>

            <div className="mt-4 border-t border-slate-800 pt-4">
              <div className="text-xs font-medium text-slate-400 mb-2">Allocated Workloads</div>
              <ul className="space-y-1.5 text-xs text-slate-300">
                {selectedNode.workloads.map((w) => (
                  <li key={w} className="flex items-start gap-2">
                    <span className="mt-1.5 h-1 w-1 shrink-0 rounded-full bg-sky-400" />
                    <span>{w}</span>
                  </li>
                ))}
              </ul>
            </div>
          </div>

          <div className="mt-5 flex flex-wrap gap-1.5 border-t border-slate-800 pt-4">
            {LAB_NODES.map((n) => (
              <button
                key={n.id}
                type="button"
                onClick={() => setSelectedNodeId(n.id)}
                className={`rounded px-2 py-1 text-[11px] font-mono border transition ${
                  n.id === selectedNode.id
                    ? "border-sky-500/60 bg-sky-500/15 text-sky-200"
                    : "border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-200"
                }`}
              >
                {n.label}
              </button>
            ))}
          </div>
        </div>
      </div>

      {/* Latest Preflight Checks */}
      <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-5">
        <div className="flex flex-wrap items-center justify-between gap-2 mb-4">
          <div>
            <h2 className="text-sm font-semibold text-slate-200">
              Latest Step 5 Preflight Result
            </h2>
            {latestPreflight ? (
              <p className="text-xs text-slate-400 font-mono mt-0.5">
                {latestPreflight.run_id} · {formatUtcShort(latestPreflight.started_utc)} ·{" "}
                {formatDuration(latestPreflight.duration_ms)} · git {latestPreflight.git_sha}
              </p>
            ) : (
              <p className="text-xs text-slate-400 mt-0.5">No archived preflight runs found yet.</p>
            )}
          </div>
          {latestPreflight ? (
            <div className="flex items-center gap-3">
              <span
                className={`rounded-full border px-2.5 py-0.5 text-xs font-mono ${statusBadgeClasses(
                  latestPreflight.overall_status,
                )}`}
              >
                {latestPreflight.overall_status} ({latestPreflight.passed_count ?? 0}/
                {(latestPreflight.passed_count ?? 0) + (latestPreflight.failed_count ?? 0)})
              </span>
              <Link
                href="/evidence"
                className="text-xs text-sky-400 hover:text-sky-300 underline"
              >
                Open Evidence Vault
              </Link>
            </div>
          ) : null}
        </div>

        {latestPreflight?.checks && latestPreflight.checks.length > 0 ? (
          <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
            {latestPreflight.checks.map((c) => (
              <div
                key={c.name}
                className="rounded-lg border border-slate-800 bg-slate-950/80 p-3.5"
              >
                <div className="flex items-center justify-between gap-2">
                  <div className="text-xs font-medium text-slate-200">
                    {formatCheckLabel(c.name)}
                  </div>
                  <span
                    className={`rounded border px-1.5 py-0.5 text-[10px] font-mono ${statusBadgeClasses(
                      c.status,
                    )}`}
                  >
                    {c.status}
                  </span>
                </div>
                <div className="mt-2 font-mono text-[11px] text-slate-400 break-words">
                  {c.detail}
                </div>
                <div className="mt-2 text-[10px] font-mono text-slate-500">
                  {c.latency_ms} ms
                </div>
              </div>
            ))}
          </div>
        ) : (
          <div className="rounded-lg border border-dashed border-slate-800 p-6 text-center text-sm text-slate-400">
            Run a <span className="font-mono text-slate-200">PREFLIGHT</span> suite from{" "}
            <Link href="/run/new" className="text-sky-400 underline">
              Run Launcher
            </Link>{" "}
            to populate live checks.
          </div>
        )}
      </div>
    </div>
  );
}
