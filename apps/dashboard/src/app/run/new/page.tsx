"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { useEffect, useState } from "react";
import type { ActiveRunResponse, RunType, StartRunResponse } from "@/lib/types";

const RUN_OPTIONS: Array<{
  type: RunType;
  title: string;
  duration: string;
  description: string;
  script: string;
}> = [
  {
    type: "PREFLIGHT",
    title: "6-Check Step 5 Preflight",
    duration: "~6s",
    description:
      "Validates ClusterMesh 2/2 peering, 34/34 remote echo-tls endpoints, TLS 1.3 remote-only probe, mixed A/B distribution (20 probes), Direct-A/Direct-B CA probes, and wrong-identity SAN mismatch rejection (rc=60).",
    script: "preflight.sh",
  },
  {
    type: "REHEARSAL",
    title: "Non-Destructive Live Rehearsal",
    duration: "~15–20s",
    description:
      "Streams 10 consecutive ticks of Cluster A eligible backend count plus live global echo-tls, echo-mixed A/B, and Direct-B TLS 1.3 probes via SSE to verify end-to-end Mission Control telemetry without injecting faults.",
    script: "rehearsal.sh",
  },
  {
    type: "RESTORE",
    title: "Clean-State Restore Check",
    duration: "~2s",
    description:
      "Waits for client-allowed and client-untrusted pods to report Ready and confirms all 34/34 remote echo-tls endpoints remain synced on cluster-a-worker.",
    script: "restore.sh",
  },
];

const GIT_SHA_RE = /^([a-fA-F0-9]{7,40}|unknown)$/;
const DIGEST_RE = /^(none|sha256:[a-fA-F0-9]{64})$/;

export default function NewRunPage() {
  const router = useRouter();
  const [selectedType, setSelectedType] = useState<RunType>("REHEARSAL");
  const [gitSha, setGitSha] = useState("unknown");
  const [imageDigest, setImageDigest] = useState("none");
  const [activeRunId, setActiveRunId] = useState<string | null>(null);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let active = true;
    async function checkLock() {
      try {
        const res = await fetch("/api/orchestrator/runs/active", {
          cache: "no-store",
        });
        if (!res.ok) return;
        const data = (await res.json()) as ActiveRunResponse;
        if (active) setActiveRunId(data.activeRunId);
      } catch {
        // Ignore transient poll error; submit handles errors explicitly.
      }
    }
    void checkLock();
    const timer = setInterval(() => void checkLock(), 5000);
    return () => {
      active = false;
      clearInterval(timer);
    };
  }, []);

  async function handleSubmit(e: React.FormEvent) {
    e.preventDefault();
    setError(null);

    const trimmedSha = gitSha.trim() || "unknown";
    const trimmedDigest = imageDigest.trim() || "none";

    if (!GIT_SHA_RE.test(trimmedSha)) {
      setError('git_sha must be 7–40 hex characters or "unknown".');
      return;
    }
    if (!DIGEST_RE.test(trimmedDigest)) {
      setError('image_digest must be "none" or "sha256:<64 hex chars>".');
      return;
    }

    setSubmitting(true);
    try {
      const res = await fetch("/api/orchestrator/runs", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          type: selectedType,
          gitSha: trimmedSha,
          imageDigest: trimmedDigest,
        }),
      });

      if (res.status === 409) {
        const text = await res.text();
        setError(`Single-active-run lock rejected launch: ${text}`);
        return;
      }

      if (!res.ok) {
        const text = await res.text();
        setError(`Launch failed (${res.status}): ${text}`);
        return;
      }

      const data = (await res.json()) as StartRunResponse;
      router.push(`/runs/${encodeURIComponent(data.runId)}/live`);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to start run");
    } finally {
      setSubmitting(false);
    }
  }

  return (
    <div className="mx-auto max-w-4xl space-y-6">
      <div>
        <h1 className="text-xl font-semibold tracking-tight text-slate-100">
          Experiment Launcher &amp; Guardrails
        </h1>
        <p className="mt-1 text-sm text-slate-400">
          Triggers allowlisted scripts on <span className="font-mono text-slate-300">cluster-a-cp</span> with a strict single-active-run lock and captures provenance metadata in every archived JSON run.
        </p>
      </div>

      {activeRunId ? (
        <div className="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-amber-500/40 bg-amber-500/10 p-4 text-sm text-amber-200">
          <div>
            <div className="font-semibold">Single-Active-Run Lock Engaged</div>
            <p className="mt-0.5 text-xs font-mono text-amber-300">
              {activeRunId} is currently executing on cluster-a-cp.
            </p>
          </div>
          <Link
            href={`/runs/${encodeURIComponent(activeRunId)}/live`}
            className="rounded-md bg-amber-400 px-3 py-1.5 text-xs font-semibold text-slate-950 hover:bg-amber-300"
          >
            Open Live Stream
          </Link>
        </div>
      ) : null}

      <form onSubmit={handleSubmit} className="space-y-6">
        <div className="space-y-3">
          <div className="text-xs font-semibold uppercase tracking-wider text-slate-400">
            1. Select Allowlisted Step 6 Action
          </div>
          <div className="grid gap-3 md:grid-cols-3">
            {RUN_OPTIONS.map((opt) => {
              const selected = selectedType === opt.type;
              return (
                <button
                  key={opt.type}
                  type="button"
                  onClick={() => setSelectedType(opt.type)}
                  className={`rounded-xl border p-4 text-left transition ${
                    selected
                      ? "border-sky-500 bg-sky-500/10 ring-1 ring-sky-500/40"
                      : "border-slate-800 bg-slate-900/60 hover:border-slate-700"
                  }`}
                >
                  <div className="flex items-center justify-between gap-2">
                    <span className="font-mono text-xs font-semibold text-sky-300">
                      {opt.type}
                    </span>
                    <span className="text-[11px] font-mono text-slate-400">
                      {opt.duration}
                    </span>
                  </div>
                  <div className="mt-2 text-sm font-semibold text-slate-100">
                    {opt.title}
                  </div>
                  <p className="mt-2 text-xs leading-relaxed text-slate-400">
                    {opt.description}
                  </p>
                  <div className="mt-3 text-[11px] font-mono text-slate-500">
                    script: {opt.script}
                  </div>
                </button>
              );
            })}
          </div>
        </div>

        <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-5 space-y-4">
          <div className="text-xs font-semibold uppercase tracking-wider text-slate-400">
            2. Run Provenance Metadata
          </div>
          <div className="grid gap-4 sm:grid-cols-2">
            <label className="block space-y-1.5">
              <span className="text-xs font-medium text-slate-300">
                git_sha (7–40 hex or <span className="font-mono">unknown</span>)
              </span>
              <input
                type="text"
                value={gitSha}
                onChange={(e) => setGitSha(e.target.value)}
                placeholder="unknown"
                maxLength={40}
                className="w-full rounded-md border border-slate-700 bg-slate-950 px-3 py-2 font-mono text-xs text-slate-100 focus:border-sky-500 focus:outline-none"
              />
            </label>

            <label className="block space-y-1.5">
              <span className="text-xs font-medium text-slate-300">
                image_digest (<span className="font-mono">none</span> or <span className="font-mono">sha256:...</span>)
              </span>
              <input
                type="text"
                value={imageDigest}
                onChange={(e) => setImageDigest(e.target.value)}
                placeholder="none"
                maxLength={80}
                className="w-full rounded-md border border-slate-700 bg-slate-950 px-3 py-2 font-mono text-xs text-slate-100 focus:border-sky-500 focus:outline-none"
              />
            </label>
          </div>
          <p className="text-xs text-slate-500">
            Custom GHCR image digests populate automatically after Step 8&apos;s manual <span className="font-mono">Deploy to lab</span> workflow lands; leave as <span className="font-mono">none</span> for Step 6 baseline probes.
          </p>
        </div>

        <div className="rounded-xl border border-dashed border-slate-800 bg-slate-950/50 p-4 text-xs text-slate-400">
          <span className="font-semibold text-slate-300">Fault Injection Locked:</span>{" "}
          Scaling Cluster B&apos;s <span className="font-mono">clustermesh-apiserver</span> to 0 replicas (Step 7 Go/No-Go gate) and RQ1–RQ3 matrix selectors unlock after Step 6 exits cleanly.
        </div>

        {error ? (
          <div className="rounded-lg border border-rose-500/40 bg-rose-500/10 p-3 text-xs font-mono text-rose-200 break-all">
            {error}
          </div>
        ) : null}

        <div className="flex items-center justify-end gap-3">
          <Link
            href="/topology"
            className="rounded-md border border-slate-700 px-4 py-2 text-sm text-slate-300 hover:bg-slate-900"
          >
            Cancel
          </Link>
          <button
            type="submit"
            disabled={submitting || Boolean(activeRunId)}
            className="rounded-md bg-sky-500 px-5 py-2 text-sm font-semibold text-slate-950 hover:bg-sky-400 disabled:cursor-not-allowed disabled:opacity-50"
          >
            {submitting ? "Launching..." : `Start ${selectedType}`}
          </button>
        </div>
      </form>
    </div>
  );
}
