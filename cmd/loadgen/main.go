// Command loadgen posts a steady stream of orders to the orders API.
package main

import (
	"context"
	"fmt"
	"log/slog"
	"os"

	"github.com/jmmorell/k8s-order-saga/internal/loadgen"
	"github.com/jmmorell/k8s-order-saga/internal/platform/config"
	"github.com/jmmorell/k8s-order-saga/internal/platform/service"
)

func main() {
	os.Exit(service.Main("loadgen", run))
}

func run(ctx context.Context, log *slog.Logger) error {
	target, err := config.Required("TARGET_URL")
	if err != nil {
		return err
	}
	rate, err := config.Float("RATE_PER_SEC", 2)
	if err != nil {
		return err
	}
	ratio, err := config.Float("OUT_OF_STOCK_RATIO", 0.05)
	if err != nil {
		return err
	}
	cfg := loadgen.Config{
		HTTPAddr:        config.String("HTTP_ADDR", ":8080"),
		TargetURL:       target,
		Rate:            rate,
		OutOfStockRatio: ratio,
	}
	if err := cfg.Validate(); err != nil {
		return err
	}

	if err := loadgen.Run(ctx, cfg, log); err != nil {
		return fmt.Errorf("run: %w", err)
	}
	return nil
}
