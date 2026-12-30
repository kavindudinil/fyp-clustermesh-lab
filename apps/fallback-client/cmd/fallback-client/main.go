package main

import (
	"context"
	"fmt"
	"io"
	"net/url"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/config"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/logger"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/policy"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/snapshot"
	"github.com/kavindudinil/fyp-clustermesh-lab/apps/fallback-client/internal/tlsutil"
)

func targetPort(targetURL string) int {
	u, err := url.Parse(targetURL)
	if err == nil && u.Port() != "" {
		if p, err := strconv.Atoi(u.Port()); err == nil && p > 0 {
			return p
		}
	}
	return 443
}

func main() {
	cfg, err := config.Parse(os.Args[1:])
	if err != nil {
		fmt.Fprintf(os.Stderr, "config error: %v\n", err)
		os.Exit(2)
	}

	pool, err := tlsutil.LoadCertPool(cfg.CAFile)
	if err != nil {
		fmt.Fprintf(os.Stderr, "ca error: %v\n", err)
		os.Exit(2)
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	var runner policy.Runner
	switch cfg.Policy {
	case config.PolicyNativeSingle:
		runner = policy.NewNativeSingle(cfg, pool, "")
	case config.PolicyNativeRetry:
		runner = policy.NewNativeRetry(cfg, pool, "")
	case config.PolicyCachedRetry:
		store := snapshot.NewStore(cfg.SnapshotFile, targetPort(cfg.TargetURL), cfg.SnapshotTTL, cfg.QuarantineTTL)
		_ = store.Refresh()
		runner = policy.NewCachedRetry(cfg, pool, store, "")
	case config.PolicyActiveCheck:
		store := snapshot.NewStore(cfg.SnapshotFile, targetPort(cfg.TargetURL), cfg.SnapshotTTL, cfg.QuarantineTTL)
		_ = store.Refresh()
		ac := policy.NewActiveCheck(cfg, pool, store, "")
		ac.Start(ctx)
		defer ac.Close()
		runner = ac
	case config.PolicyMLGate:
		model, err := policy.LoadMLModel(cfg.ModelFile)
		if err != nil {
			fmt.Fprintf(os.Stderr, "model error: %v\n", err)
			os.Exit(2)
		}
		store := snapshot.NewStore(cfg.SnapshotFile, targetPort(cfg.TargetURL), cfg.SnapshotTTL, cfg.QuarantineTTL)
		_ = store.Refresh()
		runner = policy.NewMLGate(cfg, pool, store, model, "")
	case config.PolicyCircuitBreaker:
		store := snapshot.NewStore(cfg.SnapshotFile, targetPort(cfg.TargetURL), cfg.SnapshotTTL, cfg.QuarantineTTL)
		_ = store.Refresh()
		runner = policy.NewCircuitBreaker(cfg, pool, store, "")
	default:
		fmt.Fprintf(os.Stderr, "unsupported policy %q\n", cfg.Policy)
		os.Exit(2)
	}

	var out io.Writer = os.Stdout
	var outFile *os.File
	if cfg.OutputPath != "-" {
		outFile, err = os.Create(cfg.OutputPath)
		if err != nil {
			fmt.Fprintf(os.Stderr, "open output %q: %v\n", cfg.OutputPath, err)
			os.Exit(2)
		}
		defer outFile.Close()
		out = outFile
	}
	jsonl := logger.NewWriter(out)

	okCount := 0
	total := 0
	for seq := 1; cfg.Count == 0 || seq <= cfg.Count; seq++ {
		if ctx.Err() != nil {
			break
		}
		rec := runner.Execute(ctx, seq)
		if err := jsonl.Write(rec); err != nil {
			fmt.Fprintf(os.Stderr, "write jsonl error: %v\n", err)
			os.Exit(1)
		}
		total++
		if rec.Success {
			okCount++
		}
		if cfg.Count == 0 || seq < cfg.Count {
			select {
			case <-ctx.Done():
			case <-time.After(cfg.Interval):
			}
		}
	}

	fmt.Fprintf(os.Stderr, "run_id=%s policy=%s total=%d success=%d failed=%d\n",
		cfg.RunID, cfg.Policy, total, okCount, total-okCount)
}
