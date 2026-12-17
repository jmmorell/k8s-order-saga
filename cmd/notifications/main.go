// Command notifications runs the notifications service.
package main

import (
	"context"
	"fmt"
	"log/slog"
	"os"

	"github.com/jmmorell/k8s-order-saga/internal/notifications"
	"github.com/jmmorell/k8s-order-saga/internal/platform/config"
	"github.com/jmmorell/k8s-order-saga/internal/platform/service"
)

func main() {
	os.Exit(service.Main("notifications", run))
}

func run(ctx context.Context, log *slog.Logger) error {
	natsURL, err := config.Required("NATS_URL")
	if err != nil {
		return err
	}
	smtpAddr, err := config.Required("SMTP_ADDR")
	if err != nil {
		return err
	}
	cfg := notifications.Config{
		HTTPAddr: config.String("HTTP_ADDR", ":8080"),
		NATSURL:  natsURL,
		SMTPAddr: smtpAddr,
		From:     config.String("MAIL_FROM", "shop@example.local"),
	}

	if err := notifications.Run(ctx, cfg, log); err != nil {
		return fmt.Errorf("run: %w", err)
	}
	return nil
}
