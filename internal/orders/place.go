package orders

import (
	"context"
	"encoding/json"
	"fmt"

	"github.com/google/uuid"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/trace"

	"github.com/jmmorell/k8s-order-saga/internal/platform/events"
)

// InvalidOrderError reports why a request cannot become an order. Its text is
// meant for the client.
type InvalidOrderError struct{ Err error }

func (e *InvalidOrderError) Error() string { return e.Err.Error() }
func (e *InvalidOrderError) Unwrap() error { return e.Err }

// Place starts the saga for req: it stores the order as PENDING and publishes
// orders.created. If the event cannot be published it deletes the order again,
// since without the event nothing would ever move it out of PENDING.
//
// It returns an *InvalidOrderError when req fails Validate; any other error
// means the database or the broker is unavailable, and is already logged.
func (s *Service) Place(ctx context.Context, req CreateOrderRequest) (uuid.UUID, error) {
	if err := Validate(req); err != nil {
		return uuid.Nil, &InvalidOrderError{Err: err}
	}

	id := uuid.New()
	trace.SpanFromContext(ctx).SetAttributes(attribute.String("order.id", id.String()))
	items, err := json.Marshal(req.Items)
	if err != nil {
		return uuid.Nil, s.logged(ctx, "marshal items", err)
	}
	if _, err := s.pool.Exec(ctx,
		`INSERT INTO orders (id, customer_email, items, status) VALUES ($1, $2, $3, $4)`,
		id, req.CustomerEmail, items, StatusPending); err != nil {
		return uuid.Nil, s.logged(ctx, "insert order", err)
	}

	if err := s.publishCreated(ctx, id, req); err != nil {
		if _, derr := s.pool.Exec(context.WithoutCancel(ctx), `DELETE FROM orders WHERE id = $1`, id); derr != nil {
			s.log.ErrorContext(ctx, "delete order after failed publish", "error", derr, "order_id", id)
		}
		return uuid.Nil, s.logged(ctx, "publish orders.created", err)
	}

	createdCounter.Add(ctx, 1)
	s.log.InfoContext(ctx, "order created", "order_id", id.String(), "items", len(req.Items))
	return id, nil
}

func (s *Service) publishCreated(ctx context.Context, id uuid.UUID, req CreateOrderRequest) error {
	out, err := events.New(events.OrderCreated, id,
		events.OrderCreatedPayload{CustomerEmail: req.CustomerEmail, Items: req.Items})
	if err != nil {
		return err
	}
	// Detached from the caller: a client that disconnects mid-publish must not
	// leave us unsure whether the broker accepted the event before we delete the order.
	pubCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), publishTimeout)
	defer cancel()
	return events.Publish(pubCtx, s.js, out)
}

// logged logs err under msg, the step that failed, and returns it with that step
// in front. The msg values are the ones dashboards and drill notes search for.
func (s *Service) logged(ctx context.Context, msg string, err error) error {
	s.log.ErrorContext(ctx, msg, "error", err)
	return fmt.Errorf("%s: %w", msg, err)
}
