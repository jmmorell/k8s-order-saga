// Package orders exposes the HTTP API that creates orders and closes them when the saga result arrives.
package orders

import (
	"context"
	"embed"
	"io/fs"
	"log/slog"
	"net"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/nats-io/nats.go/jetstream"

	"github.com/jmmorell/k8s-order-saga/internal/platform/events"
	"github.com/jmmorell/k8s-order-saga/internal/platform/httpx"
	"github.com/jmmorell/k8s-order-saga/internal/platform/service"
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

// Status is the state of an order.
type Status string

const (
	StatusPending   Status = "PENDING"
	StatusConfirmed Status = "CONFIRMED"
	StatusCancelled Status = "CANCELLED"
)

// Order is an order as returned by the API.
type Order struct {
	ID            uuid.UUID     `json:"id"`
	Status        Status        `json:"status"`
	Reason        events.Reason `json:"reason,omitempty"`
	CustomerEmail string        `json:"customer_email"`
	Items         []events.Item `json:"items"`
	AmountCents   *int64        `json:"amount_cents,omitempty"`
	CreatedAt     time.Time     `json:"created_at"`
	UpdatedAt     time.Time     `json:"updated_at"`
}

// Config holds the settings of the orders service.
type Config struct {
	HTTPAddr string
	// HTTPListener, when set, is served instead of HTTPAddr: tests pass one
	// opened on port 0, so no other process can take the port first.
	HTTPListener net.Listener
	DatabaseURL  string
	NATSURL      string
}

// Service holds the orders handlers.
type Service struct {
	pool *pgxpool.Pool
	js   jetstream.JetStream
	log  *slog.Logger
}

// NewService builds a Service on an already migrated pool.
func NewService(pool *pgxpool.Pool, js jetstream.JetStream, log *slog.Logger) *Service {
	return &Service{pool: pool, js: js, log: log}
}

// Run starts the service and blocks until ctx ends.
func Run(ctx context.Context, cfg Config, log *slog.Logger) error {
	rt, err := service.Start(ctx, service.Config{
		Name: "orders", NATSURL: cfg.NATSURL, DatabaseURL: cfg.DatabaseURL, Migrations: Migrations(),
	}, log)
	if err != nil {
		return err
	}
	defer rt.Close()

	svc := NewService(rt.Pool, rt.JS, log)
	unregister, err := svc.RegisterMetrics()
	if err != nil {
		return err
	}
	defer func() { _ = unregister() }()
	for _, spec := range []events.ConsumerSpec{
		{Stream: events.StreamInventory, Durable: "orders", Subjects: []events.Subject{events.InventoryRejected}},
		{Stream: events.StreamPayments, Durable: "orders", Subjects: []events.Subject{events.PaymentSucceeded, events.PaymentFailed}},
	} {
		if err := rt.Consume(ctx, spec, svc.HandleResult); err != nil {
			return err
		}
	}

	h := newRootMux(rt.Health(), svc.Routes())
	if cfg.HTTPListener != nil {
		return httpx.ServeOn(ctx, cfg.HTTPListener, h, log)
	}
	return httpx.Serve(ctx, cfg.HTTPAddr, h, log)
}
