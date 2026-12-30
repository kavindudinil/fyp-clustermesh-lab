package logger

import (
	"encoding/json"
	"io"
	"sync"
)

type AttemptRecord struct {
	Attempt     int     `json:"attempt"`
	Path        string  `json:"path"`
	DialTarget  string  `json:"dial_target"`
	StartedUTC  string  `json:"started_utc"`
	LatencyMS   float64 `json:"latency_ms"`
	HTTPStatus  int     `json:"http_status"`
	TLSVerified bool    `json:"tls_verified"`
	TLSVersion  string  `json:"tls_version,omitempty"`
	PeerCN      string  `json:"peer_cn,omitempty"`
	OK          bool    `json:"ok"`
	ErrorClass  string  `json:"error_class,omitempty"`
	ErrorDetail string  `json:"error_detail,omitempty"`
}

type RequestRecord struct {
	RunID              string          `json:"run_id"`
	Seq                int             `json:"seq"`
	Policy             string          `json:"policy"`
	Method             string          `json:"method"`
	TargetURL          string          `json:"target_url"`
	ExpectedHost       string          `json:"expected_host"`
	StartedUTC         string          `json:"started_utc"`
	FinishedUTC        string          `json:"finished_utc"`
	LatencyMS          float64         `json:"latency_ms"`
	DeadlineMS         int64           `json:"deadline_ms"`
	Success            bool            `json:"success"`
	PathUsed           string          `json:"path_used"`
	FallbackUsed       bool            `json:"fallback_used"`
	FallbackSkipReason string          `json:"fallback_skip_reason,omitempty"`
	GateDecision       string          `json:"gate_decision,omitempty"`
	MLProb             *float64        `json:"ml_prob,omitempty"`
	MLLogit            *float64        `json:"ml_logit,omitempty"`
	GateLatencyUS      int64           `json:"gate_latency_us,omitempty"`
	SnapshotFrozen     bool            `json:"snapshot_frozen,omitempty"`
	SnapshotAgeMS      int64           `json:"snapshot_age_ms,omitempty"`
	AttemptCount       int             `json:"attempt_count"`
	HTTPStatus         int             `json:"http_status"`
	TLSVerified        bool            `json:"tls_verified"`
	TLSVersion         string          `json:"tls_version,omitempty"`
	ServedCluster      string          `json:"served_cluster,omitempty"`
	ServedPod          string          `json:"served_pod,omitempty"`
	ServedPodIP        string          `json:"served_pod_ip,omitempty"`
	ErrorClass         string          `json:"error_class,omitempty"`
	ErrorDetail        string          `json:"error_detail,omitempty"`
	Attempts           []AttemptRecord `json:"attempts"`
}

type Writer struct {
	mu  sync.Mutex
	enc *json.Encoder
}

func NewWriter(w io.Writer) *Writer {
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	return &Writer{enc: enc}
}

func (w *Writer) Write(rec RequestRecord) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.enc.Encode(rec)
}
