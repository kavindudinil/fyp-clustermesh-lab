package policy

import (
	"context"
	"crypto/x509"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/config"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/logger"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/tlsutil"
)

type Runner interface {
	Execute(parentCtx context.Context, seq int) logger.RequestRecord
}

func parseEchoBody(body string) map[string]string {
	out := make(map[string]string)
	for _, tok := range strings.Fields(body) {
		k, v, ok := strings.Cut(tok, "=")
		if ok {
			out[k] = v
		}
	}
	return out
}

// DoAttempt executes a single strict-TLS HTTP GET request bound to ctx.
func DoAttempt(
	ctx context.Context,
	client *http.Client,
	targetURL string,
	pathLabel string,
	dialTarget string,
	attemptNum int,
) (logger.AttemptRecord, map[string]string) {
	started := time.Now().UTC()
	rec := logger.AttemptRecord{
		Attempt:    attemptNum,
		Path:       pathLabel,
		DialTarget: dialTarget,
		StartedUTC: started.Format("2006-01-02T15:04:05.000Z"),
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, targetURL, nil)
	if err != nil {
		rec.LatencyMS = float64(time.Since(started).Microseconds()) / 1000.0
		rec.ErrorClass = "request_build_error"
		rec.ErrorDetail = err.Error()
		return rec, nil
	}

	resp, err := client.Do(req)
	if err != nil {
		rec.LatencyMS = float64(time.Since(started).Microseconds()) / 1000.0
		rec.ErrorClass = tlsutil.ClassifyError(err)
		rec.ErrorDetail = err.Error()
		return rec, nil
	}
	defer resp.Body.Close()

	rawBody, readErr := io.ReadAll(io.LimitReader(resp.Body, 4096))
	rec.LatencyMS = float64(time.Since(started).Microseconds()) / 1000.0
	rec.HTTPStatus = resp.StatusCode

	if resp.TLS != nil {
		rec.TLSVersion = tlsutil.TLSVersionName(resp.TLS.Version)
		if len(resp.TLS.PeerCertificates) > 0 {
			rec.PeerCN = resp.TLS.PeerCertificates[0].Subject.CommonName
		}
		rec.TLSVerified = len(resp.TLS.VerifiedChains) > 0
	}

	if readErr != nil {
		rec.ErrorClass = tlsutil.ClassifyError(readErr)
		rec.ErrorDetail = readErr.Error()
		return rec, nil
	}
	if !rec.TLSVerified {
		rec.ErrorClass = "tls_unverified"
		rec.ErrorDetail = "TLS connection lacked verified certificate chain"
		return rec, nil
	}
	if resp.StatusCode != http.StatusOK {
		rec.ErrorClass = "http_status_error"
		rec.ErrorDetail = fmt.Sprintf("unexpected HTTP status %d", resp.StatusCode)
		return rec, nil
	}

	rec.OK = true
	return rec, parseEchoBody(string(rawBody))
}

// doAttemptLimited executes DoAttempt with an optional per-attempt timeout inside parent.
// When limit <= 0, behavior is identical to DoAttempt.
// When the per-attempt limit expires while parent still has budget, ErrorClass becomes "attempt_timeout".
func doAttemptLimited(
	parent context.Context,
	limit time.Duration,
	client *http.Client,
	targetURL string,
	pathLabel string,
	dialTarget string,
	attemptNum int,
) (logger.AttemptRecord, map[string]string) {
	if limit <= 0 {
		return DoAttempt(parent, client, targetURL, pathLabel, dialTarget, attemptNum)
	}
	ctx, cancel := context.WithTimeout(parent, limit)
	defer cancel()
	att, fields := DoAttempt(ctx, client, targetURL, pathLabel, dialTarget, attemptNum)
	if att.ErrorClass == "deadline_exceeded" && parent.Err() == nil {
		att.ErrorClass = "attempt_timeout"
	}
	return att, fields
}

// NativeSingle sends exactly one request to the native Global Service VIP within the shared deadline.
type NativeSingle struct {
	cfg          config.Config
	nativeClient *http.Client
	dialLabel    string
}

func nativeDialLabel(cfg config.Config, dialOverride string) string {
	if dialOverride != "" {
		return dialOverride
	}
	if u, err := url.Parse(cfg.TargetURL); err == nil && u.Host != "" {
		return u.Host
	}
	return cfg.ExpectedHost
}

func NewNativeSingle(cfg config.Config, pool *x509.CertPool, dialOverride string) *NativeSingle {
	label := nativeDialLabel(cfg, dialOverride)
	return &NativeSingle{
		cfg:          cfg,
		nativeClient: tlsutil.NewHTTPClient(pool, cfg.ExpectedHost, dialOverride, cfg.DisableKeepAlives),
		dialLabel:    label,
	}
}

func (n *NativeSingle) Execute(parentCtx context.Context, seq int) logger.RequestRecord {
	started := time.Now().UTC()
	ctx, cancel := context.WithTimeout(parentCtx, n.cfg.Deadline)
	defer cancel()

	attempt, fields := DoAttempt(ctx, n.nativeClient, n.cfg.TargetURL, "native", n.dialLabel, 1)
	finished := time.Now().UTC()

	rec := logger.RequestRecord{
		RunID:        n.cfg.RunID,
		Seq:          seq,
		Policy:       config.PolicyNativeSingle,
		Method:       n.cfg.Method,
		TargetURL:    n.cfg.TargetURL,
		ExpectedHost: n.cfg.ExpectedHost,
		StartedUTC:   started.Format("2006-01-02T15:04:05.000Z"),
		FinishedUTC:  finished.Format("2006-01-02T15:04:05.000Z"),
		LatencyMS:    float64(finished.Sub(started).Microseconds()) / 1000.0,
		DeadlineMS:   n.cfg.Deadline.Milliseconds(),
		Success:      attempt.OK,
		PathUsed:     "none",
		FallbackUsed: false,
		AttemptCount: 1,
		HTTPStatus:   attempt.HTTPStatus,
		TLSVerified:  attempt.TLSVerified,
		TLSVersion:   attempt.TLSVersion,
		ErrorClass:   attempt.ErrorClass,
		ErrorDetail:  attempt.ErrorDetail,
		Attempts:     []logger.AttemptRecord{attempt},
	}

	if attempt.OK {
		rec.PathUsed = "native"
		rec.ServedCluster = fields["cluster"]
		rec.ServedPod = fields["pod"]
		rec.ServedPodIP = fields["pod_ip"]
	}
	return rec
}
