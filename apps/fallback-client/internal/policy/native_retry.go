package policy

import (
	"context"
	"crypto/x509"
	"net/http"
	"time"

	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/config"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/logger"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/tlsutil"
)

// NativeRetry retries the native Global Service VIP within the shared deadline without direct pod fallback.
type NativeRetry struct {
	cfg          config.Config
	nativeClient *http.Client
	dialLabel    string
}

func NewNativeRetry(cfg config.Config, pool *x509.CertPool, dialOverride string) *NativeRetry {
	label := nativeDialLabel(cfg, dialOverride)
	return &NativeRetry{
		cfg:          cfg,
		nativeClient: tlsutil.NewHTTPClient(pool, cfg.ExpectedHost, dialOverride, cfg.DisableKeepAlives),
		dialLabel:    label,
	}
}

func (n *NativeRetry) Execute(parentCtx context.Context, seq int) logger.RequestRecord {
	started := time.Now().UTC()
	ctx, cancel := context.WithTimeout(parentCtx, n.cfg.Deadline)
	defer cancel()

	maxAttempts := n.cfg.MaxNativeRetries
	if maxAttempts < 1 {
		maxAttempts = 1
	}

	attempts := make([]logger.AttemptRecord, 0, maxAttempts)
	var lastAttempt logger.AttemptRecord
	var successFields map[string]string

	for attemptNum := 1; attemptNum <= maxAttempts; attemptNum++ {
		if attemptNum > 1 {
			if dl, ok := ctx.Deadline(); ctx.Err() != nil || (ok && time.Until(dl) < minFallbackBudget) {
				break
			}
		}

		att, fields := doAttemptLimited(ctx, n.cfg.AttemptTimeout, n.nativeClient, n.cfg.TargetURL, "native", n.dialLabel, attemptNum)
		attempts = append(attempts, att)
		lastAttempt = att

		if att.OK {
			successFields = fields
			break
		}
		// Never retry TLS identity/CA errors or 4xx responses.
		if !isFallbackEligible(att.ErrorClass, att.HTTPStatus) {
			break
		}
		if attemptNum < maxAttempts && n.cfg.RetryBackoff > 0 {
			timer := time.NewTimer(n.cfg.RetryBackoff)
			select {
			case <-ctx.Done():
				timer.Stop()
			case <-timer.C:
			}
		}
	}

	finished := time.Now().UTC()
	rec := logger.RequestRecord{
		RunID:        n.cfg.RunID,
		Seq:          seq,
		Policy:       config.PolicyNativeRetry,
		Method:       n.cfg.Method,
		TargetURL:    n.cfg.TargetURL,
		ExpectedHost: n.cfg.ExpectedHost,
		StartedUTC:   started.Format("2006-01-02T15:04:05.000Z"),
		FinishedUTC:  finished.Format("2006-01-02T15:04:05.000Z"),
		LatencyMS:    float64(finished.Sub(started).Microseconds()) / 1000.0,
		DeadlineMS:   n.cfg.Deadline.Milliseconds(),
		Success:      lastAttempt.OK,
		PathUsed:     "none",
		FallbackUsed: false,
		AttemptCount: len(attempts),
		HTTPStatus:   lastAttempt.HTTPStatus,
		TLSVerified:  lastAttempt.TLSVerified,
		TLSVersion:   lastAttempt.TLSVersion,
		ErrorClass:   lastAttempt.ErrorClass,
		ErrorDetail:  lastAttempt.ErrorDetail,
		Attempts:     attempts,
	}

	if lastAttempt.OK {
		rec.PathUsed = "native"
		rec.ServedCluster = successFields["cluster"]
		rec.ServedPod = successFields["pod"]
		rec.ServedPodIP = successFields["pod_ip"]
	}
	return rec
}
