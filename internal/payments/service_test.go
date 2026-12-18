package payments_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"os"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/nats-io/nats.go/jetstream"
	"github.com/stretchr/testify/require"
	"go.opentelemetry.io/otel/attribute"
	sdkmetric "go.opentelemetry.io/otel/sdk/metric"

	"github.com/jmmorell/k8s-order-saga/internal/payments"
	"github.com/jmmorell/k8s-order-saga/internal/platform/events"
	"github.com/jmmorell/k8s-order-saga/internal/platform/logx"
	"github.com/jmmorell/k8s-order-saga/internal/platform/pgutil"
	"github.com/jmmorell/k8s-order-saga/internal/platform/telemetry/telemetrytest"
	"github.com/jmmorell/k8s-order-saga/internal/platform/testinfra"
)

func TestConfig_RejectsFailureRateOutOfRange(t *testing.T) {
	require.Error(t, payments.Config{FailureRate: 1.5}.Validate())
	require.Error(t, payments.Config{FailureRate: -0.1}.Validate())
	require.NoError(t, payments.Config{FailureRate: 0}.Validate())
	require.NoError(t, payments.Config{FailureRate: 1}.Validate())
}

func TestConfig_RejectsNegativeLatency(t *testing.T) {
	require.Error(t, payments.Config{Latency: -time.Millisecond}.Validate())
	require.NoError(t, payments.Config{Latency: 0}.Validate())
}

type env struct {
	pool *pgxpool.Pool
	js   jetstream.JetStream
}

func setup(t *testing.T) env {
	t.Helper()
	if testing.Short() {
		t.Skip("integration test")
	}
	ctx := context.Background()
	pool, err := pgutil.Connect(ctx, testinfra.Postgres(t, "payments")["payments"])
	require.NoError(t, err)
	t.Cleanup(pool.Close)
	require.NoError(t, pgutil.Migrate(ctx, pool, payments.Migrations()))

	nc, js, err := events.Connect(context.Background(), testinfra.NATS(t), "test")
	require.NoError(t, err)
	t.Cleanup(nc.Close)
	require.NoError(t, events.EnsureStreams(ctx, js))
	return env{pool: pool, js: js}
}

func (e env) service(rate float64) *payments.Service {
	return payments.NewService(e.pool, e.js, payments.Config{FailureRate: rate}, slog.New(slog.DiscardHandler))
}

func reserved(t *testing.T, orderID uuid.UUID, amount int64) events.Envelope {
	t.Helper()
	env, err := events.New(events.InventoryReserved, orderID, events.InventoryReservedPayload{
		Items: []events.Item{{SKU: "SKU-001", Qty: 2}}, AmountCents: amount,
	})
	require.NoError(t, err)
	return env
}

func (e env) payment(t *testing.T, orderID uuid.UUID) (status string, amount int64) {
	t.Helper()
	require.NoError(t, e.pool.QueryRow(context.Background(),
		`SELECT status, amount_cents FROM payments WHERE order_id=$1`, orderID).Scan(&status, &amount))
	return status, amount
}

func (e env) paymentCount(t *testing.T) int {
	t.Helper()
	var n int
	require.NoError(t, e.pool.QueryRow(context.Background(), `SELECT count(*) FROM payments`).Scan(&n))
	return n
}

// published returns the number of messages in PAYMENTS and the last envelope on subject.
func (e env) published(t *testing.T, subject events.Subject) (total uint64, last events.Envelope) {
	t.Helper()
	ctx := context.Background()
	s, err := e.js.Stream(ctx, "PAYMENTS")
	require.NoError(t, err)
	info, err := s.Info(ctx)
	require.NoError(t, err)
	if info.State.Msgs == 0 {
		return 0, events.Envelope{}
	}
	raw, err := s.GetLastMsgForSubject(ctx, string(subject))
	if errors.Is(err, jetstream.ErrMsgNotFound) {
		return info.State.Msgs, events.Envelope{}
	}
	require.NoError(t, err)
	require.NoError(t, json.Unmarshal(raw.Data, &last))
	return info.State.Msgs, last
}

func TestReserved_RateZeroSucceeds(t *testing.T) {
	e := setup(t)
	oid := uuid.New()
	require.NoError(t, e.service(0).HandleInventoryReserved(context.Background(), reserved(t, oid, 2000)))

	status, amount := e.payment(t, oid)
	require.Equal(t, "SUCCEEDED", status)
	require.EqualValues(t, 2000, amount)

	total, msg := e.published(t, events.PaymentSucceeded)
	require.EqualValues(t, 1, total)
	require.Equal(t, oid, msg.OrderID)
	var p events.PaymentSucceededPayload
	require.NoError(t, msg.Decode(&p))
	require.EqualValues(t, 2000, p.AmountCents)
	require.NotEqual(t, uuid.Nil, p.PaymentID)
}

func TestReserved_RateOneFails(t *testing.T) {
	e := setup(t)
	oid := uuid.New()
	require.NoError(t, e.service(1).HandleInventoryReserved(context.Background(), reserved(t, oid, 2000)))

	status, _ := e.payment(t, oid)
	require.Equal(t, "FAILED", status)

	total, msg := e.published(t, events.PaymentFailed)
	require.EqualValues(t, 1, total)
	var p events.PaymentFailedPayload
	require.NoError(t, msg.Decode(&p))
	require.Equal(t, events.ReasonDeclined, p.Reason)
}

func TestReserved_DuplicateDeliveryChargesOnce(t *testing.T) {
	e := setup(t)
	env := reserved(t, uuid.New(), 2000)
	svc := e.service(0)
	require.NoError(t, svc.HandleInventoryReserved(context.Background(), env))
	require.NoError(t, svc.HandleInventoryReserved(context.Background(), env))

	require.Equal(t, 1, e.paymentCount(t))
	total, _ := e.published(t, events.PaymentSucceeded)
	require.EqualValues(t, 1, total)
}

func TestReserved_StoredOutcomeWinsOnRedelivery(t *testing.T) {
	e := setup(t)
	oid := uuid.New()
	_, err := e.pool.Exec(context.Background(),
		`INSERT INTO payments (id, order_id, amount_cents, status, reason) VALUES ($1, $2, 2000, 'FAILED', 'declined')`,
		uuid.New(), oid)
	require.NoError(t, err)

	require.NoError(t, e.service(0).HandleInventoryReserved(context.Background(), reserved(t, oid, 2000)))

	status, _ := e.payment(t, oid)
	require.Equal(t, "FAILED", status)
	_, failed := e.published(t, events.PaymentFailed)
	require.Equal(t, oid, failed.OrderID)
	_, ok := e.published(t, events.PaymentSucceeded)
	require.Equal(t, uuid.Nil, ok.OrderID, "no payments.succeeded is published")
}

// The event is built from the stored row (ADR 0003), reason included.
func TestReserved_RedeliveryPublishesStoredReason(t *testing.T) {
	e := setup(t)
	oid := uuid.New()
	_, err := e.pool.Exec(context.Background(),
		`INSERT INTO payments (id, order_id, amount_cents, status, reason) VALUES ($1, $2, 2000, 'FAILED', 'card_expired')`,
		uuid.New(), oid)
	require.NoError(t, err)

	require.NoError(t, e.service(0).HandleInventoryReserved(context.Background(), reserved(t, oid, 2000)))

	_, msg := e.published(t, events.PaymentFailed)
	var p events.PaymentFailedPayload
	require.NoError(t, msg.Decode(&p))
	require.Equal(t, events.Reason("card_expired"), p.Reason)
}

func TestReserved_LatencyHonoursContext(t *testing.T) {
	e := setup(t)
	svc := payments.NewService(e.pool, e.js, payments.Config{Latency: time.Minute}, slog.New(slog.DiscardHandler))
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	err := svc.HandleInventoryReserved(ctx, reserved(t, uuid.New(), 2000))
	require.ErrorIs(t, err, context.DeadlineExceeded)
	require.Equal(t, 0, e.paymentCount(t))
}

// logLines parses the JSON lines written by a logx logger.
func logLines(t *testing.T, buf *bytes.Buffer) []map[string]any {
	t.Helper()
	var out []map[string]any
	for _, l := range bytes.Split(bytes.TrimSpace(buf.Bytes()), []byte("\n")) {
		if len(l) == 0 {
			continue
		}
		var m map[string]any
		require.NoError(t, json.Unmarshal(l, &m))
		out = append(out, m)
	}
	return out
}

// linesWith returns the lines with the given msg.
func linesWith(lines []map[string]any, msg string) []map[string]any {
	var out []map[string]any
	for _, l := range lines {
		if l["msg"] == msg {
			out = append(out, l)
		}
	}
	return out
}

func TestLogs_TransitionsAtInfoRedeliveryAtDebug(t *testing.T) {
	e := setup(t)
	ctx := context.Background()

	var okBuf bytes.Buffer
	ok := payments.NewService(e.pool, e.js, payments.Config{}, logx.NewWithWriter(&okBuf, "payments", "debug"))
	oid := uuid.New()
	in := reserved(t, oid, 2000)
	require.NoError(t, ok.HandleInventoryReserved(ctx, in))
	succ := linesWith(logLines(t, &okBuf), "payment succeeded")
	require.Len(t, succ, 1)
	require.Equal(t, "INFO", succ[0]["level"])
	require.Equal(t, oid.String(), succ[0]["order_id"])
	require.EqualValues(t, 2000, succ[0]["amount_cents"])
	require.NotEmpty(t, succ[0]["payment_id"])

	require.NoError(t, ok.HandleInventoryReserved(ctx, in))
	all := logLines(t, &okBuf)
	require.Len(t, linesWith(all, "payment succeeded"), 1)
	re := linesWith(all, "re-published stored outcome")
	require.Len(t, re, 1)
	require.Equal(t, "DEBUG", re[0]["level"])
	require.Equal(t, oid.String(), re[0]["order_id"])
	require.Equal(t, string(events.PaymentSucceeded), re[0]["subject"])

	var failBuf bytes.Buffer
	bad := payments.NewService(e.pool, e.js, payments.Config{FailureRate: 1}, logx.NewWithWriter(&failBuf, "payments", "debug"))
	fid := uuid.New()
	fin := reserved(t, fid, 500)
	require.NoError(t, bad.HandleInventoryReserved(ctx, fin))
	failed := linesWith(logLines(t, &failBuf), "payment failed")
	require.Len(t, failed, 1)
	require.Equal(t, "INFO", failed[0]["level"])
	require.Equal(t, fid.String(), failed[0]["order_id"])
	require.Equal(t, string(events.ReasonDeclined), failed[0]["reason"])

	require.NoError(t, bad.HandleInventoryReserved(ctx, fin))
	all = logLines(t, &failBuf)
	require.Len(t, linesWith(all, "payment failed"), 1)
	require.Len(t, linesWith(all, "re-published stored outcome"), 1)
}

func TestLogs_TransitionAtInfoEvenWhenPublishFails(t *testing.T) {
	e := setup(t)
	ctx := context.Background()
	nc, js, err := events.Connect(ctx, testinfra.NATS(t), "closed")
	require.NoError(t, err)
	nc.Close()

	var buf bytes.Buffer
	log := logx.NewWithWriter(&buf, "payments", "debug")
	in := reserved(t, uuid.New(), 2000)
	require.Error(t, payments.NewService(e.pool, js, payments.Config{}, log).HandleInventoryReserved(ctx, in), "publish must fail")
	require.Len(t, linesWith(logLines(t, &buf), "payment succeeded"), 1)

	require.NoError(t, payments.NewService(e.pool, e.js, payments.Config{}, log).HandleInventoryReserved(ctx, in), "redelivery")
	require.Len(t, linesWith(logLines(t, &buf), "payment succeeded"), 1, "redelivery does not log the transition again")
}

var reader *sdkmetric.ManualReader

func TestMain(m *testing.M) {
	reader = telemetrytest.NewReader()
	os.Exit(m.Run())
}

func TestPayments_RepublishDoesNotCount(t *testing.T) {
	e := setup(t)
	count := func(result string) int64 {
		return telemetrytest.Sum(t, reader, "saga.payments", attribute.String("result", result))
	}
	succeeded, failed := count("succeeded"), count("failed")

	env := reserved(t, uuid.New(), 2000)
	require.NoError(t, e.service(0).HandleInventoryReserved(context.Background(), env))
	require.NoError(t, e.service(0).HandleInventoryReserved(context.Background(), env))
	require.EqualValues(t, succeeded+1, count("succeeded"))
	require.EqualValues(t, failed, count("failed"))

	require.NoError(t, e.service(1).HandleInventoryReserved(context.Background(), reserved(t, uuid.New(), 2000)))
	require.EqualValues(t, failed+1, count("failed"))
}

func TestPayments_CountedEvenWhenPublishFails(t *testing.T) {
	e := setup(t)
	ctx := context.Background()
	count := func() int64 {
		return telemetrytest.Sum(t, reader, "saga.payments", attribute.String("result", "succeeded"))
	}
	before := count()

	nc, js, err := events.Connect(ctx, testinfra.NATS(t), "closed")
	require.NoError(t, err)
	nc.Close()
	broken := payments.NewService(e.pool, js, payments.Config{}, slog.New(slog.DiscardHandler))

	env := reserved(t, uuid.New(), 2000)
	require.Error(t, broken.HandleInventoryReserved(ctx, env), "publish must fail")
	require.EqualValues(t, before+1, count(), "the committed payment is counted before the publish")

	require.NoError(t, e.service(0).HandleInventoryReserved(ctx, env), "redelivery")
	require.EqualValues(t, before+1, count(), "redelivery does not count again")
}
