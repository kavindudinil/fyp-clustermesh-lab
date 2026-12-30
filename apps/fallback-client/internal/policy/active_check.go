package policy

import (
	"context"
	"crypto/x509"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/config"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/logger"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/snapshot"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/tlsutil"
)

// ActiveCheck runs periodic CA-verified probes against the native VIP and snapshot endpoints
// to pre-quarantine dead/mismatched pods, bypass a known-dead VIP, and auto-return to native on recovery.
type ActiveCheck struct {
	cfg           config.Config
	pool          *x509.CertPool
	store         *snapshot.Store
	nativeClient  *http.Client
	nativeLabel   string
	nativeHealthy atomic.Bool
	directProbes  atomic.Int64

	mu            sync.Mutex
	directClients map[string]*http.Client

	probeCancel context.CancelFunc
	probeWG     sync.WaitGroup
}

func NewActiveCheck(cfg config.Config, pool *x509.CertPool, store *snapshot.Store, nativeDialOverride string) *ActiveCheck {
	label := nativeDialLabel(cfg, nativeDialOverride)
	ac := &ActiveCheck{
		cfg:           cfg,
		pool:          pool,
		store:         store,
		nativeClient:  tlsutil.NewHTTPClient(pool, cfg.ExpectedHost, nativeDialOverride, cfg.DisableKeepAlives),
		nativeLabel:   label,
		directClients: make(map[string]*http.Client),
	}
	ac.nativeHealthy.Store(true)
	return ac
}

func (a *ActiveCheck) clientForDirect(addr string) *http.Client {
	a.mu.Lock()
	defer a.mu.Unlock()
	if cl, ok := a.directClients[addr]; ok {
		return cl
	}
	cl := tlsutil.NewHTTPClient(a.pool, a.cfg.ExpectedHost, addr, a.cfg.DisableKeepAlives)
	a.directClients[addr] = cl
	return cl
}

func (a *ActiveCheck) Start(parentCtx context.Context) {
	ctx, cancel := context.WithCancel(parentCtx)
	a.probeCancel = cancel
	a.probeWG.Add(1)
	go func() {
		defer a.probeWG.Done()
		ticker := time.NewTicker(a.cfg.ProbeInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				a.ProbeOnce(ctx)
			}
		}
	}()
}

func (a *ActiveCheck) DirectProbeCount() int64 {
	return a.directProbes.Load()
}

func (a *ActiveCheck) Close() {
	if a.probeCancel != nil {
		a.probeCancel()
	}
	a.probeWG.Wait()
}

// ProbeOnce runs one bounded active health check pass against native VIP and snapshot endpoints.
func (a *ActiveCheck) ProbeOnce(parentCtx context.Context) {
	if a.store != nil {
		_ = a.store.Refresh()
	}

	probeTimeout := a.cfg.ProbeTimeout
	if probeTimeout <= 0 {
		probeTimeout = 500 * time.Millisecond
	}

	// 1. Check native Global Service VIP health.
	nCtx, nCancel := context.WithTimeout(parentCtx, probeTimeout)
	nAtt, _ := DoAttempt(nCtx, a.nativeClient, a.cfg.TargetURL, "probe-native", a.nativeLabel, 1)
	nCancel()
	a.nativeHealthy.Store(nAtt.OK)

	if a.store == nil {
		return
	}
	endpoints := a.store.SelectProbeTargets(a.cfg.ProbeMaxEndpoints)
	if len(endpoints) == 0 {
		return
	}

	// 2. Check direct snapshot endpoints with bounded concurrency.
	conc := a.cfg.ProbeConcurrency
	if conc < 1 {
		conc = 4
	}
	sem := make(chan struct{}, conc)
	var wg sync.WaitGroup
	for _, ep := range endpoints {
		if parentCtx.Err() != nil {
			break
		}
		wg.Add(1)
		sem <- struct{}{}
		go func(addr string) {
			defer wg.Done()
			defer func() { <-sem }()
			eCtx, eCancel := context.WithTimeout(parentCtx, probeTimeout)
			a.directProbes.Add(1)
			att, _ := DoAttempt(eCtx, a.clientForDirect(addr), a.cfg.TargetURL, "probe-direct", addr, 1)
			eCancel()
			if att.OK {
				a.store.MarkHealthy(addr)
			} else {
				a.store.Quarantine(addr)
			}
		}(ep)
	}
	wg.Wait()
}

func (a *ActiveCheck) Execute(parentCtx context.Context, seq int) logger.RequestRecord {
	started := time.Now().UTC()
	ctx, cancel := context.WithTimeout(parentCtx, a.cfg.Deadline)
	defer cancel()

	if a.store != nil {
		_ = a.store.Refresh()
	}

	attempts := make([]logger.AttemptRecord, 0, 1+a.cfg.MaxFallbackAttempts)
	rec := logger.RequestRecord{
		RunID:        a.cfg.RunID,
		Seq:          seq,
		Policy:       config.PolicyActiveCheck,
		Method:       a.cfg.Method,
		TargetURL:    a.cfg.TargetURL,
		ExpectedHost: a.cfg.ExpectedHost,
		StartedUTC:   started.Format("2006-01-02T15:04:05.000Z"),
		DeadlineMS:   a.cfg.Deadline.Milliseconds(),
		PathUsed:     "none",
	}

	var lastAttempt logger.AttemptRecord
	triedNative := false

	// When native is believed healthy, use native VIP first.
	if a.nativeHealthy.Load() {
		triedNative = true
		nAtt, fields := DoAttempt(ctx, a.nativeClient, a.cfg.TargetURL, "native", a.nativeLabel, 1)
		attempts = append(attempts, nAtt)
		lastAttempt = nAtt

		if nAtt.OK {
			return a.finishSuccess(rec, started, "native", nAtt, fields, attempts)
		}
		if !isFallbackEligible(nAtt.ErrorClass, nAtt.HTTPStatus) {
			rec.FallbackSkipReason = "native_error_not_fallback_eligible"
			return a.finishFailure(rec, started, lastAttempt, attempts)
		}
		a.nativeHealthy.Store(false)
	}

	// Native is known down (from active probe or just failed): use actively verified snapshot endpoints.
	if dl, ok := ctx.Deadline(); ctx.Err() != nil || (ok && time.Until(dl) < minFallbackBudget) {
		rec.FallbackSkipReason = "deadline_exhausted"
		return a.finishFailure(rec, started, lastAttempt, attempts)
	}

	if a.store == nil {
		rec.FallbackSkipReason = "snapshot_cold_start"
	} else {
		sel := a.store.SelectCandidatesPreferHealthy(a.cfg.MaxFallbackAttempts)
		rec.SnapshotFrozen = sel.Frozen
		rec.SnapshotAgeMS = sel.Age.Milliseconds()

		if sel.SkipReason != "" {
			rec.FallbackSkipReason = sel.SkipReason
		} else {
			for _, addr := range sel.Endpoints {
				if dl, ok := ctx.Deadline(); ctx.Err() != nil || (ok && time.Until(dl) < minFallbackBudget) {
					rec.FallbackSkipReason = "deadline_exhausted"
					break
				}
				rec.FallbackUsed = true
				attNum := len(attempts) + 1
				fbAtt, fbFields := DoAttempt(ctx, a.clientForDirect(addr), a.cfg.TargetURL, "fallback", addr, attNum)
				attempts = append(attempts, fbAtt)
				lastAttempt = fbAtt

				if fbAtt.OK {
					a.store.MarkHealthy(addr)
					return a.finishSuccess(rec, started, "fallback", fbAtt, fbFields, attempts)
				}
				a.store.Quarantine(addr)
			}
		}
	}

	// If native was skipped due to active-check state and fallback could not run, still try native once
	// so every logical request records a concrete attempt and detects immediate recovery.
	if !triedNative && len(attempts) == 0 {
		nAtt, fields := DoAttempt(ctx, a.nativeClient, a.cfg.TargetURL, "native", a.nativeLabel, 1)
		attempts = append(attempts, nAtt)
		lastAttempt = nAtt
		if nAtt.OK {
			a.nativeHealthy.Store(true)
			return a.finishSuccess(rec, started, "native", nAtt, fields, attempts)
		}
	}

	return a.finishFailure(rec, started, lastAttempt, attempts)
}

func (a *ActiveCheck) finishSuccess(
	rec logger.RequestRecord,
	started time.Time,
	pathUsed string,
	att logger.AttemptRecord,
	fields map[string]string,
	attempts []logger.AttemptRecord,
) logger.RequestRecord {
	finished := time.Now().UTC()
	rec.FinishedUTC = finished.Format("2006-01-02T15:04:05.000Z")
	rec.LatencyMS = float64(finished.Sub(started).Microseconds()) / 1000.0
	rec.Success = true
	rec.PathUsed = pathUsed
	rec.AttemptCount = len(attempts)
	rec.HTTPStatus = att.HTTPStatus
	rec.TLSVerified = att.TLSVerified
	rec.TLSVersion = att.TLSVersion
	rec.ServedCluster = fields["cluster"]
	rec.ServedPod = fields["pod"]
	rec.ServedPodIP = fields["pod_ip"]
	rec.Attempts = attempts
	return rec
}

func (a *ActiveCheck) finishFailure(
	rec logger.RequestRecord,
	started time.Time,
	lastAttempt logger.AttemptRecord,
	attempts []logger.AttemptRecord,
) logger.RequestRecord {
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
