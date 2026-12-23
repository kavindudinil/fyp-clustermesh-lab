export function formatUtcTime(iso?: string | null): string {
  if (!iso) return "—";
  const match = iso.match(/T(\d{2}:\d{2}:\d{2}(?:\.\d{1,3})?)Z?/);
  return match ? `${match[1]} UTC` : iso;
}

export function formatUtcShort(iso?: string | null): string {
  if (!iso) return "—";
  const match = iso.match(/^(\d{4}-\d{2}-\d{2})T(\d{2}:\d{2}:\d{2})/);
  return match ? `${match[1]} ${match[2]}Z` : iso;
}

export function formatDuration(ms?: number | null): string {
  if (ms === undefined || ms === null || Number.isNaN(ms)) return "—";
  if (ms < 1000) return `${ms} ms`;
  return `${(ms / 1000).toFixed(2)} s`;
}

export function formatCheckLabel(name: string): string {
  const labels: Record<string, string> = {
    clustermesh_peering: "ClusterMesh Peering",
    remote_backends_34: "Remote Backends (34/34)",
    echo_tls_remote_only: "echo-tls Remote-Only TLS 1.3",
    echo_mixed_ab: "echo-mixed A/B Balance",
    direct_a_and_b_tls: "Direct-A & Direct-B CA Probes",
    wrong_server_id_rejection: "Wrong-ID SAN Rejection (rc=60)",
  };
  return labels[name] ?? name;
}

export function statusBadgeClasses(status?: string | null): string {
  switch ((status ?? "").toUpperCase()) {
    case "PASS":
    case "UP":
    case "CONNECTED":
    case "LIVE":
    case "COMPLETED":
      return "bg-emerald-500/15 text-emerald-300 border-emerald-500/40";
    case "RUNNING":
    case "CONNECTING":
    case "RECONNECTING":
    case "STOPPING":
      return "bg-amber-500/15 text-amber-300 border-amber-500/40";
    case "FAIL":
    case "FAILED":
    case "DOWN":
    case "DEGRADED":
    case "STOPPED":
    case "ERROR":
      return "bg-rose-500/15 text-rose-300 border-rose-500/40";
    default:
      return "bg-slate-800 text-slate-300 border-slate-700";
  }
}

export function inferRunType(runId: string): string {
  if (runId.startsWith("preflight-")) return "PREFLIGHT";
  if (runId.startsWith("rehearsal-")) return "REHEARSAL";
  if (runId.startsWith("restore-")) return "RESTORE";
  return "RUN";
}
