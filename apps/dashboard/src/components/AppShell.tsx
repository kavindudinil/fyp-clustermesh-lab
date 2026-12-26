"use client";

import Link from "next/link";
import { usePathname } from "next/navigation";
import { Suspense, useEffect, useState } from "react";
import type { HealthResponse } from "@/lib/types";

const NAV_ITEMS = [
  { href: "/topology", label: "Topology & Preflight" },
  { href: "/run/new", label: "Run Launcher" },
  { href: "/evidence", label: "Evidence Vault" },
  { href: "/compare", label: "Compare (Step 10)" },
  { href: "/kafka", label: "Kafka RQ3 (Step 12)" },
];

function NavLinksList({
  pathname,
  activeRunId,
}: {
  pathname: string | null;
  activeRunId: string | null;
}) {
  return (
    <nav className="flex items-center gap-1">
      {NAV_ITEMS.map((item) => {
        const isActive = pathname
          ? pathname === item.href || pathname.startsWith(`${item.href}/`)
          : false;
        return (
          <Link
            key={item.href}
            href={item.href}
            className={`rounded-md px-3 py-1.5 text-sm font-medium transition ${
              isActive
                ? "bg-slate-800 text-sky-300"
                : "text-slate-300 hover:bg-slate-900 hover:text-slate-100"
            }`}
          >
            {item.label}
          </Link>
        );
      })}
      {activeRunId ? (
        <Link
          href={`/runs/${encodeURIComponent(activeRunId)}/live`}
          className="ml-1 inline-flex items-center gap-1.5 rounded-md border border-amber-500/40 bg-amber-500/15 px-3 py-1.5 text-xs font-medium text-amber-200 hover:bg-amber-500/25"
        >
          <span className="h-2 w-2 rounded-full bg-amber-400 animate-pulse" />
          Live Run
        </Link>
      ) : null}
    </nav>
  );
}

function ActiveNavLinks({ activeRunId }: { activeRunId: string | null }) {
  const pathname = usePathname();
  return <NavLinksList pathname={pathname} activeRunId={activeRunId} />;
}

export function AppShell({ children }: { children: React.ReactNode }) {
  const [health, setHealth] = useState<HealthResponse | null>(null);
  const [offline, setOffline] = useState(false);

  useEffect(() => {
    let active = true;

    async function poll() {
      try {
        const res = await fetch("/api/orchestrator/health", { cache: "no-store" });
        if (!res.ok) {
          if (active) setOffline(true);
          return;
        }
        const data = (await res.json()) as HealthResponse;
        if (active) {
          setHealth(data);
          setOffline(false);
        }
      } catch {
        if (active) setOffline(true);
      }
    }

    void poll();
    const timer = setInterval(() => void poll(), 10000);
    return () => {
      active = false;
      clearInterval(timer);
    };
  }, []);

  return (
    <div className="min-h-screen flex flex-col">
      <header className="sticky top-0 z-20 border-b border-slate-800 bg-slate-950/90 backdrop-blur">
        <div className="mx-auto flex max-w-7xl flex-wrap items-center justify-between gap-4 px-4 py-3 sm:px-6">
          <div className="flex items-center gap-6">
            <Link href="/topology" className="flex items-center gap-2.5">
              <span className="inline-flex h-8 w-8 items-center justify-center rounded-lg border border-sky-500/40 bg-sky-500/15 text-xs font-bold text-sky-300">
                CM
              </span>
              <div className="leading-tight">
                <div className="text-sm font-semibold tracking-tight text-slate-100">
                  ClusterMesh Mission Control
                </div>
                <div className="text-[11px] text-slate-400 font-mono">
                  OCI E4.Flex · out-of-band · Steps 10–12
                </div>
              </div>
            </Link>

            <Suspense
              fallback={
                <NavLinksList
                  pathname={null}
                  activeRunId={health?.activeRunId ?? null}
                />
              }
            >
              <ActiveNavLinks activeRunId={health?.activeRunId ?? null} />
            </Suspense>
          </div>

          <div className="flex items-center gap-3 text-xs">
            <span
              className={`inline-flex items-center gap-1.5 rounded-full border px-2.5 py-1 font-mono ${
                offline
                  ? "border-rose-500/40 bg-rose-500/15 text-rose-300"
                  : health
                    ? "border-emerald-500/40 bg-emerald-500/15 text-emerald-300"
                    : "border-slate-700 bg-slate-900 text-slate-400"
              }`}
            >
              <span
                className={`h-1.5 w-1.5 rounded-full ${
                  offline
                    ? "bg-rose-400"
                    : health
                      ? "bg-emerald-400"
                      : "bg-slate-500"
                }`}
              />
              {offline
                ? "Orchestrator Unreachable"
                : health
                  ? `${health.hostname}:8080 UP`
                  : "Connecting..."}
            </span>
          </div>
        </div>
      </header>

      <main className="mx-auto w-full max-w-7xl flex-1 px-4 py-6 sm:px-6">
        {children}
      </main>

      <footer className="border-t border-slate-900 py-4 text-center text-xs text-slate-500 font-mono">
        Control plane only — zero dashboard traffic crosses Cluster A ↔ Cluster B datapaths · /compare (Step 10) active · /kafka (Step 12) active
      </footer>
    </div>
  );
}