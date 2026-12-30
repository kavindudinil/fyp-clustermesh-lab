package policy

import (
	"context"
	"crypto/x509"
	"net/http"
	"sync"
	"time"

	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/config"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/logger"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/snapshot"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/tlsutil"
)

type CircuitBreaker struct {
	cfg          config.Config
	pool         *x509.CertPool
	store        *snapshot.Store
	nativeClient *http.Client
	nativeLabel  string
	now          func() time.Time

	mu            sync.Mutex
	directClients map[string]*http.Client
	consecFBFails int
	lastProbeAt   time.Time
}

func NewCircuitBreaker(cfg config.Config, pool *x509.CertPool, store *snapshot.Store, nativeDialOverride string) *CircuitBreaker {
	return &CircuitBreaker{
		cfg:           cfg,
		pool:          pool,
		store:         store,
		nativeClient:  tlsutil.NewHTTPClient(pool, cfg.ExpectedHost, nativeDialOverride, cfg.DisableKeepAlives),
		nativeLabel:   nativeDialLabel(cfg, nativeDialOverride),
		now:           func() time.Time { return time.Now().UTC() },
		directClients: make(map[string]*http.Client),
	}
}

func (cb *CircuitBreaker) clientForDirect(addr string) *http.Client {
	cb.mu.Lock()
	defer cb.mu.Unlock()
	if cl, ok := cb.directClients[addr]; ok {
		return cl
	}
	cl := tlsutil.NewHTTPClient(cb.pool, cb.cfg.ExpectedHost, addr, cb.cfg.DisableKeepAlives)
	cb.directClients[addr] = cl
	return cl
}

func (cb *CircuitBreaker) Execute(parentCtx context.Context, seq int) logger.RequestRecord {
	started := cb.now()
	ctx, cancel := context.WithTimeout(parentCtx, cb.cfg.Deadline)
	defer cancel()

	if cb.store != nil {
		_ = cb.store.Refresh()
	}

	attempts := make([]logger.AttemptRecord, 0, 1+cb.cfg.MaxFallbackAttempts)
	nativeAttempt, fields := DoAttempt(ctx, cb.nativeClient, cb.cfg.TargetURL, "native", cb.nativeLabel, 1)
	attempts = append(attempts, nativeAttempt)

	rec := logger.RequestRecord{
		RunID:        cb.cfg.RunID,
		Seq:          seq,
		Policy:       config.PolicyCircuitBreaker,
		Method:       cb.cfg.Method,
		TargetURL:    cb.cfg.TargetURL,
		ExpectedHost: cb.cfg.ExpectedHost,
		StartedUTC:   started.Format("2006-01-02T15:04:05.000Z"),
		DeadlineMS:   cb.cfg.Deadline.Milliseconds(),
		PathUsed:     "none",
	}

	if nativeAttempt.OK {
		cb.mu.Lock()
		cb.consecFBFails = 0
		cb.lastProbeAt = time.Time{}
		cb.mu.Unlock()

		finished := cb.now()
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

	lastAttempt := nativeAttempt
	if dl, ok := ctx.Deadline(); ctx.Err() != nil || (ok && time.Until(dl) < minFallbackBudget) {
		rec.FallbackSkipReason = "deadline_exhausted"
	} else if !isFallbackEligible(nativeAttempt.ErrorClass, nativeAttempt.HTTPStatus) {
		rec.FallbackSkipReason = "native_error_not_fallback_eligible"
	} else if cb.store == nil {
		rec.FallbackSkipReason = "snapshot_cold_start"
	} else {
		sel := cb.store.SelectCandidates(cb.cfg.MaxFallbackAttempts)
		rec.SnapshotFrozen = sel.Frozen
		rec.SnapshotAgeMS = sel.Age.Milliseconds()

		if sel.SkipReason != "" {
			rec.FallbackSkipReason = sel.SkipReason
		} else {
			cb.mu.Lock()
			fails := cb.consecFBFails
			lastProbe := cb.lastProbeAt
			cb.mu.Unlock()

			allowFallback := fails < cb.cfg.CBFailThreshold
			if allowFallback {
				rec.GateDecision = "allow"
			} else {
				now := cb.now()
				if lastProbe.IsZero() {
					cb.mu.Lock()
					if cb.lastProbeAt.IsZero() {
						cb.lastProbeAt = now
					}
					lastProbe = cb.lastProbeAt
					cb.mu.Unlock()
				}
				if now.Sub(lastProbe) >= cb.cfg.GateCooldown {
					allowFallback = true
					rec.GateDecision = "half_open_probe"
				} else {
					rec.GateDecision = "skip"
					rec.FallbackSkipReason = "cb_open_skip"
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
					fbAttempt, fbFields := DoAttempt(ctx, cb.clientForDirect(addr), cb.cfg.TargetURL, "fallback", addr, idx+2)
					attempts = append(attempts, fbAttempt)
					lastAttempt = fbAttempt

					if fbAttempt.OK {
						fbSucceeded = true
						cb.mu.Lock()
						cb.consecFBFails = 0
						cb.lastProbeAt = time.Time{}
						cb.mu.Unlock()

						finished := cb.now()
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

					cb.store.Quarantine(addr)
				}

				if fbAttempted && !fbSucceeded {
					cb.mu.Lock()
					cb.consecFBFails++
					cb.lastProbeAt = cb.now()
					cb.mu.Unlock()
				}
			}
		}
	}

	finished := cb.now()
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
