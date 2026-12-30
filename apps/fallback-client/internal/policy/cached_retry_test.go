package policy

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/config"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/snapshot"
)

func writeSnapshotFile(t *testing.T, path string, captured time.Time, endpoints []string) {
	t.Helper()
	payload := snapshot.FilePayload{
		Service:     "echo-tls.fyp-mesh.svc.cluster.local",
		Port:        8443,
		CapturedUTC: captured.UTC().Format(time.RFC3339Nano),
		Endpoints:   endpoints,
	}
	b, err := json.Marshal(payload)
	if err != nil {
		t.Fatalf("marshal snapshot: %v", err)
	}
	if err := os.WriteFile(path, b, 0600); err != nil {
		t.Fatalf("write snapshot: %v", err)
	}
}

func deadLocalAddr(t *testing.T) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	addr := ln.Addr().String()
	_ = ln.Close()
	return addr
}

func TestCachedRetry_NativeHealthyNoFallback(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	nativeSrv := startEchoTLSServer(t, pki.issueLeaf(t, host), 0)

	snapPath := filepath.Join(t.TempDir(), "snap.json")
	writeSnapshotFile(t, snapPath, time.Now(), []string{deadLocalAddr(t)})
	store := snapshot.NewStore(snapPath, 8443, 5*time.Minute, 15*time.Second)

	cfg := config.Config{
		RunID:               "test-native-healthy",
		Policy:              config.PolicyCachedRetry,
		TargetURL:           "https://" + host + ":8443/",
		ExpectedHost:        host,
		CAFile:              pki.caFile,
		Method:              "GET",
		Deadline:            1 * time.Second,
		DisableKeepAlives:   true,
		MaxFallbackAttempts: 3,
	}
	runner := NewCachedRetry(cfg, pki.pool, store, nativeSrv.Listener.Addr().String())
	rec := runner.Execute(context.Background(), 1)

	if !rec.Success || rec.PathUsed != "native" || rec.FallbackUsed || rec.AttemptCount != 1 {
		t.Fatalf("expected native success in 1 attempt, got %+v", rec)
	}
}

func TestCachedRetry_FallbackSucceedsWhenNativeDead(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	directSrv := startEchoTLSServer(t, pki.issueLeaf(t, host), 0)

	snapPath := filepath.Join(t.TempDir(), "snap.json")
	writeSnapshotFile(t, snapPath, time.Now(), []string{directSrv.Listener.Addr().String()})
	store := snapshot.NewStore(snapPath, 8443, 5*time.Minute, 15*time.Second)

	cfg := config.Config{
		RunID:               "test-fb-ok",
		Policy:              config.PolicyCachedRetry,
		TargetURL:           "https://" + host + ":8443/",
		ExpectedHost:        host,
		CAFile:              pki.caFile,
		Method:              "GET",
		Deadline:            1 * time.Second,
		DisableKeepAlives:   true,
		MaxFallbackAttempts: 3,
	}
	runner := NewCachedRetry(cfg, pki.pool, store, deadLocalAddr(t))
	rec := runner.Execute(context.Background(), 1)

	if !rec.Success || rec.PathUsed != "fallback" || !rec.FallbackUsed || !rec.TLSVerified {
		t.Fatalf("expected verified fallback success, got %+v", rec)
	}
	if rec.AttemptCount != 2 || rec.Attempts[0].Path != "native" || rec.Attempts[1].Path != "fallback" {
		t.Fatalf("unexpected attempts: %+v", rec.Attempts)
	}
}

func TestCachedRetry_SkipsDeadAndWrongSANAndQuarantines(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	deadAddr := deadLocalAddr(t)
	wrongSrv := startEchoTLSServer(t, pki.issueLeaf(t, "echo-wrong-id.fyp-mesh.svc.cluster.local"), 0)
	healthySrv := startEchoTLSServer(t, pki.issueLeaf(t, host), 0)

	snapPath := filepath.Join(t.TempDir(), "snap.json")
	writeSnapshotFile(t, snapPath, time.Now(), []string{
		deadAddr,
		wrongSrv.Listener.Addr().String(),
		healthySrv.Listener.Addr().String(),
	})
	store := snapshot.NewStore(snapPath, 8443, 5*time.Minute, 30*time.Second)

	cfg := config.Config{
		RunID:               "test-quarantine",
		Policy:              config.PolicyCachedRetry,
		TargetURL:           "https://" + host + ":8443/",
		ExpectedHost:        host,
		CAFile:              pki.caFile,
		Method:              "GET",
		Deadline:            1 * time.Second,
		DisableKeepAlives:   true,
		MaxFallbackAttempts: 3,
	}
	runner := NewCachedRetry(cfg, pki.pool, store, deadLocalAddr(t))

	// Request 1: native fails -> deadAddr fails (quarantined) -> wrongSAN rejected (quarantined) -> healthySrv succeeds.
	rec1 := runner.Execute(context.Background(), 1)
	if !rec1.Success || rec1.PathUsed != "fallback" || rec1.AttemptCount != 4 {
		t.Fatalf("req1: expected 4 attempts ending in fallback success, got %+v", rec1)
	}
	if rec1.Attempts[2].ErrorClass != "tls_cert_mismatch" {
		t.Fatalf("req1: expected wrong-SAN attempt to fail with tls_cert_mismatch, got %+v", rec1.Attempts[2])
	}

	// Request 2: both deadAddr and wrongSrv are quarantined, so healthySrv is hit immediately on attempt 2.
	rec2 := runner.Execute(context.Background(), 2)
	if !rec2.Success || rec2.PathUsed != "fallback" || rec2.AttemptCount != 2 {
		t.Fatalf("req2: expected quarantined endpoints skipped (2 attempts), got %+v", rec2)
	}
	if rec2.Attempts[1].DialTarget != healthySrv.Listener.Addr().String() {
		t.Fatalf("req2: expected direct hit to healthySrv, got %s", rec2.Attempts[1].DialTarget)
	}
}

func TestCachedRetry_OutageFreezePreservesSnapshotWhenFileEmptied(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	directSrv := startEchoTLSServer(t, pki.issueLeaf(t, host), 0)

	snapPath := filepath.Join(t.TempDir(), "snap.json")
	writeSnapshotFile(t, snapPath, time.Now(), []string{directSrv.Listener.Addr().String()})
	store := snapshot.NewStore(snapPath, 8443, 5*time.Minute, 15*time.Second)
	if err := store.Refresh(); err != nil {
		t.Fatalf("initial refresh: %v", err)
	}

	// Simulate ClusterMesh revocation emptying discovery to 0 endpoints.
	writeSnapshotFile(t, snapPath, time.Now(), []string{})

	cfg := config.Config{
		RunID:               "test-freeze",
		Policy:              config.PolicyCachedRetry,
		TargetURL:           "https://" + host + ":8443/",
		ExpectedHost:        host,
		CAFile:              pki.caFile,
		Method:              "GET",
		Deadline:            1 * time.Second,
		DisableKeepAlives:   true,
		MaxFallbackAttempts: 2,
	}
	runner := NewCachedRetry(cfg, pki.pool, store, deadLocalAddr(t))
	rec := runner.Execute(context.Background(), 1)

	if !rec.Success || !rec.SnapshotFrozen || rec.PathUsed != "fallback" {
		t.Fatalf("expected frozen snapshot fallback success, got %+v", rec)
	}
}

func TestCachedRetry_RejectsExpiredSnapshot(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	directSrv := startEchoTLSServer(t, pki.issueLeaf(t, host), 0)

	snapPath := filepath.Join(t.TempDir(), "snap.json")
	writeSnapshotFile(t, snapPath, time.Now().Add(-10*time.Minute), []string{directSrv.Listener.Addr().String()})
	store := snapshot.NewStore(snapPath, 8443, 1*time.Minute, 15*time.Second)

	cfg := config.Config{
		RunID:               "test-expired",
		Policy:              config.PolicyCachedRetry,
		TargetURL:           "https://" + host + ":8443/",
		ExpectedHost:        host,
		CAFile:              pki.caFile,
		Method:              "GET",
		Deadline:            1 * time.Second,
		DisableKeepAlives:   true,
		MaxFallbackAttempts: 2,
	}
	runner := NewCachedRetry(cfg, pki.pool, store, deadLocalAddr(t))
	rec := runner.Execute(context.Background(), 1)

	if rec.Success || rec.FallbackUsed || rec.FallbackSkipReason != "snapshot_expired" {
		t.Fatalf("expected snapshot_expired skip without fallback, got %+v", rec)
	}
}

func TestCachedRetry_ColdStartNoSnapshot(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	store := snapshot.NewStore(filepath.Join(t.TempDir(), "missing.json"), 8443, 5*time.Minute, 15*time.Second)

	cfg := config.Config{
		RunID:               "test-cold-start",
		Policy:              config.PolicyCachedRetry,
		TargetURL:           "https://" + host + ":8443/",
		ExpectedHost:        host,
		CAFile:              pki.caFile,
		Method:              "GET",
		Deadline:            1 * time.Second,
		DisableKeepAlives:   true,
		MaxFallbackAttempts: 2,
	}
	runner := NewCachedRetry(cfg, pki.pool, store, deadLocalAddr(t))
	rec := runner.Execute(context.Background(), 1)

	if rec.Success || rec.FallbackUsed || rec.FallbackSkipReason != "snapshot_cold_start" {
		t.Fatalf("expected snapshot_cold_start skip, got %+v", rec)
	}
}

func TestCachedRetry_TightRemainingDeadlineSkipsFallback(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	slowNative := startEchoTLSServer(t, pki.issueLeaf(t, host), 300*time.Millisecond)
	directSrv := startEchoTLSServer(t, pki.issueLeaf(t, host), 0)

	snapPath := filepath.Join(t.TempDir(), "snap.json")
	writeSnapshotFile(t, snapPath, time.Now(), []string{directSrv.Listener.Addr().String()})
	store := snapshot.NewStore(snapPath, 8443, 5*time.Minute, 15*time.Second)

	cfg := config.Config{
		RunID:               "test-tight-deadline",
		Policy:              config.PolicyCachedRetry,
		TargetURL:           "https://" + host + ":8443/",
		ExpectedHost:        host,
		CAFile:              pki.caFile,
		Method:              "GET",
		Deadline:            100 * time.Millisecond,
		DisableKeepAlives:   true,
		MaxFallbackAttempts: 2,
	}
	runner := NewCachedRetry(cfg, pki.pool, store, slowNative.Listener.Addr().String())
	rec := runner.Execute(context.Background(), 1)

	if rec.Success || rec.FallbackUsed || rec.AttemptCount != 1 || rec.FallbackSkipReason != "deadline_exhausted" {
		t.Fatalf("expected deadline_exhausted without fallback, got %+v", rec)
	}
}

func TestCachedRetry_NativeRecoveryReturnsToNativePath(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	directSrv := startEchoTLSServer(t, pki.issueLeaf(t, host), 0)

	var nativeHealthy atomic.Bool
	flakyNative := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !nativeHealthy.Load() {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.WriteHeader(http.StatusOK)
		fmt.Fprintln(w, "cluster=cluster-b pod=echo-tls-native pod_ip=10.20.1.9 tls=TLSv1.3")
	}))
	flakyNative.TLS = &tls.Config{
		Certificates: []tls.Certificate{pki.issueLeaf(t, host)},
		MinVersion:   tls.VersionTLS13,
	}
	flakyNative.StartTLS()
	t.Cleanup(flakyNative.Close)

	snapPath := filepath.Join(t.TempDir(), "snap.json")
	writeSnapshotFile(t, snapPath, time.Now(), []string{directSrv.Listener.Addr().String()})
	store := snapshot.NewStore(snapPath, 8443, 5*time.Minute, 15*time.Second)

	cfg := config.Config{
		RunID:               "test-recovery",
		Policy:              config.PolicyCachedRetry,
		TargetURL:           "https://" + host + ":8443/",
		ExpectedHost:        host,
		CAFile:              pki.caFile,
		Method:              "GET",
		Deadline:            1 * time.Second,
		DisableKeepAlives:   true,
		MaxFallbackAttempts: 2,
	}
	runner := NewCachedRetry(cfg, pki.pool, store, flakyNative.Listener.Addr().String())

	// Outage: native returns 503 -> falls back to direct pod.
	rec1 := runner.Execute(context.Background(), 1)
	if !rec1.Success || rec1.PathUsed != "fallback" || !rec1.FallbackUsed {
		t.Fatalf("outage req: expected fallback success, got %+v", rec1)
	}

	// Recovery: native returns 200 -> returns immediately to native path.
	nativeHealthy.Store(true)
	rec2 := runner.Execute(context.Background(), 2)
	if !rec2.Success || rec2.PathUsed != "native" || rec2.FallbackUsed || rec2.AttemptCount != 1 {
		t.Fatalf("recovery req: expected native path in 1 attempt, got %+v", rec2)
	}
}
