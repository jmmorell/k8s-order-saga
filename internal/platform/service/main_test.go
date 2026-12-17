package service_test

import (
	"context"
	"errors"
	"log/slog"
	"syscall"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/jmmorell/k8s-order-saga/internal/platform/service"
)

func TestMain_ExitCodeFollowsRun(t *testing.T) {
	t.Setenv("OTEL_EXPORTER_OTLP_ENDPOINT", "")
	require.Equal(t, 0, service.Main("test", func(context.Context, *slog.Logger) error { return nil }))
	require.Equal(t, 1, service.Main("test", func(context.Context, *slog.Logger) error { return errors.New("boom") }))
}

// Kubernetes stops a pod with SIGTERM.
func TestMain_SIGTERMEndsTheContext(t *testing.T) {
	t.Setenv("OTEL_EXPORTER_OTLP_ENDPOINT", "")
	code := service.Main("test", func(ctx context.Context, _ *slog.Logger) error {
		if err := syscall.Kill(syscall.Getpid(), syscall.SIGTERM); err != nil {
			return err
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(5 * time.Second):
			return errors.New("the context did not end")
		}
	})
	require.Equal(t, 0, code)
}
