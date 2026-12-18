package orders

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/jmmorell/k8s-order-saga/internal/platform/events"
	"github.com/jmmorell/k8s-order-saga/internal/platform/pgutil"
)

// result is the part of an order that closing it reads and writes.
type result struct {
	status Status
	reason events.Reason
	email  string
	amount *int64 // set once the order is CONFIRMED
}

// HandleResult closes a pending order from an inventory or payment result,
// then publishes the stored outcome. A redelivery or a late result for an
// already closed order keeps the first outcome and publishes it again.
func (s *Service) HandleResult(ctx context.Context, e events.Envelope) error {
	var (
		r      result
		closed bool // this call moved the order out of PENDING
		took   time.Duration
	)
	err := pgutil.InTx(ctx, s.pool, func(tx pgx.Tx) error {
		var err error
		if r, err = lockResult(ctx, tx, e.OrderID); err != nil {
			return err
		}
		if r.status != StatusPending {
			return nil
		}
		if err := r.apply(e); err != nil {
			return err
		}
		if took, err = storeResult(ctx, tx, e.OrderID, r); err != nil {
			return err
		}
		closed = true
		return nil
	})
	if err != nil {
		return err
	}
	return events.Announce(ctx, s.js, s.log, e, r.outcome(took), closed)
}

// lockResult loads and locks the order; an unknown order is a permanent error.
func lockResult(ctx context.Context, tx pgx.Tx, orderID uuid.UUID) (result, error) {
	var (
		r      result
		reason *events.Reason
	)
	err := tx.QueryRow(ctx,
		`SELECT status, reason, customer_email, amount_cents FROM orders WHERE id = $1 FOR UPDATE`, orderID).
		Scan(&r.status, &reason, &r.email, &r.amount)
	if errors.Is(err, pgx.ErrNoRows) {
		return result{}, fmt.Errorf("order %s not found: %w", orderID, events.ErrPermanent)
	}
	if err != nil {
		return result{}, fmt.Errorf("read order: %w", err)
	}
	if reason != nil {
		r.reason = *reason
	}
	return r, nil
}

// apply moves a pending order to the final state that the event decides.
func (r *result) apply(e events.Envelope) error {
	switch e.Type {
	case events.InventoryRejected:
		var p events.InventoryRejectedPayload
		if err := e.Decode(&p); err != nil {
			return err
		}
		r.status, r.reason = StatusCancelled, p.Reason
	case events.PaymentFailed:
		r.status, r.reason = StatusCancelled, events.ReasonPaymentFailed
	case events.PaymentSucceeded:
		var p events.PaymentSucceededPayload
		if err := e.Decode(&p); err != nil {
			return err
		}
		r.status, r.amount = StatusConfirmed, &p.AmountCents
	default:
		return fmt.Errorf("unexpected event %s: %w", e.Type, events.ErrPermanent)
	}
	return nil
}

// storeResult writes the final state and returns the time since the order was
// created, computed by the database: now() is not subject to clock skew between pods.
func storeResult(ctx context.Context, tx pgx.Tx, orderID uuid.UUID, r result) (time.Duration, error) {
	var seconds float64
	if err := tx.QueryRow(ctx,
		`UPDATE orders SET status = $2, reason = NULLIF($3, ''), amount_cents = $4, updated_at = now() WHERE id = $1
		 RETURNING extract(epoch FROM now() - created_at)::float8`,
		orderID, r.status, r.reason, r.amount).Scan(&seconds); err != nil {
		return 0, fmt.Errorf("update order: %w", err)
	}
	return time.Duration(seconds * float64(time.Second)), nil
}

// outcome returns the event, log line and metric that announce the closed
// order. took only reaches the metric.
func (r result) outcome(took time.Duration) events.Outcome {
	record := func(ctx context.Context) { recordCompleted(ctx, r.status, r.reason, took) }
	if r.status == StatusConfirmed {
		return events.Outcome{
			Subject: events.OrderConfirmed,
			Payload: events.OrderConfirmedPayload{CustomerEmail: r.email, AmountCents: *r.amount},
			Message: "order confirmed",
			Attrs:   []any{"amount_cents", *r.amount},
			Record:  record,
		}
	}
	return events.Outcome{
		Subject: events.OrderCancelled,
		Payload: events.OrderCancelledPayload{CustomerEmail: r.email, Reason: r.reason},
		Message: "order cancelled",
		Attrs:   []any{"reason", r.reason},
		Record:  record,
	}
}
