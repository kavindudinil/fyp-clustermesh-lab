package policy

import (
	"context"
	"crypto/tls"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/config"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/snapshot"
)

func TestNativeRetry_RetriesTransient503WithinDeadline(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"

	var hits atomic.Int32
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if hits.Add(1) < 3 {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.WriteHeader(http.StatusOK)
		fmt.Fprintln(w, "cluster=cluster-b pod=echo-tls-retry pod_ip=10.20.1.3 tls=TLSv1.3")
	}))
	srv.TLS = &tls.Config{
		Certificates: []tls.Certificate{pki.issueLeaf(t, host)},
		MinVersion:   tls.VersionTLS13,
	}
	srv.StartTLS()
	t.Cleanup(srv.Close)

	cfg := config.Config{
		RunID:             "test-nr-ok",
		Policy:            config.PolicyNativeRetry,
		TargetURL:         "https://" + host + ":8443/",
		ExpectedHost:      host,
		CAFile:            pki.caFile,
		Method:            "GET",
		Deadline:          1 * time.Second,
		DisableKeepAlives: true,
		MaxNativeRetries:  3,
		RetryBackoff:      20 * time.Millisecond,
	}
	runner := NewNativeRetry(cfg, pki.pool, srv.Listener.Addr().String())
	rec := runner.Execute(context.Background(), 1)

	if !rec.Success || rec.PathUsed != "native" || rec.FallbackUsed || rec.AttemptCount != 3 {
		t.Fatalf("expected native success on 3rd attempt, got %+v", rec)
	}
}

func TestNativeRetry_FailsClosedOnTLSMismatchWithoutRetrying(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	wrongSrv := startEchoTLSServer(t, pki.issueLeaf(t, "echo-wrong-id.fyp-mesh.svc.cluster.local"), 0)

	cfg := config.Config{
		RunID:             "test-nr-tls",
		Policy:            config.PolicyNativeRetry,
		TargetURL:         "https://" + host + ":8443/",
		ExpectedHost:      host,
		CAFile:            pki.caFile,
		Method:            "GET",
		Deadline:          1 * time.Second,
		DisableKeepAlives: true,
		MaxNativeRetries:  3,
		RetryBackoff:      10 * time.Millisecond,
	}
	runner := NewNativeRetry(cfg, pki.pool, wrongSrv.Listener.Addr().String())
	rec := runner.Execute(context.Background(), 1)

	if rec.Success || rec.AttemptCount != 1 || rec.ErrorClass != "tls_cert_mismatch" {
		t.Fatalf("expected immediate fail-closed tls_cert_mismatch in 1 attempt, got %+v", rec)
	}
}

func TestNativeRetry_RespectsSharedDeadline(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	slowSrv := startEchoTLSServer(t, pki.issueLeaf(t, host), 300*time.Millisecond)

	cfg := config.Config{
		RunID:             "test-nr-deadline",
		Policy:            config.PolicyNativeRetry,
		TargetURL:         "https://" + host + ":8443/",
		ExpectedHost:      host,
		CAFile:            pki.caFile,
		Method:            "GET",
		Deadline:          100 * time.Millisecond,
		DisableKeepAlives: true,
		MaxNativeRetries:  3,
		RetryBackoff:      10 * time.Millisecond,
	}
	runner := NewNativeRetry(cfg, pki.pool, slowSrv.Listener.Addr().String())
	rec := runner.Execute(context.Background(), 1)

	if rec.Success || rec.AttemptCount != 1 || rec.ErrorClass != "deadline_exceeded" {
		t.Fatalf("expected deadline_exceeded in 1 attempt, got %+v", rec)
	}
}

func TestActiveCheck_ProactivelyQuarantinesBadPodsAndBypassesDeadVIP(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	deadNative := deadLocalAddr(t)
	deadPod := deadLocalAddr(t)
	wrongPod := startEchoTLSServer(t, pki.issueLeaf(t, "echo-wrong-id.fyp-mesh.svc.cluster.local"), 0)
	healthyPod := startEchoTLSServer(t, pki.issueLeaf(t, host), 0)

	snapPath := filepath.Join(t.TempDir(), "snap.json")
	writeSnapshotFile(t, snapPath, time.Now(), []string{
		deadPod,
		wrongPod.Listener.Addr().String(),
		healthyPod.Listener.Addr().String(),
	})
	store := snapshot.NewStore(snapPath, 8443, 5*time.Minute, 30*time.Second)

	cfg := config.Config{
		RunID:               "test-ac-proactive",
		Policy:              config.PolicyActiveCheck,
		TargetURL:           "https://" + host + ":8443/",
		ExpectedHost:        host,
		CAFile:              pki.caFile,
		Method:              "GET",
		Deadline:            1 * time.Second,
		DisableKeepAlives:   true,
		MaxFallbackAttempts: 3,
		ProbeInterval:       2 * time.Second,
		ProbeTimeout:        500 * time.Millisecond,
		ProbeConcurrency:    4,
	}
	ac := NewActiveCheck(cfg, pki.pool, store, deadNative)

	// Run one active health check pass before the live request arrives.
	ac.ProbeOnce(context.Background())

	// Live request should bypass dead VIP, skip deadPod & wrongPod, and hit healthyPod on Attempt 1.
	rec := ac.Execute(context.Background(), 1)
	if !rec.Success || rec.PathUsed != "fallback" || !rec.FallbackUsed || rec.AttemptCount != 1 {
		t.Fatalf("expected proactive single-attempt fallback hit, got %+v", rec)
	}
	if rec.Attempts[0].DialTarget != healthyPod.Listener.Addr().String() {
		t.Fatalf("expected direct hit to healthyPod, got %s", rec.Attempts[0].DialTarget)
	}
}

func TestActiveCheck_AutoRecoversToNativeAfterProbeSeesHealth(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	directPod := startEchoTLSServer(t, pki.issueLeaf(t, host), 0)

	var nativeUp atomic.Bool
	flakyNative := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !nativeUp.Load() {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.WriteHeader(http.StatusOK)
		fmt.Fprintln(w, "cluster=cluster-b pod=echo-tls-native pod_ip=10.20.1.8 tls=TLSv1.3")
	}))
	flakyNative.TLS = &tls.Config{
		Certificates: []tls.Certificate{pki.issueLeaf(t, host)},
		MinVersion:   tls.VersionTLS13,
	}
	flakyNative.StartTLS()
	t.Cleanup(flakyNative.Close)

	snapPath := filepath.Join(t.TempDir(), "snap.json")
	writeSnapshotFile(t, snapPath, time.Now(), []string{directPod.Listener.Addr().String()})
	store := snapshot.NewStore(snapPath, 8443, 5*time.Minute, 30*time.Second)

	cfg := config.Config{
		RunID:               "test-ac-recover",
		Policy:              config.PolicyActiveCheck,
		TargetURL:           "https://" + host + ":8443/",
		ExpectedHost:        host,
		CAFile:              pki.caFile,
		Method:              "GET",
		Deadline:            1 * time.Second,
		DisableKeepAlives:   true,
		MaxFallbackAttempts: 2,
		ProbeInterval:       2 * time.Second,
		ProbeTimeout:        500 * time.Millisecond,
		ProbeConcurrency:    2,
	}
	ac := NewActiveCheck(cfg, pki.pool, store, flakyNative.Listener.Addr().String())

	// Outage detected by probe -> traffic uses fallback directly.
	ac.ProbeOnce(context.Background())
	rec1 := ac.Execute(context.Background(), 1)
	if !rec1.Success || rec1.PathUsed != "fallback" || rec1.AttemptCount != 1 {
		t.Fatalf("outage: expected single-attempt fallback, got %+v", rec1)
	}

	// Native recovers -> next probe flips nativeHealthy back to true -> traffic returns to native.
	nativeUp.Store(true)
	ac.ProbeOnce(context.Background())
	rec2 := ac.Execute(context.Background(), 2)
	if !rec2.Success || rec2.PathUsed != "native" || rec2.FallbackUsed || rec2.AttemptCount != 1 {
		t.Fatalf("recovery: expected automatic return to native, got %+v", rec2)
	}
}

func TestActiveCheck_RefusesExpiredSnapshotEvenWhenNativeDown(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	directPod := startEchoTLSServer(t, pki.issueLeaf(t, host), 0)

	snapPath := filepath.Join(t.TempDir(), "snap.json")
	writeSnapshotFile(t, snapPath, time.Now().Add(-10*time.Minute), []string{directPod.Listener.Addr().String()})
	store := snapshot.NewStore(snapPath, 8443, 1*time.Minute, 30*time.Second)

	cfg := config.Config{
		RunID:               "test-ac-expired",
		Policy:              config.PolicyActiveCheck,
		TargetURL:           "https://" + host + ":8443/",
		ExpectedHost:        host,
		CAFile:              pki.caFile,
		Method:              "GET",
		Deadline:            1 * time.Second,
		DisableKeepAlives:   true,
		MaxFallbackAttempts: 2,
		ProbeInterval:       2 * time.Second,
		ProbeTimeout:        500 * time.Millisecond,
		ProbeConcurrency:    2,
	}
	ac := NewActiveCheck(cfg, pki.pool, store, deadLocalAddr(t))
	ac.ProbeOnce(context.Background())
	rec := ac.Execute(context.Background(), 1)

	if rec.Success || rec.FallbackUsed || rec.FallbackSkipReason != "snapshot_expired" || rec.AttemptCount != 1 {
		t.Fatalf("expected expired snapshot refusal with 1 native check, got %+v", rec)
	}
}
