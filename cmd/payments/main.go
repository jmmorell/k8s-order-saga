// Command payments runs the payments service.
package main

import (
	"context"
	"fmt"
	"log/slog"
	"os"
	"time"

	"github.com/jmmorell/k8s-order-saga/internal/payments"
	"github.com/jmmorell/k8s-order-saga/internal/platform/config"
	"github.com/jmmorell/k8s-order-saga/internal/platform/service"
)

func main() {
	os.Exit(service.Main("payments", run))
}

func run(ctx context.Context, log *slog.Logger) error {
	dbURL, err := config.Required("DATABASE_URL")
	if err != nil {
		return err
	}
	natsURL, err := config.Required("NATS_URL")
	if err != nil {
		return err
	}
	rate, err := config.Float("PAYMENT_FAILURE_RATE", 0.1)
	if err != nil {
		return err
	}
	latencyMS, err := config.Int("PAYMENT_LATENCY_MS", 200)
	if err != nil {
		return err
	}
	cfg := payments.Config{
		HTTPAddr:    config.String("HTTP_ADDR", ":8080"),
		DatabaseURL: dbURL,
		NATSURL:     natsURL,
		FailureRate: rate,
		Latency:     time.Duration(latencyMS) * time.Millisecond,
	}
	if err := cfg.Validate(); err != nil {
		return err
	}

	if err := payments.Run(ctx, cfg, log); err != nil {
		return fmt.Errorf("run: %w", err)
	}
	return nil
}
