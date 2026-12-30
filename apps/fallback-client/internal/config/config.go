package config

import (
	"errors"
	"flag"
	"fmt"
	"net/url"
	"strings"
	"time"
)

const (
	PolicyNativeSingle   = "native-single"
	PolicyNativeRetry    = "native-retry"
	PolicyCachedRetry    = "cached-retry"
	PolicyActiveCheck    = "active-check"
	PolicyMLGate         = "ml-gate"
	PolicyCircuitBreaker = "circuit-breaker"
)

type Config struct {
	RunID               string
	Policy              string
	TargetURL           string
	ExpectedHost        string
	CAFile              string
	Method              string
	Deadline            time.Duration
	AttemptTimeout      time.Duration
	Count               int
	Interval            time.Duration
	OutputPath          string
	DisableKeepAlives   bool
	SnapshotFile        string
	SnapshotTTL         time.Duration
	QuarantineTTL       time.Duration
	MaxFallbackAttempts int
	MaxNativeRetries    int
	RetryBackoff        time.Duration
	ProbeInterval       time.Duration
	ProbeTimeout        time.Duration
	ProbeConcurrency    int
	ProbeMaxEndpoints   int
	ModelFile           string
	MLThreshold         float64
	GateCooldown        time.Duration
	CBFailThreshold     int
}

func Parse(args []string) (Config, error) {
	fs := flag.NewFlagSet("fallback-client", flag.ContinueOnError)
	var cfg Config

	fs.StringVar(&cfg.RunID, "run-id", fmt.Sprintf("run-%d", time.Now().UTC().Unix()), "Unique run identifier")
	fs.StringVar(&cfg.Policy, "policy", PolicyNativeSingle, "Routing policy: native-single | native-retry | cached-retry | active-check | ml-gate | circuit-breaker")
	fs.StringVar(&cfg.TargetURL, "target-url", "https://echo-tls.fyp-mesh.svc.cluster.local:8443/", "Target HTTPS URL")
	fs.StringVar(&cfg.ExpectedHost, "expected-host", "", "Expected TLS SAN/SNI hostname (defaults to target-url host)")
	fs.StringVar(&cfg.CAFile, "ca-file", "/etc/fyp-ca/ca.crt", "Path to private CA PEM certificate")
	fs.StringVar(&cfg.Method, "method", "GET", "HTTP method (strictly GET only)")
	fs.DurationVar(&cfg.Deadline, "deadline", 1*time.Second, "Shared end-to-end deadline per logical request")
	fs.DurationVar(&cfg.AttemptTimeout, "attempt-timeout", 0, "Optional per-attempt timeout within shared deadline for retry policies (0 = no per-attempt limit)")
	fs.IntVar(&cfg.Count, "count", 1, "Number of logical requests to send (0 = run until signal)")
	fs.DurationVar(&cfg.Interval, "interval", 500*time.Millisecond, "Delay between consecutive logical requests")
	fs.StringVar(&cfg.OutputPath, "output", "-", "JSONL output file path ('-' for stdout)")
	fs.BoolVar(&cfg.DisableKeepAlives, "disable-keepalives", true, "Disable HTTP keep-alives so each attempt tests fresh transport state")
	fs.StringVar(&cfg.SnapshotFile, "snapshot-file", "", "Path to read-only endpoint snapshot JSON file")
	fs.DurationVar(&cfg.SnapshotTTL, "snapshot-ttl", 240*time.Second, "Maximum accepted age of a frozen endpoint snapshot")
	fs.DurationVar(&cfg.QuarantineTTL, "quarantine-ttl", 6*time.Second, "Duration to quarantine a failing/mismatched direct endpoint")
	fs.IntVar(&cfg.MaxFallbackAttempts, "max-fallback-attempts", 1, "Maximum direct pod fallback attempts per logical request")
	fs.IntVar(&cfg.MaxNativeRetries, "max-native-retries", 3, "Maximum native VIP attempts for native-retry within shared deadline")
	fs.DurationVar(&cfg.RetryBackoff, "retry-backoff", 50*time.Millisecond, "Delay between consecutive native-retry attempts")
	fs.DurationVar(&cfg.ProbeInterval, "probe-interval", 2*time.Second, "Background probe interval for active-check")
	fs.DurationVar(&cfg.ProbeTimeout, "probe-timeout", 500*time.Millisecond, "Per-probe timeout for active-check")
	fs.IntVar(&cfg.ProbeConcurrency, "probe-concurrency", 4, "Maximum concurrent background probes for active-check")
	fs.IntVar(&cfg.ProbeMaxEndpoints, "probe-max-endpoints", 0, "Maximum snapshot endpoints probed per active-check pass (0 = probe all)")
	fs.StringVar(&cfg.ModelFile, "model-file", "/etc/fyp-model/model-weights.json", "Path to Step 14 logistic regression weights JSON (used by ml-gate)")
	fs.Float64Var(&cfg.MLThreshold, "ml-threshold", -1, "Override probability threshold for ml-gate (<0 uses model file threshold)")
	fs.DurationVar(&cfg.GateCooldown, "gate-cooldown", 5*time.Second, "Half-open recovery probe cooldown when ml-gate or circuit-breaker is skipping")
	fs.IntVar(&cfg.CBFailThreshold, "cb-fail-threshold", 3, "Consecutive fallback failures before circuit-breaker opens")

	if err := fs.Parse(args); err != nil {
		return Config{}, err
	}
	if err := cfg.Validate(); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

func (c *Config) Validate() error {
	c.Method = strings.ToUpper(strings.TrimSpace(c.Method))
	if c.Method != "GET" {
		return fmt.Errorf("unsafe method %q: only retry-safe HTTP GET is permitted", c.Method)
	}

	switch c.Policy {
	case PolicyNativeSingle, PolicyNativeRetry, PolicyCachedRetry, PolicyActiveCheck, PolicyMLGate, PolicyCircuitBreaker:
	default:
		return fmt.Errorf("unsupported policy %q", c.Policy)
	}

	u, err := url.Parse(c.TargetURL)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" {
		return fmt.Errorf("target-url must be a valid https:// URL, got %q", c.TargetURL)
	}
	if strings.TrimSpace(c.ExpectedHost) == "" {
		c.ExpectedHost = u.Hostname()
	}
	if strings.TrimSpace(c.CAFile) == "" {
		return errors.New("ca-file is required for strict private-CA verification")
	}
	if c.Deadline <= 0 {
		return errors.New("deadline must be > 0")
	}
	if c.Count < 0 {
		return errors.New("count must be >= 0")
	}
	if c.MaxNativeRetries < 1 {
		return errors.New("max-native-retries must be >= 1")
	}
	if c.ProbeInterval <= 0 {
		return errors.New("probe-interval must be > 0")
	}
	if c.ProbeTimeout <= 0 {
		return errors.New("probe-timeout must be > 0")
	}
	if c.ProbeConcurrency < 1 {
		return errors.New("probe-concurrency must be >= 1")
	}
	if c.Policy == PolicyMLGate && strings.TrimSpace(c.ModelFile) == "" {
		return errors.New("model-file is required for ml-gate policy")
	}
	if c.GateCooldown <= 0 {
		return errors.New("gate-cooldown must be > 0")
	}
	if c.CBFailThreshold < 1 {
		return errors.New("cb-fail-threshold must be >= 1")
	}
	return nil
}
