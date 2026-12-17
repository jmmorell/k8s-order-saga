package service

import (
	"context"
	"fmt"
	"io/fs"
	"log/slog"
	"net/http"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/nats-io/nats.go"
	"github.com/nats-io/nats.go/jetstream"

	"github.com/jmmorell/k8s-order-saga/internal/platform/events"
	"github.com/jmmorell/k8s-order-saga/internal/platform/httpx"
	"github.com/jmmorell/k8s-order-saga/internal/platform/pgutil"
)

// Config says what a service connects to.
type Config struct {
	Name        string // names the NATS connection
	NATSURL     string
	DatabaseURL string
	Migrations  fs.FS // nil for a service without a database
}

// Runtime holds the connections and consumers of a running service.
type Runtime struct {
	Pool *pgxpool.Pool // nil without Config.Migrations
	JS   jetstream.JetStream

	// Ready holds the readiness checks, "nats" and, with a database, "db". A
	// service may add or replace checks before it serves Health.
	Ready map[string]httpx.ReadyCheck

	nc    *nats.Conn
	stops []func()
	log   *slog.Logger
}

// Start connects to the database, if there is one, and applies its migrations,
// then connects to NATS and creates the streams. It waits for both servers
// until ctx ends. The caller must Close the result.
func Start(ctx context.Context, cfg Config, log *slog.Logger) (*Runtime, error) {
	rt := &Runtime{Ready: map[string]httpx.ReadyCheck{}, log: log}
	if err := rt.connect(ctx, cfg); err != nil {
		rt.Close()
		return nil, err
	}
	return rt, nil
}

func (rt *Runtime) connect(ctx context.Context, cfg Config) error {
	var err error
	if cfg.Migrations != nil {
		if rt.Pool, err = pgutil.Connect(ctx, cfg.DatabaseURL); err != nil {
			return err
		}
		if err := pgutil.Migrate(ctx, rt.Pool, cfg.Migrations); err != nil {
			return err
		}
		rt.Ready["db"] = func(ctx context.Context) error { return rt.Pool.Ping(ctx) }
	}
	if rt.nc, rt.JS, err = events.Connect(ctx, cfg.NATSURL, cfg.Name); err != nil {
		return err
	}
	rt.Ready["nats"] = func(context.Context) error {
		if !rt.nc.IsConnected() {
			return fmt.Errorf("nats is %s", rt.nc.Status())
		}
		return nil
	}
	return events.EnsureStreams(ctx, rt.JS)
}

// Consume sends the events that match spec to h until Close.
func (rt *Runtime) Consume(ctx context.Context, spec events.ConsumerSpec, h events.Handler) error {
	stop, err := events.Consume(ctx, rt.JS, spec, h, rt.log)
	if err != nil {
		return err
	}
	rt.stops = append(rt.stops, stop)
	return nil
}

// Health returns the handler of /healthz and /readyz.
func (rt *Runtime) Health() http.Handler {
	return httpx.HealthMux(rt.Ready)
}

// Close stops the consumers, then closes the connections they use. Ending the
// context passed to Consume does not stop the subscription. Closing twice is a no-op.
func (rt *Runtime) Close() {
	for _, stop := range rt.stops {
		stop()
	}
	if rt.nc != nil {
		rt.nc.Close()
	}
	if rt.Pool != nil {
		rt.Pool.Close()
	}
}
