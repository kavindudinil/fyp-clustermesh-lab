package tlsutil

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"strings"
	"syscall"
	"time"
)

// LoadCertPool loads a PEM-encoded CA bundle strictly (never falls back to system roots).
func LoadCertPool(caFile string) (*x509.CertPool, error) {
	pemBytes, err := os.ReadFile(caFile)
	if err != nil {
		return nil, fmt.Errorf("read ca-file %q: %w", caFile, err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pemBytes) {
		return nil, fmt.Errorf("no valid PEM certificates found in %q", caFile)
	}
	return pool, nil
}

// NewTLSConfig enforces private-CA + pinned SAN/SNI hostname verification.
func NewTLSConfig(pool *x509.CertPool, expectedHost string) *tls.Config {
	return &tls.Config{
		RootCAs:            pool,
		ServerName:         expectedHost,
		MinVersion:         tls.VersionTLS12,
		InsecureSkipVerify: false,
	}
}

// NewHTTPClient creates an HTTPS client. When directAddr (e.g. "10.20.1.2:8443") is non-empty,
// TCP dials directAddr while TLS SNI and certificate SAN verification stay pinned to expectedHost.
func NewHTTPClient(pool *x509.CertPool, expectedHost string, directAddr string, disableKeepAlives bool) *http.Client {
	dialer := &net.Dialer{
		Timeout:   5 * time.Second,
		KeepAlive: 15 * time.Second,
	}

	tr := &http.Transport{
		TLSClientConfig:       NewTLSConfig(pool, expectedHost),
		DisableKeepAlives:     disableKeepAlives,
		ForceAttemptHTTP2:     false,
		MaxIdleConns:          16,
		IdleConnTimeout:       30 * time.Second,
		TLSHandshakeTimeout:   5 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			if directAddr != "" {
				return dialer.DialContext(ctx, network, directAddr)
			}
			return dialer.DialContext(ctx, network, addr)
		},
	}

	// Timeout is intentionally 0 here so the shared per-request context.WithTimeout governs end-to-end deadlines.
	return &http.Client{
		Transport: tr,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
}

func TLSVersionName(v uint16) string {
	switch v {
	case tls.VersionTLS13:
		return "TLSv1.3"
	case tls.VersionTLS12:
		return "TLSv1.2"
	case tls.VersionTLS11:
		return "TLSv1.1"
	case tls.VersionTLS10:
		return "TLSv1.0"
	default:
		return ""
	}
}

// ClassifyError maps transport/TLS/deadline errors into stable machine-readable labels for JSONL analytics.
func ClassifyError(err error) string {
	if err == nil {
		return ""
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return "deadline_exceeded"
	}
	if errors.Is(err, context.Canceled) {
		return "canceled"
	}

	var hostErr x509.HostnameError
	if errors.As(err, &hostErr) {
		return "tls_cert_mismatch"
	}
	var authErr x509.UnknownAuthorityError
	if errors.As(err, &authErr) {
		return "tls_ca_untrusted"
	}
	var certInvalid x509.CertificateInvalidError
	if errors.As(err, &certInvalid) {
		return "tls_cert_invalid"
	}
	if errors.Is(err, syscall.ECONNREFUSED) || strings.Contains(strings.ToLower(err.Error()), "connection refused") {
		return "connect_refused"
	}
	var netErr net.Error
	if errors.As(err, &netErr) && netErr.Timeout() {
		return "connect_timeout"
	}
	msg := strings.ToLower(err.Error())
	if strings.Contains(msg, "tls:") || strings.Contains(msg, "x509:") {
		return "tls_error"
	}
	if strings.Contains(msg, "no route to host") || strings.Contains(msg, "network is unreachable") {
		return "network_unreachable"
	}
	return "transport_error"
}
