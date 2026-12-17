// Command inventory runs the inventory service.
package main

import (
	"context"
	"fmt"
	"log/slog"
	"os"
	"time"

	"github.com/jmmorell/k8s-order-saga/internal/inventory"
	"github.com/jmmorell/k8s-order-saga/internal/platform/config"
	"github.com/jmmorell/k8s-order-saga/internal/platform/service"
)

func main() {
	os.Exit(service.Main("inventory", run))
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
	restock, err := config.Duration("RESTOCK_INTERVAL", time.Minute)
	if err != nil {
		return err
	}
	cfg := inventory.Config{
		HTTPAddr:        config.String("HTTP_ADDR", ":8080"),
		DatabaseURL:     dbURL,
		NATSURL:         natsURL,
		RestockInterval: restock,
	}

	if err := inventory.Run(ctx, cfg, log); err != nil {
		return fmt.Errorf("run: %w", err)
	}
	return nil
}
