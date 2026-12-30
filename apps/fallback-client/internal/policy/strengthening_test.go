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

func TestCachedRetry_AttemptTimeoutZeroPreservesOriginalBehavior(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	slowNative := startEchoTLSServer(t, pki.issueLeaf(t, host), 300*time.Millisecond)
	healthyPod := startEchoTLSServer(t, pki.issueLeaf(t, host), 0)

	snapPath := filepath.Join(t.TempDir(), "snap.json")
	writeSnapshotFile(t, snapPath, time.Now(), []string{healthyPod.Listener.Addr().String()})
	store := snapshot.NewStore(snapPath, 8443, 5*time.Minute, 15*time.Second)

	cfg := config.Config{
		RunID:               "test-attempt-timeout-zero",
		Policy:              config.PolicyCachedRetry,
		TargetURL:           "https://" + host + ":8443/",
		ExpectedHost:        host,
		CAFile:              pki.caFile,
		Method:              "GET",
		Deadline:            120 * time.Millisecond,
		AttemptTimeout:      0,
		DisableKeepAlives:   true,
		MaxFallbackAttempts: 2,
	}
	runner := NewCachedRetry(cfg, pki.pool, store, slowNative.Listener.Addr().String())
	rec := runner.Execute(context.Background(), 1)

	if rec.Success || rec.FallbackUsed || rec.AttemptCount != 1 || rec.ErrorClass != "deadline_exceeded" {
		t.Fatalf("expected deadline_exceeded without fallback when attempt-timeout=0, got %+v", rec)
	}
}

func TestCachedRetry_AttemptTimeoutEnablesFallbackAndSecondPod(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	slowNative := startEchoTLSServer(t, pki.issueLeaf(t, host), 400*time.Millisecond)
	slowPod1 := startEchoTLSServer(t, pki.issueLeaf(t, host), 400*time.Millisecond)
	healthyPod2 := startEchoTLSServer(t, pki.issueLeaf(t, host), 0)

	snapPath := filepath.Join(t.TempDir(), "snap.json")
	writeSnapshotFile(t, snapPath, time.Now(), []string{
		slowPod1.Listener.Addr().String(),
		healthyPod2.Listener.Addr().String(),
	})
	store := snapshot.NewStore(snapPath, 8443, 5*time.Minute, 30*time.Second)

	cfg := config.Config{
		RunID:               "test-attempt-timeout-enabled",
		Policy:              config.PolicyCachedRetry,
		TargetURL:           "https://" + host + ":8443/",
		ExpectedHost:        host,
		CAFile:              pki.caFile,
		Method:              "GET",
		Deadline:            1 * time.Second,
		AttemptTimeout:      150 * time.Millisecond,
		DisableKeepAlives:   true,
		MaxFallbackAttempts: 2,
	}
	runner := NewCachedRetry(cfg, pki.pool, store, slowNative.Listener.Addr().String())
	rec := runner.Execute(context.Background(), 1)

	if !rec.Success || rec.PathUsed != "fallback" || !rec.FallbackUsed || rec.AttemptCount != 3 {
		t.Fatalf("expected fallback success on 3rd attempt (native timeout -> pod1 timeout -> pod2 ok), got %+v", rec)
	}
	if rec.Attempts[0].ErrorClass != "attempt_timeout" || rec.Attempts[1].ErrorClass != "attempt_timeout" {
		t.Fatalf("expected attempt_timeout on first two attempts, got %+v", rec.Attempts)
	}
	if rec.Attempts[2].DialTarget != healthyPod2.Listener.Addr().String() {
		t.Fatalf("expected healthyPod2 on attempt 3, got %s", rec.Attempts[2].DialTarget)
	}
}

func TestNativeRetry_AttemptTimeoutRetriesSlowNative(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"

	var hits atomic.Int32
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if hits.Add(1) == 1 {
			time.Sleep(350 * time.Millisecond)
		}
		w.WriteHeader(http.StatusOK)
		fmt.Fprintln(w, "cluster=cluster-b pod=echo-tls-fast pod_ip=10.20.1.9 tls=TLSv1.3")
	}))
	srv.TLS = &tls.Config{
		Certificates: []tls.Certificate{pki.issueLeaf(t, host)},
		MinVersion:   tls.VersionTLS13,
	}
	srv.StartTLS()
	t.Cleanup(srv.Close)

	cfg := config.Config{
		RunID:             "test-nr-attempt-timeout",
		Policy:            config.PolicyNativeRetry,
		TargetURL:         "https://" + host + ":8443/",
		ExpectedHost:      host,
		CAFile:            pki.caFile,
		Method:            "GET",
		Deadline:          1 * time.Second,
		AttemptTimeout:    120 * time.Millisecond,
		DisableKeepAlives: true,
		MaxNativeRetries:  3,
		RetryBackoff:      10 * time.Millisecond,
	}
	runner := NewNativeRetry(cfg, pki.pool, srv.Listener.Addr().String())
	rec := runner.Execute(context.Background(), 1)

	if !rec.Success || rec.AttemptCount != 2 || rec.Attempts[0].ErrorClass != "attempt_timeout" {
		t.Fatalf("expected retry success after attempt_timeout on attempt 1, got %+v", rec)
	}
}

func TestActiveCheck_ProbeMaxEndpointsCapsProbesAndReplacesDeadPod(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	deadNative := deadLocalAddr(t)

	srvs := make([]*httptest.Server, 8)
	addrs := make([]string, 8)
	for i := range srvs {
		srvs[i] = startEchoTLSServer(t, pki.issueLeaf(t, host), 0)
		addrs[i] = srvs[i].Listener.Addr().String()
	}

	snapPath := filepath.Join(t.TempDir(), "snap.json")
	writeSnapshotFile(t, snapPath, time.Now(), addrs)

	// Default (0) probes all 8 endpoints per pass.
	storeAll := snapshot.NewStore(snapPath, 8443, 5*time.Minute, 30*time.Second)
	cfgAll := config.Config{
		RunID:               "test-ac-all",
		Policy:              config.PolicyActiveCheck,
		TargetURL:           "https://" + host + ":8443/",
		ExpectedHost:        host,
		CAFile:              pki.caFile,
		Method:              "GET",
		Deadline:            1 * time.Second,
		DisableKeepAlives:   true,
		MaxFallbackAttempts: 1,
		ProbeInterval:       1 * time.Second,
		ProbeTimeout:        300 * time.Millisecond,
		ProbeConcurrency:    4,
		ProbeMaxEndpoints:   0,
	}
	acAll := NewActiveCheck(cfgAll, pki.pool, storeAll, deadNative)
	acAll.ProbeOnce(context.Background())
	if got := acAll.DirectProbeCount(); got != 8 {
		t.Fatalf("expected 8 direct probes with probe-max-endpoints=0, got %d", got)
	}

	// Light mode (3) probes exactly 3 endpoints per pass and swaps in a replacement when one dies.
	storeLight := snapshot.NewStore(snapPath, 8443, 5*time.Minute, 30*time.Second)
	cfgLight := cfgAll
	cfgLight.RunID = "test-ac-light"
	cfgLight.ProbeMaxEndpoints = 3
	acLight := NewActiveCheck(cfgLight, pki.pool, storeLight, deadNative)

	acLight.ProbeOnce(context.Background())
	if got := acLight.DirectProbeCount(); got != 3 {
		t.Fatalf("pass 1: expected 3 direct probes, got %d", got)
	}

	// Kill pod 1; pass 2 quarantines it, pass 3 tops up with pod 3.
	srvs[1].Close()
	acLight.ProbeOnce(context.Background())
	if got := acLight.DirectProbeCount(); got != 6 {
		t.Fatalf("pass 2: expected 6 cumulative direct probes, got %d", got)
	}
	acLight.ProbeOnce(context.Background())
	if got := acLight.DirectProbeCount(); got != 9 {
		t.Fatalf("pass 3: expected 9 cumulative direct probes, got %d", got)
	}

	for seq := 1; seq <= 6; seq++ {
		rec := acLight.Execute(context.Background(), seq)
		if !rec.Success || rec.PathUsed != "fallback" || rec.AttemptCount != 1 {
			t.Fatalf("seq %d: expected clean 1-attempt fallback hit, got %+v", seq, rec)
		}
		if rec.Attempts[0].DialTarget == addrs[1] {
			t.Fatalf("seq %d: hit dead pod %s despite active quarantine", seq, addrs[1])
		}
	}
}
