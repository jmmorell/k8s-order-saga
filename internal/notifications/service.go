// Package notifications emails the final result of each order.
//
// There is no database: delivery is at-least-once, so a redelivered event can
// send a duplicate email.
package notifications

import (
	"context"
	"fmt"
	"log/slog"
	"net"

	"github.com/jmmorell/k8s-order-saga/internal/platform/events"
	"github.com/jmmorell/k8s-order-saga/internal/platform/httpx"
	"github.com/jmmorell/k8s-order-saga/internal/platform/service"
)

// Config holds the settings of the notifications service.
type Config struct {
	HTTPAddr string
	// HTTPListener, when set, is served instead of HTTPAddr: tests pass one
	// opened on port 0, so no other process can take the port first.
	HTTPListener net.Listener
	NATSURL      string
	SMTPAddr     string
	From         string
}

// Service turns order outcome events into emails.
type Service struct {
	sender Sender
	log    *slog.Logger
}

// NewService builds a Service that sends through s.
func NewService(s Sender, log *slog.Logger) *Service {
	return &Service{sender: s, log: log}
}

// Handle emails the outcome carried by an orders.confirmed or orders.cancelled
// event. An undecodable payload is permanent; a send failure is retried.
func (s *Service) Handle(ctx context.Context, e events.Envelope) error {
	var to, subject, body string
	switch e.Type {
	case events.OrderConfirmed:
		var p events.OrderConfirmedPayload
		if err := e.Decode(&p); err != nil {
			return err
		}
		to = p.CustomerEmail
		subject = fmt.Sprintf("Order %s confirmed", e.OrderID)
		body = fmt.Sprintf("Your order %s is confirmed. Total: %d.%02d.\n",
			e.OrderID, p.AmountCents/100, p.AmountCents%100)
	case events.OrderCancelled:
		var p events.OrderCancelledPayload
		if err := e.Decode(&p); err != nil {
			return err
		}
		to = p.CustomerEmail
		subject = fmt.Sprintf("Order %s cancelled (%s)", e.OrderID, p.Reason)
		body = fmt.Sprintf("Your order %s was cancelled. Reason: %s.\n", e.OrderID, p.Reason)
	default:
		return fmt.Errorf("notifications: unexpected event type %q: %w", e.Type, events.ErrPermanent)
	}

	if err := s.sender.Send(ctx, to, subject, body); err != nil {
		return fmt.Errorf("send email for order %s: %w", e.OrderID, err)
	}
	s.log.InfoContext(ctx, "email sent", "order_id", e.OrderID, "subject", subject)
	return nil
}

// Run starts the service and blocks until ctx ends.
func Run(ctx context.Context, cfg Config, log *slog.Logger) error {
	rt, err := service.Start(ctx, service.Config{Name: "notifications", NATSURL: cfg.NATSURL}, log)
	if err != nil {
		return err
	}
	defer rt.Close()

	svc := NewService(NewSMTPSender(cfg.SMTPAddr, cfg.From), log)
	if err := rt.Consume(ctx,
		events.ConsumerSpec{Stream: events.StreamOrders, Durable: "notifications",
			Subjects: []events.Subject{events.OrderConfirmed, events.OrderCancelled}},
		svc.Handle); err != nil {
		return err
	}
	h := rt.Health()
	if cfg.HTTPListener != nil {
		return httpx.ServeOn(ctx, cfg.HTTPListener, h, log)
	}
	return httpx.Serve(ctx, cfg.HTTPAddr, h, log)
}
