package service_test

import (
	"context"
	"errors"
	"log/slog"
	"net/http/httptest"
	"testing"
	"testing/fstest"
	"time"

	"github.com/google/uuid"
	"github.com/stretchr/testify/require"

	"github.com/jmmorell/k8s-order-saga/internal/platform/events"
	"github.com/jmmorell/k8s-order-saga/internal/platform/service"
	"github.com/jmmorell/k8s-order-saga/internal/platform/testinfra"
)

var migrations = fstest.MapFS{
	"00001_things.sql": {Data: []byte("-- +goose Up\nCREATE TABLE things (n int);\n")},
}

func start(t *testing.T, cfg service.Config) *service.Runtime {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	rt, err := service.Start(ctx, cfg, slog.New(slog.DiscardHandler))
	require.NoError(t, err)
	return rt
}

func readyz(rt *service.Runtime) (int, string) {
	rec := httptest.NewRecorder()
	rt.Health().ServeHTTP(rec, httptest.NewRequest("GET", "/readyz", nil))
	return rec.Code, rec.Body.String()
}

func TestStart_WithDatabase(t *testing.T) {
	if testing.Short() {
		t.Skip("integration test")
	}
	rt := start(t, service.Config{
		Name:        "test",
		NATSURL:     testinfra.NATS(t),
		DatabaseURL: testinfra.Postgres(t, "app")["app"],
		Migrations:  migrations,
	})
	defer rt.Close()

	var n int
	require.NoError(t, rt.Pool.QueryRow(context.Background(), `SELECT count(*) FROM things`).Scan(&n), "migrations are applied")
	_, err := rt.JS.Stream(context.Background(), "ORDERS")
	require.NoError(t, err, "streams exist")
	code, body := readyz(rt)
	require.Equal(t, 200, code, body)

	// A service can replace a check with a stricter one.
	ping := rt.Ready["db"]
	rt.Ready["db"] = func(context.Context) error { return errors.New("down") }
	code, body = readyz(rt)
	require.Equal(t, 503, code)
	require.JSONEq(t, `{"status":"unavailable","failed":["db"]}`, body)
	rt.Ready["db"] = ping

	rt.Close()
	code, body = readyz(rt)
	require.Equal(t, 503, code)
	require.JSONEq(t, `{"status":"unavailable","failed":["db","nats"]}`, body, "both connections are closed")
}

func TestStart_WithoutDatabaseConsumesEvents(t *testing.T) {
	if testing.Short() {
		t.Skip("integration test")
	}
	rt := start(t, service.Config{Name: "test", NATSURL: testinfra.NATS(t)})
	defer rt.Close()
	require.Nil(t, rt.Pool)
	require.Len(t, rt.Ready, 1, "only nats is checked")

	ctx := context.Background()
	got := make(chan uuid.UUID, 1)
	require.NoError(t, rt.Consume(ctx,
		events.ConsumerSpec{Stream: "ORDERS", Durable: "test", Subjects: []events.Subject{events.OrderCreated}},
		func(_ context.Context, e events.Envelope) error { got <- e.OrderID; return nil }))

	id := uuid.New()
	e, err := events.New(events.OrderCreated, id, events.OrderCreatedPayload{})
	require.NoError(t, err)
	require.NoError(t, events.Publish(ctx, rt.JS, e))
	select {
	case o := <-got:
		require.Equal(t, id, o)
	case <-time.After(10 * time.Second):
		t.Fatal("the event never reached the handler")
	}
}

func TestStart_GivesUpWhenContextEnds(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	rt, err := service.Start(ctx, service.Config{Name: "test", NATSURL: "nats://127.0.0.1:1"}, slog.New(slog.DiscardHandler))
	require.ErrorIs(t, err, context.DeadlineExceeded)
	require.Nil(t, rt)
}
