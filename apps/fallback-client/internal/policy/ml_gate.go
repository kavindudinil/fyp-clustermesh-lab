package policy

import (
	"context"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"math"
	"net/http"
	"os"
	"sync"
	"time"

	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/config"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/logger"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/snapshot"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/tlsutil"
)

var expectedMLFeatures = []string{
	"native_is_connect_refused",
	"native_latency_ms",
	"remaining_budget_ratio",
	"snapshot_age_s",
	"native_fail_streak",
	"fb_recent_fail_rate",
	"fb_consec_fail_streak",
}

type MLModel struct {
	SchemaVersion string    `json:"schema_version"`
	AlphaEWMA     float64   `json:"alpha_ewma"`
	Threshold     float64   `json:"threshold"`
	FeatureOrder  []string  `json:"feature_order"`
	RawWeights    []float64 `json:"raw_weights"`
	RawBias       float64   `json:"raw_bias"`
}

func LoadMLModel(path string) (*MLModel, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read model %q: %w", path, err)
	}
	var m MLModel
	if err := json.Unmarshal(raw, &m); err != nil {
		return nil, fmt.Errorf("parse model %q: %w", path, err)
	}
	if len(m.FeatureOrder) != len(expectedMLFeatures) || len(m.RawWeights) != len(expectedMLFeatures) {
		return nil, fmt.Errorf("invalid model feature dimensions: order=%d weights=%d", len(m.FeatureOrder), len(m.RawWeights))
	}
	for i, want := range expectedMLFeatures {
		if m.FeatureOrder[i] != want {
			return nil, fmt.Errorf("feature_order[%d] mismatch: got %q want %q", i, m.FeatureOrder[i], want)
		}
	}
	if m.AlphaEWMA <= 0 || m.AlphaEWMA > 1 {
		return nil, fmt.Errorf("invalid alpha_ewma %v", m.AlphaEWMA)
	}
	if m.Threshold <= 0 || m.Threshold >= 1 {
		return nil, fmt.Errorf("invalid threshold %v", m.Threshold)
	}
	return &m, nil
}

func (m *MLModel) Predict(x [7]float64) (prob float64, logit float64) {
	z := m.RawBias
	for i := 0; i < len(x); i++ {
		z += m.RawWeights[i] * x[i]
	}
	clipped := z
	if clipped < -500 {
		clipped = -500
	} else if clipped > 500 {
		clipped = 500
	}
	return 1.0 / (1.0 + math.Exp(-clipped)), z
}

type MLGate struct {
	cfg          config.Config
	pool         *x509.CertPool
	store        *snapshot.Store
	model        *MLModel
	threshold    float64
	nativeClient *http.Client
	nativeLabel  string
	now          func() time.Time

	mu                sync.Mutex
	directClients     map[string]*http.Client
	consecNativeFails int
	fbEWMA            float64
	consecFBFails     int
	lastProbeAt       time.Time
}

func NewMLGate(cfg config.Config, pool *x509.CertPool, store *snapshot.Store, model *MLModel, nativeDialOverride string) *MLGate {
	threshold := model.Threshold
	if cfg.MLThreshold >= 0 {
		threshold = cfg.MLThreshold
	}
	return &MLGate{
		cfg:           cfg,
		pool:          pool,
		store:         store,
		model:         model,
		threshold:     threshold,
		nativeClient:  tlsutil.NewHTTPClient(pool, cfg.ExpectedHost, nativeDialOverride, cfg.DisableKeepAlives),
		nativeLabel:   nativeDialLabel(cfg, nativeDialOverride),
		now:           func() time.Time { return time.Now().UTC() },
		directClients: make(map[string]*http.Client),
	}
}

func (g *MLGate) clientForDirect(addr string) *http.Client {
	g.mu.Lock()
	defer g.mu.Unlock()
	if cl, ok := g.directClients[addr]; ok {
		return cl
	}
	cl := tlsutil.NewHTTPClient(g.pool, g.cfg.ExpectedHost, addr, g.cfg.DisableKeepAlives)
	g.directClients[addr] = cl
	return cl
}

func clamp01(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 1 {
		return 1
	}
	return v
}

func (g *MLGate) Execute(parentCtx context.Context, seq int) logger.RequestRecord {
	started := g.now()
	ctx, cancel := context.WithTimeout(parentCtx, g.cfg.Deadline)
	defer cancel()

	if g.store != nil {
		_ = g.store.Refresh()
	}

	attempts := make([]logger.AttemptRecord, 0, 1+g.cfg.MaxFallbackAttempts)
	nativeAttempt, fields := DoAttempt(ctx, g.nativeClient, g.cfg.TargetURL, "native", g.nativeLabel, 1)
	attempts = append(attempts, nativeAttempt)

	rec := logger.RequestRecord{
		RunID:        g.cfg.RunID,
		Seq:          seq,
		Policy:       config.PolicyMLGate,
		Method:       g.cfg.Method,
		TargetURL:    g.cfg.TargetURL,
		ExpectedHost: g.cfg.ExpectedHost,
		StartedUTC:   started.Format("2006-01-02T15:04:05.000Z"),
		DeadlineMS:   g.cfg.Deadline.Milliseconds(),
		PathUsed:     "none",
	}

	if nativeAttempt.OK {
		g.mu.Lock()
		g.consecNativeFails = 0
		g.consecFBFails = 0
		g.fbEWMA = 0
		g.lastProbeAt = time.Time{}
		g.mu.Unlock()

		finished := g.now()
		rec.FinishedUTC = finished.Format("2006-01-02T15:04:05.000Z")
		rec.LatencyMS = float64(finished.Sub(started).Microseconds()) / 1000.0
		rec.Success = true
		rec.PathUsed = "native"
		rec.AttemptCount = len(attempts)
		rec.HTTPStatus = nativeAttempt.HTTPStatus
		rec.TLSVerified = nativeAttempt.TLSVerified
		rec.TLSVersion = nativeAttempt.TLSVersion
		rec.ServedCluster = fields["cluster"]
		rec.ServedPod = fields["pod"]
		rec.ServedPodIP = fields["pod_ip"]
		rec.Attempts = attempts
		return rec
	}

	g.mu.Lock()
	g.consecNativeFails++
	nativeStreak := g.consecNativeFails
	if nativeStreak > 50 {
		nativeStreak = 50
	}
	fbEWMA := g.fbEWMA
	fbStreak := g.consecFBFails
	if fbStreak > 10 {
		fbStreak = 10
	}
	lastProbe := g.lastProbeAt
	g.mu.Unlock()

	lastAttempt := nativeAttempt
	if dl, ok := ctx.Deadline(); ctx.Err() != nil || (ok && time.Until(dl) < minFallbackBudget) {
		rec.FallbackSkipReason = "deadline_exhausted"
	} else if !isFallbackEligible(nativeAttempt.ErrorClass, nativeAttempt.HTTPStatus) {
		rec.FallbackSkipReason = "native_error_not_fallback_eligible"
	} else if g.store == nil {
		rec.FallbackSkipReason = "snapshot_cold_start"
	} else {
		sel := g.store.SelectCandidates(g.cfg.MaxFallbackAttempts)
		rec.SnapshotFrozen = sel.Frozen
		rec.SnapshotAgeMS = sel.Age.Milliseconds()

		if sel.SkipReason != "" {
			rec.FallbackSkipReason = sel.SkipReason
		} else {
			deadlineMS := float64(g.cfg.Deadline.Milliseconds())
			if deadlineMS <= 0 {
				deadlineMS = 1000
			}
			isRefused := 0.0
			if nativeAttempt.ErrorClass == "connect_refused" {
				isRefused = 1.0
			}
			features := [7]float64{
				isRefused,
				nativeAttempt.LatencyMS,
				clamp01((deadlineMS - nativeAttempt.LatencyMS) / deadlineMS),
				float64(sel.Age.Milliseconds()) / 1000.0,
				float64(nativeStreak),
				fbEWMA,
				float64(fbStreak),
			}

			t0 := time.Now()
			prob, logit := g.model.Predict(features)
			rec.GateLatencyUS = time.Since(t0).Microseconds()
			rec.MLProb = &prob
			rec.MLLogit = &logit

			allowFallback := prob >= g.threshold
			if allowFallback {
				rec.GateDecision = "allow"
			} else {
				now := g.now()
				if lastProbe.IsZero() {
					g.mu.Lock()
					if g.lastProbeAt.IsZero() {
						g.lastProbeAt = now
					}
					lastProbe = g.lastProbeAt
					g.mu.Unlock()
				}
				if now.Sub(lastProbe) >= g.cfg.GateCooldown {
					allowFallback = true
					rec.GateDecision = "half_open_probe"
				} else {
					rec.GateDecision = "skip"
					rec.FallbackSkipReason = "ml_gate_skip"
				}
			}

			if allowFallback {
				fbSucceeded := false
				fbAttempted := false
				for idx, addr := range sel.Endpoints {
					if dl, ok := ctx.Deadline(); ctx.Err() != nil || (ok && time.Until(dl) < minFallbackBudget) {
						rec.FallbackSkipReason = "deadline_exhausted"
						break
					}
					fbAttempted = true
					rec.FallbackUsed = true
					fbAttempt, fbFields := DoAttempt(ctx, g.clientForDirect(addr), g.cfg.TargetURL, "fallback", addr, idx+2)
					attempts = append(attempts, fbAttempt)
					lastAttempt = fbAttempt

					if fbAttempt.OK {
						fbSucceeded = true
						g.mu.Lock()
						if rec.GateDecision == "half_open_probe" {
							g.fbEWMA = 0
						} else {
							g.fbEWMA = (1.0 - g.model.AlphaEWMA) * g.fbEWMA
						}
						g.consecFBFails = 0
						g.lastProbeAt = time.Time{}
						g.mu.Unlock()

						finished := g.now()
						rec.FinishedUTC = finished.Format("2006-01-02T15:04:05.000Z")
						rec.LatencyMS = float64(finished.Sub(started).Microseconds()) / 1000.0
						rec.Success = true
						rec.PathUsed = "fallback"
						rec.AttemptCount = len(attempts)
						rec.HTTPStatus = fbAttempt.HTTPStatus
						rec.TLSVerified = fbAttempt.TLSVerified
						rec.TLSVersion = fbAttempt.TLSVersion
						rec.ServedCluster = fbFields["cluster"]
						rec.ServedPod = fbFields["pod"]
						rec.ServedPodIP = fbFields["pod_ip"]
						rec.Attempts = attempts
						return rec
					}

					g.store.Quarantine(addr)
				}

				if fbAttempted && !fbSucceeded {
					g.mu.Lock()
					g.fbEWMA = g.model.AlphaEWMA*1.0 + (1.0-g.model.AlphaEWMA)*g.fbEWMA
					g.consecFBFails++
					g.lastProbeAt = g.now()
					g.mu.Unlock()
				}
			}
		}
	}

	finished := g.now()
	rec.FinishedUTC = finished.Format("2006-01-02T15:04:05.000Z")
	rec.LatencyMS = float64(finished.Sub(started).Microseconds()) / 1000.0
	rec.Success = false
	rec.AttemptCount = len(attempts)
	rec.HTTPStatus = lastAttempt.HTTPStatus
	rec.TLSVerified = lastAttempt.TLSVerified
	rec.TLSVersion = lastAttempt.TLSVersion
	rec.ErrorClass = lastAttempt.ErrorClass
	rec.ErrorDetail = lastAttempt.ErrorDetail
	rec.Attempts = attempts
	return rec
}
