"use client";

export interface LabNodeInfo {
  id: string;
  label: string;
  ip: string;
  zone: string;
  shape: string;
  ram: string;
  disk: string;
  role: string;
  workloads: string[];
}

export const LAB_NODES: LabNodeInfo[] = [
  {
    id: "fyp-mgmt-gw",
    label: "fyp-mgmt-gw",
    ip: "10.100.3.10",
    zone: "subnet-mgmt",
    shape: "1 OCPU (E4.Flex)",
    ram: "2 GB RAM",
    disk: "50 GB",
    role: "Tailscale Subnet Router (SNAT)",
    workloads: [
      "Advertises /32 routes to all 4 cluster VMs",
      "Grants TCP 22 (all 4) & TCP 8080 (cluster-a-cp only)",
      "Does not join either Kubernetes cluster",
    ],
  },
  {
    id: "cluster-a-cp",
    label: "cluster-a-cp",
    ip: "10.100.1.10",
    zone: "FD-1 · subnet-a",
    shape: "2 OCPU (4 vCPU)",
    ram: "8 GB RAM",
    disk: "50 GB",
    role: "Cluster A Control Plane & Orchestrator",
    workloads: [
      "Kubernetes API server (v1.36.8)",
      "KVStoreMesh (0s vs 30s TTL)",
      "Spring Boot orchestrator (10.100.1.10:8080, out-of-band)",
    ],
  },
  {
    id: "cluster-a-worker",
    label: "cluster-a-worker",
    ip: "10.100.1.11",
    zone: "FD-1 · subnet-a",
    shape: "4 OCPU (8 vCPU)",
    ram: "16 GB RAM",
    disk: "60 GB",
    role: "Cluster A Workload Node",
    workloads: [
      "client-allowed & client-untrusted probe pods",
      "echo-mixed-a local backend (10.11.234.141)",
      "Step 8 Go HTTP client & Step 11 Java Kafka producer",
    ],
  },
  {
    id: "cluster-b-cp",
    label: "cluster-b-cp",
    ip: "10.100.2.10",
    zone: "FD-2 · subnet-b",
    shape: "2 OCPU (4 vCPU)",
    ram: "8 GB RAM",
    disk: "50 GB",
    role: "Cluster B Control Plane & Fault Target",
    workloads: [
      "Kubernetes API server (v1.36.8)",
      "clustermesh-apiserver (scale-to-0 target in Step 7)",
    ],
  },
  {
    id: "cluster-b-worker",
    label: "cluster-b-worker",
    ip: "10.100.2.11",
    zone: "FD-2 · subnet-b",
    shape: "4 OCPU (8 vCPU)",
    ram: "24 GB RAM",
    disk: "100 GB",
    role: "Cluster B Workload Node",
    workloads: [
      "echo-tls (34/34 pods, 10.11.188.28:8443)",
      "echo-mixed-b & echo-wrong-id (10.11.219.18:8443)",
      "Step 11 Strimzi KRaft Kafka + 20-40 GiB local-path PVC",
    ],
  },
];

interface TopologyGraphProps {
  connected: boolean | null;
  remoteBackends: number | null;
  selectedId: string;
  onSelect: (id: string) => void;
}

export function TopologyGraph({
  connected,
  remoteBackends,
  selectedId,
  onSelect,
}: TopologyGraphProps) {
  const linkColor =
    connected === null ? "#64748b" : connected ? "#10b981" : "#f43f5e";
  const linkDash = connected ? undefined : "6 5";

  const nodeStroke = (id: string, defaultStroke: string) =>
    selectedId === id ? "#38bdf8" : defaultStroke;

  return (
    <div className="w-full overflow-x-auto">
      <svg
        viewBox="0 0 820 340"
        className="w-full min-w-[660px] h-auto"
        role="img"
        aria-label="Interactive Cilium ClusterMesh 4-VM topology diagram"
      >
        {/* VCN Zone boxes */}
        <rect
          x={18}
          y={116}
          width={255}
          height={208}
          rx={12}
          fill="#0f172a"
          stroke="#1e293b"
          strokeWidth={1.5}
        />
        <text x={32} y={138} className="fill-sky-400 text-[11px] font-semibold">
          CLUSTER A · Pods 10.10.0.0/16 · Svc 10.11.0.0/16
        </text>

        <rect
          x={545}
          y={116}
          width={257}
          height={208}
          rx={12}
          fill="#0f172a"
          stroke="#1e293b"
          strokeWidth={1.5}
        />
        <text x={559} y={138} className="fill-indigo-400 text-[11px] font-semibold">
          CLUSTER B · Pods 10.20.0.0/16 · Svc 10.21.0.0/16
        </text>

        {/* Control-plane access line: Windows -> Tailscale -> cluster-a-cp */}
        <line
          x1={245}
          y1={56}
          x2={315}
          y2={56}
          stroke="#38bdf8"
          strokeWidth={2}
          strokeDasharray="4 4"
        />
        <path
          d="M 410 82 L 410 100 L 145 100 L 145 152"
          fill="none"
          stroke="#38bdf8"
          strokeWidth={2}
          strokeDasharray="4 4"
        />
        <text x={275} y={96} textAnchor="middle" className="fill-sky-300 text-[10px] font-mono">
          SNAT 10.100.3.10 → TCP 8080 (out-of-band API / SSE)
        </text>

        {/* Intra-cluster links */}
        <line x1={145} y1={212} x2={145} y2={242} stroke="#475569" strokeWidth={2} />
        <line x1={673} y1={212} x2={673} y2={242} stroke="#475569" strokeWidth={2} />

        {/* Cross-cluster ClusterMesh links */}
        <line
          x1={258}
          y1={182}
          x2={560}
          y2={182}
          stroke={linkColor}
          strokeWidth={2.5}
          strokeDasharray={linkDash}
        />
        <rect
          x={325}
          y={162}
          width={168}
          height={36}
          rx={8}
          fill="#020617"
          stroke={linkColor}
          strokeWidth={1.25}
        />
        <text
          x={409}
          y={178}
          textAnchor="middle"
          className="fill-slate-100 text-[10px] font-semibold"
        >
          KVStoreMesh Control Link
        </text>
        <text
          x={409}
          y={192}
          textAnchor="middle"
          className="text-[10px] font-mono"
          fill={linkColor}
        >
          {connected === null
            ? "checking..."
            : connected
              ? "2/2 nodes connected"
              : "peering degraded"}
        </text>

        <line
          x1={258}
          y1={276}
          x2={560}
          y2={276}
          stroke="#64748b"
          strokeWidth={2.5}
          strokeDasharray="6 4"
        />
        <rect
          x={318}
          y={256}
          width={182}
          height={38}
          rx={8}
          fill="#020617"
          stroke="#475569"
          strokeWidth={1.25}
        />
        <text
          x={409}
          y={272}
          textAnchor="middle"
          className="fill-slate-200 text-[10px] font-semibold"
        >
          VXLAN Datapath (TLS 1.3)
        </text>
        <text
          x={409}
          y={287}
          textAnchor="middle"
          className="fill-emerald-300 text-[10px] font-mono"
        >
          echo-tls: {remoteBackends === null ? "—" : `${remoteBackends}/34`} synced
        </text>

        {/* Windows PC box */}
        <g>
          <rect
            x={30}
            y={30}
            width={215}
            height={52}
            rx={10}
            fill="#0f172a"
            stroke="#334155"
            strokeWidth={1.5}
          />
          <text x={137} y={52} textAnchor="middle" className="fill-slate-100 text-xs font-semibold">
            Windows Control Host
          </text>
          <text x={137} y={69} textAnchor="middle" className="fill-slate-400 text-[10px] font-mono">
            Next.js UI · localhost:3000
          </text>
        </g>

        {/* fyp-mgmt-gw */}
        <g
          className="cursor-pointer"
          onClick={() => onSelect("fyp-mgmt-gw")}
        >
          <rect
            x={315}
            y={30}
            width={190}
            height={52}
            rx={10}
            fill="#0f172a"
            stroke={nodeStroke("fyp-mgmt-gw", "#0ea5e9")}
            strokeWidth={selectedId === "fyp-mgmt-gw" ? 2.5 : 1.5}
          />
          <text x={410} y={52} textAnchor="middle" className="fill-sky-200 text-xs font-semibold">
            fyp-mgmt-gw
          </text>
          <text x={410} y={69} textAnchor="middle" className="fill-slate-400 text-[10px] font-mono">
            Tailscale · 10.100.3.10
          </text>
        </g>

        {/* cluster-a-cp */}
        <g
          className="cursor-pointer"
          onClick={() => onSelect("cluster-a-cp")}
        >
          <rect
            x={32}
            y={152}
            width={226}
            height={60}
            rx={10}
            fill="#111827"
            stroke={nodeStroke("cluster-a-cp", "#334155")}
            strokeWidth={selectedId === "cluster-a-cp" ? 2.5 : 1.5}
          />
          <text x={145} y={175} textAnchor="middle" className="fill-slate-100 text-xs font-semibold">
            cluster-a-cp (FD-1)
          </text>
          <text x={145} y={191} textAnchor="middle" className="fill-sky-300 text-[10px] font-mono">
            10.100.1.10 · API :8080
          </text>
          <text x={145} y={204} textAnchor="middle" className="fill-slate-400 text-[9px] font-mono">
            KVStoreMesh · Spring Boot
          </text>
        </g>

        {/* cluster-a-worker */}
        <g
          className="cursor-pointer"
          onClick={() => onSelect("cluster-a-worker")}
        >
          <rect
            x={32}
            y={242}
            width={226}
            height={68}
            rx={10}
            fill="#111827"
            stroke={nodeStroke("cluster-a-worker", "#334155")}
            strokeWidth={selectedId === "cluster-a-worker" ? 2.5 : 1.5}
          />
          <text x={145} y={264} textAnchor="middle" className="fill-slate-100 text-xs font-semibold">
            cluster-a-worker (FD-1)
          </text>
          <text x={145} y={280} textAnchor="middle" className="fill-sky-300 text-[10px] font-mono">
            10.100.1.11 · 4 OCPU / 16 GB
          </text>
          <text x={145} y={295} textAnchor="middle" className="fill-slate-400 text-[9px] font-mono">
            client-allowed · echo-mixed-a
          </text>
        </g>

        {/* cluster-b-cp */}
        <g
          className="cursor-pointer"
          onClick={() => onSelect("cluster-b-cp")}
        >
          <rect
            x={560}
            y={152}
            width={226}
            height={60}
            rx={10}
            fill="#111827"
            stroke={nodeStroke("cluster-b-cp", "#334155")}
            strokeWidth={selectedId === "cluster-b-cp" ? 2.5 : 1.5}
          />
          <text x={673} y={175} textAnchor="middle" className="fill-slate-100 text-xs font-semibold">
            cluster-b-cp (FD-2)
          </text>
          <text x={673} y={191} textAnchor="middle" className="fill-indigo-300 text-[10px] font-mono">
            10.100.2.10 · 2 OCPU / 8 GB
          </text>
          <text x={673} y={204} textAnchor="middle" className="fill-slate-400 text-[9px] font-mono">
            clustermesh-apiserver target
          </text>
        </g>

        {/* cluster-b-worker */}
        <g
          className="cursor-pointer"
          onClick={() => onSelect("cluster-b-worker")}
        >
          <rect
            x={560}
            y={242}
            width={226}
            height={68}
            rx={10}
            fill="#111827"
            stroke={nodeStroke("cluster-b-worker", "#334155")}
            strokeWidth={selectedId === "cluster-b-worker" ? 2.5 : 1.5}
          />
          <text x={673} y={264} textAnchor="middle" className="fill-slate-100 text-xs font-semibold">
            cluster-b-worker (FD-2)
          </text>
          <text x={673} y={280} textAnchor="middle" className="fill-indigo-300 text-[10px] font-mono">
            10.100.2.11 · 4 OCPU / 24 GB
          </text>
          <text x={673} y={295} textAnchor="middle" className="fill-slate-400 text-[9px] font-mono">
            echo-tls (34) · wrong-id · Kafka
          </text>
        </g>
      </svg>
    </div>
  );
}
