// Package payments simulates charging an order once its stock is reserved.
package payments

import (
	"context"
	"embed"
	"fmt"
	"io/fs"
	"log/slog"
	"math/rand/v2"
	"net"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/nats-io/nats.go/jetstream"

	"github.com/jmmorell/k8s-order-saga/internal/platform/events"
	"github.com/jmmorell/k8s-order-saga/internal/platform/httpx"
	"github.com/jmmorell/k8s-order-saga/internal/platform/pgutil"
	"github.com/jmmorell/k8s-order-saga/internal/platform/service"
)

// status is the outcome of a charge, as stored in payments.status.
type status string

const (
	statusSucceeded status = "SUCCEEDED"
	statusFailed    status = "FAILED"
)

//go:embed migrations/*.sql
var migrationFiles embed.FS

// Migrations returns the service's embedded SQL migrations at the root of the FS.
func Migrations() fs.FS {
	sub, err := fs.Sub(migrationFiles, "migrations")
	if err != nil {
		panic(err) // the path is a constant that exists at build time
	}
	return sub
}

// Config holds the settings of the payments service.
type Config struct {
	HTTPAddr string
	// HTTPListener, when set, is served instead of HTTPAddr: tests pass one
	// opened on port 0, so no other process can take the port first.
	HTTPListener net.Listener
	DatabaseURL  string
	NATSURL      string
	FailureRate  float64       // probability in [0,1] that a charge is declined
	Latency      time.Duration // simulated time a charge takes
}

// Validate reports whether the simulation settings are usable.
func (c Config) Validate() error {
	if c.FailureRate < 0 || c.FailureRate > 1 {
		return fmt.Errorf("payments: failure rate %v is outside [0,1]", c.FailureRate)
	}
	if c.Latency < 0 {
		return fmt.Errorf("payments: latency %v is negative", c.Latency)
	}
	return nil
}

// Service holds the payments handlers.
type Service struct {
	pool *pgxpool.Pool
	js   jetstream.JetStream
	cfg  Config
	log  *slog.Logger
}

// NewService builds a Service on an already migrated pool.
func NewService(pool *pgxpool.Pool, js jetstream.JetStream, cfg Config, log *slog.Logger) *Service {
	return &Service{pool: pool, js: js, cfg: cfg, log: log}
}

type payment struct {
	ID          uuid.UUID
	AmountCents int64
	Status      status
	Reason      events.Reason // why the charge failed; empty when it succeeded
}

// HandleInventoryReserved charges the order once and publishes the stored
// outcome. A redelivery keeps the first outcome and publishes it again.
func (s *Service) HandleInventoryReserved(ctx context.Context, e events.Envelope) error {
	var in events.InventoryReservedPayload
	if err := e.Decode(&in); err != nil {
		return err
	}

	// Simulated gateway latency, outside any transaction.
	if s.cfg.Latency > 0 {
		t := time.NewTimer(s.cfg.Latency)
		defer t.Stop()
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-t.C:
		}
	}

	status, reason := statusSucceeded, events.Reason("")
	if rand.Float64() < s.cfg.FailureRate {
		status, reason = statusFailed, events.ReasonDeclined
	}

	var (
		p       payment
		created bool // this call stored the payment
	)
	err := pgutil.InTx(ctx, s.pool, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx,
			`INSERT INTO payments (id, order_id, amount_cents, status, reason)
			 VALUES ($1, $2, $3, $4, NULLIF($5, ''))
			 ON CONFLICT (order_id) DO NOTHING`,
			uuid.New(), e.OrderID, in.AmountCents, status, reason)
		if err != nil {
			return fmt.Errorf("insert payment: %w", err)
		}
		created = tag.RowsAffected() == 1
		if err := tx.QueryRow(ctx,
			`SELECT id, amount_cents, status, COALESCE(reason, '') FROM payments WHERE order_id = $1`, e.OrderID).
			Scan(&p.ID, &p.AmountCents, &p.Status, &p.Reason); err != nil {
			return fmt.Errorf("read payment: %w", err)
		}
		return nil
	})
	if err != nil {
		return err
	}

	return events.Announce(ctx, s.js, s.log, e, p.outcome(), created)
}

// outcome returns the event, log line and metric that announce the stored payment.
func (p payment) outcome() events.Outcome {
	if p.Status == statusSucceeded {
		return events.Outcome{
			Subject: events.PaymentSucceeded,
			Payload: events.PaymentSucceededPayload{PaymentID: p.ID, AmountCents: p.AmountCents},
			Message: "payment succeeded",
			Attrs:   []any{"payment_id", p.ID.String(), "amount_cents", p.AmountCents},
			Record:  func(ctx context.Context) { recordPayment(ctx, "succeeded") },
		}
	}
	return events.Outcome{
		Subject: events.PaymentFailed,
		Payload: events.PaymentFailedPayload{Reason: p.Reason},
		Message: "payment failed",
		Attrs:   []any{"reason", p.Reason},
		Record:  func(ctx context.Context) { recordPayment(ctx, "failed") },
	}
}

// Run starts the service and blocks until ctx ends.
func Run(ctx context.Context, cfg Config, log *slog.Logger) error {
	if err := cfg.Validate(); err != nil {
		return err
	}
	rt, err := service.Start(ctx, service.Config{
		Name: "payments", NATSURL: cfg.NATSURL, DatabaseURL: cfg.DatabaseURL, Migrations: Migrations(),
	}, log)
	if err != nil {
		return err
	}
	defer rt.Close()

	svc := NewService(rt.Pool, rt.JS, cfg, log)
	if err := rt.Consume(ctx,
		events.ConsumerSpec{Stream: events.StreamInventory, Durable: "payments", Subjects: []events.Subject{events.InventoryReserved}},
		svc.HandleInventoryReserved); err != nil {
		return err
	}
	h := rt.Health()
	if cfg.HTTPListener != nil {
		return httpx.ServeOn(ctx, cfg.HTTPListener, h, log)
	}
	return httpx.Serve(ctx, cfg.HTTPAddr, h, log)
}
