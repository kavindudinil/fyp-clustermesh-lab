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

const minFallbackBudget = 15 * time.Millisecond

// CachedRetry tries the native Global Service VIP first and, on eligible transport/5xx failures,
// falls back to non-quarantined direct pod IPs from the frozen snapshot within the same shared deadline.
type CachedRetry struct {
	cfg          config.Config
	pool         *x509.CertPool
	store        *snapshot.Store
	nativeClient *http.Client
	nativeLabel  string

	mu            sync.Mutex
	directClients map[string]*http.Client
}

func NewCachedRetry(cfg config.Config, pool *x509.CertPool, store *snapshot.Store, nativeDialOverride string) *CachedRetry {
	label := nativeDialLabel(cfg, nativeDialOverride)
	return &CachedRetry{
		cfg:           cfg,
		pool:          pool,
		store:         store,
		nativeClient:  tlsutil.NewHTTPClient(pool, cfg.ExpectedHost, nativeDialOverride, cfg.DisableKeepAlives),
		nativeLabel:   label,
		directClients: make(map[string]*http.Client),
	}
}

func (c *CachedRetry) clientForDirect(addr string) *http.Client {
	c.mu.Lock()
	defer c.mu.Unlock()
	if cl, ok := c.directClients[addr]; ok {
		return cl
	}
	cl := tlsutil.NewHTTPClient(c.pool, c.cfg.ExpectedHost, addr, c.cfg.DisableKeepAlives)
	c.directClients[addr] = cl
	return cl
}

// Fail closed on TLS identity/CA errors or expired deadlines; only transport/5xx native failures trigger fallback.
func isFallbackEligible(errClass string, httpStatus int) bool {
	switch errClass {
	case "connect_refused", "connect_timeout", "network_unreachable", "transport_error", "attempt_timeout":
		return true
	case "http_status_error":
		return httpStatus >= 500
	default:
		return false
	}
}

func (c *CachedRetry) Execute(parentCtx context.Context, seq int) logger.RequestRecord {
	started := time.Now().UTC()
	ctx, cancel := context.WithTimeout(parentCtx, c.cfg.Deadline)
	defer cancel()

	// Refresh read-only snapshot before request (preserves frozen snapshot if discovery dropped to 0).
	if c.store != nil {
		_ = c.store.Refresh()
	}

	attempts := make([]logger.AttemptRecord, 0, 1+c.cfg.MaxFallbackAttempts)

	// Attempt 1: Native Global Service VIP path.
	nativeAttempt, fields := doAttemptLimited(ctx, c.cfg.AttemptTimeout, c.nativeClient, c.cfg.TargetURL, "native", c.nativeLabel, 1)
	attempts = append(attempts, nativeAttempt)

	rec := logger.RequestRecord{
		RunID:        c.cfg.RunID,
		Seq:          seq,
		Policy:       config.PolicyCachedRetry,
		Method:       c.cfg.Method,
		TargetURL:    c.cfg.TargetURL,
		ExpectedHost: c.cfg.ExpectedHost,
		StartedUTC:   started.Format("2006-01-02T15:04:05.000Z"),
		DeadlineMS:   c.cfg.Deadline.Milliseconds(),
		PathUsed:     "none",
	}

	if nativeAttempt.OK {
		finished := time.Now().UTC()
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

	// Native failed: check eligibility and remaining shared deadline.
	lastAttempt := nativeAttempt
	if dl, ok := ctx.Deadline(); ctx.Err() != nil || (ok && time.Until(dl) < minFallbackBudget) {
		rec.FallbackSkipReason = "deadline_exhausted"
	} else if !isFallbackEligible(nativeAttempt.ErrorClass, nativeAttempt.HTTPStatus) {
		rec.FallbackSkipReason = "native_error_not_fallback_eligible"
	} else if c.store == nil {
		rec.FallbackSkipReason = "snapshot_cold_start"
	} else {
		sel := c.store.SelectCandidates(c.cfg.MaxFallbackAttempts)
		rec.SnapshotFrozen = sel.Frozen
		rec.SnapshotAgeMS = sel.Age.Milliseconds()

		if sel.SkipReason != "" {
			rec.FallbackSkipReason = sel.SkipReason
		} else {
			for idx, addr := range sel.Endpoints {
				if dl, ok := ctx.Deadline(); ctx.Err() != nil || (ok && time.Until(dl) < minFallbackBudget) {
					rec.FallbackSkipReason = "deadline_exhausted"
					break
				}
				rec.FallbackUsed = true
				fbAttempt, fbFields := doAttemptLimited(ctx, c.cfg.AttemptTimeout, c.clientForDirect(addr), c.cfg.TargetURL, "fallback", addr, idx+2)
				attempts = append(attempts, fbAttempt)
				lastAttempt = fbAttempt

				if fbAttempt.OK {
					finished := time.Now().UTC()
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

				// Quarantine failed, dead, or TLS-mismatched direct endpoint immediately.
				c.store.Quarantine(addr)
			}
		}
	}

	finished := time.Now().UTC()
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
