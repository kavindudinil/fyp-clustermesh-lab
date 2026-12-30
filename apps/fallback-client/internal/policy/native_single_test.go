package policy

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"fmt"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/config"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/tlsutil"
)

type testPKI struct {
	caFile string
	caCert *x509.Certificate
	caKey  *ecdsa.PrivateKey
	pool   *x509.CertPool
}

func newTestPKI(t *testing.T) *testPKI {
	t.Helper()
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("gen ca key: %v", err)
	}
	caTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "fyp-test-ca"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, &caKey.PublicKey, caKey)
	if err != nil {
		t.Fatalf("create ca cert: %v", err)
	}
	caCert, err := x509.ParseCertificate(caDER)
	if err != nil {
		t.Fatalf("parse ca cert: %v", err)
	}
	caPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})
	caFile := filepath.Join(t.TempDir(), "ca.crt")
	if err := os.WriteFile(caFile, caPEM, 0600); err != nil {
		t.Fatalf("write ca file: %v", err)
	}
	pool, err := tlsutil.LoadCertPool(caFile)
	if err != nil {
		t.Fatalf("load pool: %v", err)
	}
	return &testPKI{caFile: caFile, caCert: caCert, caKey: caKey, pool: pool}
}

func (p *testPKI) issueLeaf(t *testing.T, dnsName string) tls.Certificate {
	t.Helper()
	leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("gen leaf key: %v", err)
	}
	leafTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: dnsName},
		DNSNames:     []string{dnsName},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTmpl, p.caCert, &leafKey.PublicKey, p.caKey)
	if err != nil {
		t.Fatalf("create leaf cert: %v", err)
	}
	return tls.Certificate{
		Certificate: [][]byte{leafDER},
		PrivateKey:  leafKey,
	}
}

func startEchoTLSServer(t *testing.T, cert tls.Certificate, delay time.Duration) *httptest.Server {
	t.Helper()
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if delay > 0 {
			time.Sleep(delay)
		}
		w.WriteHeader(http.StatusOK)
		fmt.Fprintln(w, "cluster=cluster-b pod=echo-tls-test pod_ip=10.20.1.2 tls=TLSv1.3")
	}))
	srv.TLS = &tls.Config{
		Certificates: []tls.Certificate{cert},
		MinVersion:   tls.VersionTLS13,
	}
	srv.StartTLS()
	t.Cleanup(srv.Close)
	return srv
}

func TestNativeSingle_HealthyVerifiedTLS(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	srv := startEchoTLSServer(t, pki.issueLeaf(t, host), 0)

	cfg := config.Config{
		RunID:             "test-healthy",
		Policy:            config.PolicyNativeSingle,
		TargetURL:         "https://" + host + ":8443/",
		ExpectedHost:      host,
		CAFile:            pki.caFile,
		Method:            "GET",
		Deadline:          1 * time.Second,
		DisableKeepAlives: true,
	}
	runner := NewNativeSingle(cfg, pki.pool, srv.Listener.Addr().String())
	rec := runner.Execute(context.Background(), 1)

	if !rec.Success {
		t.Fatalf("expected success, got error_class=%s detail=%s", rec.ErrorClass, rec.ErrorDetail)
	}
	if !rec.TLSVerified || rec.TLSVersion != "TLSv1.3" {
		t.Fatalf("expected verified TLSv1.3, got verified=%v version=%q", rec.TLSVerified, rec.TLSVersion)
	}
	if rec.ServedCluster != "cluster-b" || rec.ServedPodIP != "10.20.1.2" {
		t.Fatalf("unexpected parsed body fields: cluster=%q ip=%q", rec.ServedCluster, rec.ServedPodIP)
	}
}

func TestNativeSingle_RejectsWrongSANIdentity(t *testing.T) {
	pki := newTestPKI(t)
	expected := "echo-tls.fyp-mesh.svc.cluster.local"
	wrongSrv := startEchoTLSServer(t, pki.issueLeaf(t, "echo-wrong-id.fyp-mesh.svc.cluster.local"), 0)

	cfg := config.Config{
		RunID:             "test-wrong-san",
		Policy:            config.PolicyNativeSingle,
		TargetURL:         "https://" + expected + ":8443/",
		ExpectedHost:      expected,
		CAFile:            pki.caFile,
		Method:            "GET",
		Deadline:          1 * time.Second,
		DisableKeepAlives: true,
	}
	runner := NewNativeSingle(cfg, pki.pool, wrongSrv.Listener.Addr().String())
	rec := runner.Execute(context.Background(), 1)

	if rec.Success {
		t.Fatalf("SECURITY FAILURE: accepted HTTP 200 from wrong SAN identity")
	}
	if rec.ErrorClass != "tls_cert_mismatch" {
		t.Fatalf("expected error_class=tls_cert_mismatch, got %q (%s)", rec.ErrorClass, rec.ErrorDetail)
	}
}

func TestNativeSingle_EnforcesSharedDeadline(t *testing.T) {
	pki := newTestPKI(t)
	host := "echo-tls.fyp-mesh.svc.cluster.local"
	slowSrv := startEchoTLSServer(t, pki.issueLeaf(t, host), 400*time.Millisecond)

	cfg := config.Config{
		RunID:             "test-deadline",
		Policy:            config.PolicyNativeSingle,
		TargetURL:         "https://" + host + ":8443/",
		ExpectedHost:      host,
		CAFile:            pki.caFile,
		Method:            "GET",
		Deadline:          150 * time.Millisecond,
		DisableKeepAlives: true,
	}
	runner := NewNativeSingle(cfg, pki.pool, slowSrv.Listener.Addr().String())
	rec := runner.Execute(context.Background(), 1)

	if rec.Success {
		t.Fatalf("expected deadline failure, got success")
	}
	if rec.ErrorClass != "deadline_exceeded" {
		t.Fatalf("expected deadline_exceeded, got %q (%s)", rec.ErrorClass, rec.ErrorDetail)
	}
}

func TestConfig_RejectsNonGETMethod(t *testing.T) {
	_, err := config.Parse([]string{"--method", "POST", "--ca-file", "/tmp/ca.crt"})
	if err == nil {
		t.Fatalf("expected non-GET method to be rejected")
	}
}
