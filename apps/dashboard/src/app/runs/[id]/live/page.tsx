"use client";

import Link from "next/link";
import { useParams, useRouter } from "next/navigation";
import { Suspense, useEffect, useRef, useState } from "react";
import { BackendCountChart } from "@/components/BackendCountChart";
import {
  formatCheckLabel,
  formatDuration,
  formatUtcTime,
  inferRunType,
  statusBadgeClasses,
} from "@/lib/format";
import type {
  CheckRecord,
  DoneEvent,
  LiveCheckEvent,
  RehearsalSample,
  RunEvidence,
  StartRunResponse,
  StreamEventItem,
  SummaryEvent,
} from "@/lib/types";

type ConnState = "CONNECTING" | "LIVE" | "RECONNECTING" | "CLOSED" | "ARCHIVED" | "COMPLETED";

function LiveRunContent() {
  const params = useParams<{ id: string }>();
  const router = useRouter();
  const runId = params?.id ?? "";

  const [connState, setConnState] = useState<ConnState>("CONNECTING");
  const [runStatus, setRunStatus] = useState<string>("RUNNING");
  const [startedUtc, setStartedUtc] = useState<string | null>(null);
  const [checks, setChecks] = useState<CheckRecord[]>([]);
  const [samples, setSamples] = useState<RehearsalSample[]>([]);
  const [summary, setSummary] = useState<SummaryEvent | null>(null);
  const [done, setDone] = useState<DoneEvent | null>(null);
  const [evidence, setEvidence] = useState<RunEvidence | null>(null);
  const [events, setEvents] = useState<StreamEventItem[]>([]);
  const [stopping, setStopping] = useState(false);
  const [restoring, setRestoring] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);

  const seenIdsRef = useRef<Set<string>>(new Set());
  const terminalRef = useRef(false);

  useEffect(() => {
    if (!runId) return;
    seenIdsRef.current = new Set();
    terminalRef.current = false;

    let closedByEffect = false;
    let source: EventSource | null = null;

    async function loadArchivedFallback() {
      try {
        const res = await fetch(
          `/api/orchestrator/runs/${encodeURIComponent(runId)}`,
          { cache: "no-store" },
        );
        if (!res.ok) {
          if (!closedByEffect) {
            setConnState("CLOSED");
            setNotice(`No active SSE stream or saved archive found for ${runId}.`);
          }
          return;
        }
        const archived = (await res.json()) as RunEvidence;
        if (closedByEffect) return;
        setEvidence(archived);
        setConnState("ARCHIVED");
        setRunStatus(archived.overall_status);
        setStartedUtc(archived.started_utc);
        if (archived.checks) setChecks(archived.checks);
        if (archived.samples) setSamples(archived.samples);
        setSummary({
          type: "summary",
          run_id: archived.run_id,
          overall_status: archived.overall_status,
          passed_count: archived.passed_count,
          failed_count: archived.failed_count,
          synced_backends: archived.synced_backends,
          duration_ms: archived.duration_ms,
          utc: archived.finished_utc,
        });
      } catch {
        if (!closedByEffect) {
          setConnState("CLOSED");
          setNotice("Unable to reach orchestrator API.");
        }
      }
    }

    async function fetchFinalEvidence() {
      try {
        const res = await fetch(
          `/api/orchestrator/runs/${encodeURIComponent(runId)}`,
          { cache: "no-store" },
        );
        if (res.ok && !closedByEffect) {
          const data = (await res.json()) as RunEvidence;
          setEvidence(data);
        }
      } catch {
        // Optional post-run fetch.
      }
    }

    function recordRaw(id: string, eventName: string, utc: string, raw: string) {
      setEvents((prev) => [{ id, event: eventName, utc, raw }, ...prev].slice(0, 120));
    }

    function handleStreamMessage(eventName: string, e: MessageEvent<string>) {
      const id = e.lastEventId || `${eventName}-${Date.now()}-${Math.random()}`;
      if (seenIdsRef.current.has(id)) return;
      seenIdsRef.current.add(id);

      const raw = e.data;
      try {
        const payload = JSON.parse(raw) as Record<string, unknown>;
        const utc = typeof payload.utc === "string" ? payload.utc : "";
        recordRaw(id, eventName, utc, raw);

        if (eventName === "run_event") {
          const type = payload.type;
          if (type === "started") {
            setStartedUtc(utc);
          } else if (type === "check") {
            const c = payload as unknown as LiveCheckEvent;
            setChecks((prev) => {
              const filtered = prev.filter((x) => x.name !== c.check);
              return [
                ...filtered,
                {
                  name: c.check,
                  status: c.status,
                  detail: c.detail,
                  utc: c.utc,
                  latency_ms: c.latency_ms,
                },
              ];
            });
          } else if (type === "sample") {
            const s = payload as unknown as RehearsalSample;
            setSamples((prev) => {
              const filtered = prev.filter((x) => x.tick !== s.tick);
              return [...filtered, s].sort((a, b) => a.tick - b.tick);
            });
          } else if (type === "summary") {
            setSummary(payload as unknown as SummaryEvent);
          }
        } else if (eventName === "run_complete" || eventName === "run_failed") {
          terminalRef.current = true;
          const d = payload as unknown as DoneEvent;
          setDone(d);
          setRunStatus(d.status);
          setConnState("COMPLETED");
          source?.close();
          void fetchFinalEvidence();
        }
      } catch {
        recordRaw(id, eventName, "", raw);
      }
    }

    async function connect() {
      const streamUrl = `/api/orchestrator/runs/${encodeURIComponent(runId)}/stream`;
      // Probe first to distinguish 404 (archived/restarted) from live SSE.
      try {
        const probe = await fetch(
          `/api/orchestrator/runs/${encodeURIComponent(runId)}`,
          { cache: "no-store" },
        );
        if (probe.ok) {
          // If already saved on disk and not currently active, load archived directly.
          const activeRes = await fetch("/api/orchestrator/runs/active", {
            cache: "no-store",
          });
          const activeData = activeRes.ok
            ? ((await activeRes.json()) as { activeRunId: string | null })
            : { activeRunId: null };
          if (activeData.activeRunId !== runId) {
            await loadArchivedFallback();
            return;
          }
        }
      } catch {
        // Proceed to EventSource anyway.
      }

      if (closedByEffect) return;
      source = new EventSource(streamUrl);

      source.onopen = () => {
        if (!closedByEffect && !terminalRef.current) setConnState("LIVE");
      };

      source.addEventListener("run_event", (ev) =>
        handleStreamMessage("run_event", ev as MessageEvent<string>),
      );
      source.addEventListener("log", (ev) =>
        handleStreamMessage("log", ev as MessageEvent<string>),
      );
      source.addEventListener("run_complete", (ev) =>
        handleStreamMessage("run_complete", ev as MessageEvent<string>),
      );
      source.addEventListener("run_failed", (ev) =>
        handleStreamMessage("run_failed", ev as MessageEvent<string>),
      );

      source.onerror = () => {
        if (closedByEffect || terminalRef.current) return;
        source?.close();
        setConnState("RECONNECTING");
        void loadArchivedFallback();
      };
    }

    void connect();

    return () => {
      closedByEffect = true;
      source?.close();
    };
  }, [runId]);

  async function handleStop() {
    setStopping(true);
    setNotice(null);
    try {
      const res = await fetch(
        `/api/orchestrator/runs/${encodeURIComponent(runId)}/stop`,
        { method: "POST" },
      );
      if (!res.ok) {
        const text = await res.text();
        setNotice(`Stop failed (${res.status}): ${text}`);
      } else {
        setNotice("Stop signal sent to orchestrator process group.");
      }
    } catch (err) {
      setNotice(err instanceof Error ? err.message : "Stop request failed");
    } finally {
      setStopping(false);
    }
  }

  async function handleTriggerRestore() {
    setRestoring(true);
    setNotice(null);
    try {
      const res = await fetch("/api/orchestrator/runs", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          type: "RESTORE",
          gitSha: evidence?.git_sha || "unknown",
          imageDigest: evidence?.image_digest || "none",
        }),
      });
      if (!res.ok) {
        const text = await res.text();
        setNotice(`Restore launch failed (${res.status}): ${text}`);
        return;
      }
      const started = (await res.json()) as StartRunResponse;
      router.push(`/runs/${encodeURIComponent(started.runId)}/live`);
    } catch (err) {
      setNotice(err instanceof Error ? err.message : "Restore launch failed");
    } finally {
      setRestoring(false);
    }
  }

  const runType = evidence?.run_type ?? inferRunType(runId);
  const latestSample = samples.length > 0 ? samples[samples.length - 1] : null;
  const isFinished =
    connState === "ARCHIVED" ||
    runStatus === "PASS" ||
    runStatus === "FAIL" ||
    runStatus === "STOPPED";

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-start justify-between gap-4">
        <div>
          <div className="flex flex-wrap items-center gap-2">
            <h1 className="text-xl font-semibold font-mono text-slate-100">
              {runId}
            </h1>
            <span className="rounded border border-slate-700 bg-slate-900 px-2 py-0.5 text-[11px] font-mono text-sky-300">
              {runType}
            </span>
            <span
              className={`rounded-full border px-2.5 py-0.5 text-xs font-mono ${statusBadgeClasses(
                runStatus,
              )}`}
            >
              {runStatus}
            </span>
            <span
              className={`rounded-full border px-2.5 py-0.5 text-[11px] font-mono ${statusBadgeClasses(
                connState === "ARCHIVED" ? "UP" : connState,
              )}`}
            >
              SSE: {connState}
            </span>
          </div>
          <p className="mt-1 text-xs font-mono text-slate-400">
            started {formatUtcTime(startedUtc)}
            {summary?.duration_ms !== undefined
              ? ` · duration ${formatDuration(summary.duration_ms)}`
              : ""}
            {done ? ` · exit_code=${done.exit_code}` : ""}
            {evidence?.ntp_offset ? ` · ntp ${evidence.ntp_offset}` : ""}
          </p>
        </div>

        <div className="flex flex-wrap items-center gap-2">
          {!isFinished ? (
            <button
              type="button"
              onClick={() => void handleStop()}
              disabled={stopping}
              className="rounded-md border border-rose-500/50 bg-rose-500/15 px-3.5 py-1.5 text-sm font-medium text-rose-200 hover:bg-rose-500/25 disabled:opacity-50"
            >
              {stopping ? "Stopping..." : "Stop Run"}
            </button>
          ) : (
            <button
              type="button"
              onClick={() => void handleTriggerRestore()}
              disabled={restoring}
              className="rounded-md border border-emerald-500/50 bg-emerald-500/15 px-3.5 py-1.5 text-sm font-medium text-emerald-200 hover:bg-emerald-500/25 disabled:opacity-50"
            >
              {restoring ? "Launching Restore..." : "Verify Restore (34/34)"}
            </button>
          )}
          <Link
            href="/run/new"
            className="rounded-md border border-slate-700 bg-slate-900 px-3 py-1.5 text-sm text-slate-200 hover:bg-slate-800"
          >
            New Run
          </Link>
          <Link
            href="/evidence"
            className="rounded-md border border-slate-700 bg-slate-900 px-3 py-1.5 text-sm text-slate-200 hover:bg-slate-800"
          >
            Evidence Vault
          </Link>
        </div>
      </div>

      {notice ? (
        <div className="rounded-lg border border-amber-500/40 bg-amber-500/10 p-3 text-xs font-mono text-amber-200">
          {notice}
        </div>
      ) : null}

      {/* Phase timeline strip */}
      <div className="grid gap-2 sm:grid-cols-4">
        {[
          { label: "1. Started", active: Boolean(startedUtc || evidence), time: startedUtc },
          {
            label:
              runType === "PREFLIGHT"
                ? "2. 6-Check Probes"
                : runType === "REHEARSAL"
                  ? "2. Live Ticks"
                  : "2. Ready & Sync Check",
            active:
              checks.length > 0 ||
              samples.length > 0 ||
              summary?.synced_backends !== undefined,
            time:
              checks.length > 0
                ? checks[checks.length - 1].utc
                : latestSample?.utc ?? null,
          },
          { label: "3. Summary Emitted", active: Boolean(summary), time: summary?.utc ?? null },
          {
            label: "4. Evidence Archived",
            active: Boolean(evidence || connState === "ARCHIVED"),
            time: evidence?.finished_utc ?? done?.utc ?? null,
          },
        ].map((step) => (
          <div
            key={step.label}
            className={`rounded-lg border p-3 ${
              step.active
                ? "border-sky-500/40 bg-sky-500/10"
                : "border-slate-800 bg-slate-900/50"
            }`}
          >
            <div className="text-xs font-medium text-slate-200">{step.label}</div>
            <div className="mt-1 text-[11px] font-mono text-slate-400">
              {formatUtcTime(step.time)}
            </div>
          </div>
        ))}
      </div>

      {/* PREFLIGHT Checks */}
      {(runType === "PREFLIGHT" || checks.length > 0) ? (
        <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-5">
          <div className="flex items-center justify-between mb-4">
            <h2 className="text-sm font-semibold text-slate-200">
              Preflight Security &amp; TLS Checks
            </h2>
            <span className="text-xs font-mono text-slate-400">
              {checks.filter((c) => c.status === "PASS").length} passed /{" "}
              {checks.length} received
            </span>
          </div>
          <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
            {checks.map((c) => (
              <div
                key={c.name}
                className="rounded-lg border border-slate-800 bg-slate-950/80 p-3.5"
              >
                <div className="flex items-center justify-between gap-2">
                  <span className="text-xs font-medium text-slate-200">
                    {formatCheckLabel(c.name)}
                  </span>
                  <span
                    className={`rounded border px-1.5 py-0.5 text-[10px] font-mono ${statusBadgeClasses(
                      c.status,
                    )}`}
                  >
                    {c.status}
                  </span>
                </div>
                <p className="mt-2 font-mono text-[11px] text-slate-400 break-words">
                  {c.detail}
                </p>
                <div className="mt-2 flex items-center justify-between text-[10px] font-mono text-slate-500">
                  <span>{c.latency_ms} ms</span>
                  <span>{formatUtcTime(c.utc)}</span>
                </div>
              </div>
            ))}
            {checks.length === 0 ? (
              <div className="sm:col-span-2 lg:col-span-3 rounded-lg border border-dashed border-slate-800 p-6 text-center text-xs font-mono text-slate-500">
                Waiting for check events from cluster-a-cp...
              </div>
            ) : null}
          </div>
        </div>
      ) : null}

      {/* REHEARSAL 3 Live Probe Cards + Backend Count Chart */}
      {(runType === "REHEARSAL" || samples.length > 0) ? (
        <div className="space-y-4">
          <div className="grid gap-4 sm:grid-cols-3">
            <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-4">
              <div className="text-xs uppercase tracking-wider text-slate-400">
                echo-tls Global (TLS 1.3)
              </div>
              <div className="mt-2 flex items-center justify-between">
                <span className="font-mono text-lg font-semibold text-slate-100">
                  {latestSample ? (latestSample.global_ok ? "cluster-b OK" : "FAIL") : "—"}
                </span>
                <span
                  className={`rounded-full border px-2 py-0.5 text-xs font-mono ${statusBadgeClasses(
                    latestSample ? (latestSample.global_ok ? "PASS" : "FAIL") : "UNKNOWN",
                  )}`}
                >
                  {latestSample ? (latestSample.global_ok ? "PASS" : "FAIL") : "WAIT"}
                </span>
              </div>
              <div className="mt-1 text-xs font-mono text-slate-500">
                {samples.filter((s) => s.global_ok).length}/{samples.length} ticks OK
              </div>
            </div>

            <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-4">
              <div className="text-xs uppercase tracking-wider text-slate-400">
                echo-mixed A/B Target
              </div>
              <div className="mt-2 flex items-center justify-between">
                <span className="font-mono text-lg font-semibold text-slate-100">
                  {latestSample ? latestSample.mixed_cluster : "—"}
                </span>
                <span
                  className={`rounded-full border px-2 py-0.5 text-xs font-mono ${statusBadgeClasses(
                    latestSample
                      ? latestSample.mixed_cluster !== "none"
                        ? "PASS"
                        : "FAIL"
                      : "UNKNOWN",
                  )}`}
                >
                  {latestSample
                    ? latestSample.mixed_cluster !== "none"
                      ? "PASS"
                      : "FAIL"
                    : "WAIT"}
                </span>
              </div>
              <div className="mt-1 text-xs font-mono text-slate-500">
                A: {samples.filter((s) => s.mixed_cluster === "cluster-a").length} · B:{" "}
                {samples.filter((s) => s.mixed_cluster === "cluster-b").length}
              </div>
            </div>

            <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-4">
              <div className="text-xs uppercase tracking-wider text-slate-400">
                Direct-B CA-Verified
              </div>
              <div className="mt-2 flex items-center justify-between">
                <span className="font-mono text-lg font-semibold text-slate-100">
                  {latestSample ? (latestSample.direct_b_ok ? "Direct OK" : "FAIL") : "—"}
                </span>
                <span
                  className={`rounded-full border px-2 py-0.5 text-xs font-mono ${statusBadgeClasses(
                    latestSample ? (latestSample.direct_b_ok ? "PASS" : "FAIL") : "UNKNOWN",
                  )}`}
                >
                  {latestSample ? (latestSample.direct_b_ok ? "PASS" : "FAIL") : "WAIT"}
                </span>
              </div>
              <div className="mt-1 text-xs font-mono text-slate-500">
                {samples.filter((s) => s.direct_b_ok).length}/{samples.length} ticks OK
              </div>
            </div>
          </div>

          <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-5">
            <div className="flex flex-wrap items-center justify-between gap-2 mb-3">
              <div>
                <h2 className="text-sm font-semibold text-slate-200">
                  Synced Cluster B Backends (a_eligible)
                </h2>
                <p className="text-xs text-slate-400">
                  Observed on <span className="font-mono">cluster-a-worker</span> via <span className="font-mono">cilium-dbg service list</span> per rehearsal tick.
                </p>
              </div>
              <span className="font-mono text-xs text-emerald-300">
                {latestSample
                  ? `tick ${latestSample.tick}/${latestSample.ticks} · ${latestSample.a_eligible}/34`
                  : "waiting..."}
              </span>
            </div>
            <BackendCountChart samples={samples} target={34} />
          </div>
        </div>
      ) : null}

      {/* RESTORE Card */}
      {runType === "RESTORE" || summary?.synced_backends !== undefined ? (
        <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-5 flex flex-wrap items-center justify-between gap-4">
          <div>
            <h2 className="text-sm font-semibold text-slate-200">
              Clean-State Restore Verification
            </h2>
            <p className="mt-1 text-xs text-slate-400">
              Confirms <span className="font-mono">client-allowed</span> &amp; <span className="font-mono">client-untrusted</span> Ready and all Cluster B <span className="font-mono">echo-tls</span> endpoints synced.
            </p>
          </div>
          <div className="flex items-center gap-3">
            <span className="font-mono text-2xl font-bold text-slate-100">
              {summary?.synced_backends ?? evidence?.synced_backends ?? "—"} / 34
            </span>
            <span
              className={`rounded-full border px-2.5 py-0.5 text-xs font-mono ${statusBadgeClasses(
                summary?.overall_status ?? evidence?.overall_status ?? runStatus,
              )}`}
            >
              {summary?.overall_status ?? evidence?.overall_status ?? runStatus}
            </span>
          </div>
        </div>
      ) : null}

      {/* Raw SSE / Archived Event Stream */}
      <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-5">
        <div className="flex items-center justify-between mb-3">
          <h2 className="text-sm font-semibold text-slate-200">
            Raw Event Stream
          </h2>
          <span className="text-xs font-mono text-slate-400">
            {events.length > 0
              ? `${events.length} SSE frames received`
              : connState === "ARCHIVED"
                ? "Loaded from archived JSON on disk"
                : "awaiting frames"}
          </span>
        </div>

        {events.length > 0 ? (
          <div className="max-h-72 overflow-y-auto rounded-lg border border-slate-800 bg-slate-950 p-3 space-y-1.5 font-mono text-[11px]">
            {events.map((ev) => (
              <div key={ev.id} className="flex gap-3 border-b border-slate-900 pb-1.5">
                <span className="shrink-0 text-slate-500">#{ev.id}</span>
                <span className="shrink-0 text-sky-400">{ev.event}</span>
                <span className="break-all text-slate-300">{ev.raw}</span>
              </div>
            ))}
          </div>
        ) : evidence ? (
          <pre className="max-h-80 overflow-auto rounded-lg border border-slate-800 bg-slate-950 p-3 font-mono text-[11px] text-slate-300">
            {JSON.stringify(evidence, null, 2)}
          </pre>
        ) : (
          <div className="rounded-lg border border-dashed border-slate-800 p-4 text-xs font-mono text-slate-500">
            No frames yet.
          </div>
        )}
      </div>
    </div>
  );
}

export default function LiveRunPage() {
  return (
    <Suspense
      fallback={
        <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-6 font-mono text-xs text-slate-400">
          Loading live run stream...
        </div>
      }
    >
      <LiveRunContent />
    </Suspense>
  );
}
