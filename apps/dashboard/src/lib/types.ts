export type RunType = "PREFLIGHT" | "REHEARSAL" | "RESTORE";

export interface HealthResponse {
  status: string;
  hostname: string;
  utcNow: string;
  ntpOffset: string;
  activeRunId: string | null;
}

export interface MeshStatusResponse {
  connected: boolean;
  remoteBackends: number;
  checkedUtc: string;
  rawSummary: string;
}

export interface ActiveRunResponse {
  activeRunId: string | null;
}

export interface StartRunRequest {
  type: RunType;
  gitSha: string;
  imageDigest: string;
}

export interface StartRunResponse {
  runId: string;
  type: string;
  status: string;
  startedUtc: string;
  streamUrl: string;
}

export interface StopRunResponse {
  runId: string;
  status: string;
}

export interface CheckRecord {
  name: string;
  status: "PASS" | "FAIL" | string;
  detail: string;
  utc: string;
  latency_ms: number;
}

export interface RehearsalSample {
  type?: string;
  tick: number;
  ticks: number;
  utc: string;
  elapsed_ms: number;
  tick_ms: number;
  a_eligible: number;
  global_ok: boolean;
  mixed_cluster: string;
  direct_b_ok: boolean;
}

export interface RunEvidence {
  run_id: string;
  run_type: RunType | string;
  git_sha: string;
  image_digest: string;
  host: string;
  ntp_offset: string;
  started_utc: string;
  finished_utc: string;
  duration_ms: number;
  overall_status: "PASS" | "FAIL" | string;
  passed_count?: number;
  failed_count?: number;
  synced_backends?: number;
  checks?: CheckRecord[];
  samples?: RehearsalSample[];
}

export interface RunsListResponse {
  runs: RunEvidence[];
}

export interface StreamEventItem {
  id: string;
  event: string;
  utc: string;
  raw: string;
}

export interface SummaryEvent {
  type: "summary";
  run_id: string;
  overall_status: string;
  passed_count?: number;
  failed_count?: number;
  synced_backends?: number;
  duration_ms?: number;
  utc: string;
}

export interface DoneEvent {
  type: "done";
  run_id: string;
  status: "PASS" | "FAIL" | "STOPPED" | string;
  exit_code: number;
  utc: string;
}

export interface LiveCheckEvent {
  type: "check";
  phase: string;
  check: string;
  status: "PASS" | "FAIL" | string;
  detail: string;
  utc: string;
  mono_ms: number;
  latency_ms: number;
}
