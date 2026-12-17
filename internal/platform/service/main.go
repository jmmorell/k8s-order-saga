// Package service starts and stops a service: the process around it (Main) and
// the connections that its handlers need (Start).
package service

import (
	"context"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/jmmorell/k8s-order-saga/internal/platform/config"
	"github.com/jmmorell/k8s-order-saga/internal/platform/logx"
	"github.com/jmmorell/k8s-order-saga/internal/platform/telemetry"
)

const telemetryShutdownTimeout = 5 * time.Second

// Main sets up telemetry and the logger, calls run with a context that ends on
// SIGINT or SIGTERM, and returns the exit code of the process.
func Main(name string, run func(ctx context.Context, log *slog.Logger) error) int {
	// Telemetry first, so the logger below can pick up the global log provider.
	shutdown, err := telemetry.Setup(context.Background(), name)
	if err != nil {
		fmt.Fprintf(os.Stderr, "%s: telemetry setup: %v\n", name, err)
		return 1
	}
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), telemetryShutdownTimeout)
		defer cancel()
		if err := shutdown(ctx); err != nil {
			fmt.Fprintf(os.Stderr, "%s: telemetry shutdown: %v\n", name, err)
		}
	}()

	log := logx.New(name, config.String("LOG_LEVEL", "info"))
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, log); err != nil {
		log.Error(name+" stopped", "error", err)
		return 1
	}
	return 0
}
