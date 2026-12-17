package events

import (
	"context"
	"log/slog"

	"github.com/nats-io/nats.go/jetstream"
)

// Outcome is the committed result of a saga step, ready to be announced.
type Outcome struct {
	Subject Subject
	Payload any
	Message string                // INFO line of the transition
	Attrs   []any                 // log attributes next to order_id
	Record  func(context.Context) // counts the transition; may be nil
}

// Announce publishes the stored outcome of a step that cause triggered. Call it
// after the commit. first reports whether this delivery stored the outcome; a
// redelivery only publishes it again.
//
// The transition is counted and logged before the publish: when the publish
// fails the event is redelivered with first=false, so doing it afterwards would
// lose the transition.
func Announce(ctx context.Context, js jetstream.JetStream, log *slog.Logger, cause Envelope, o Outcome, first bool) error {
	orderID := cause.OrderID.String()
	if first {
		if o.Record != nil {
			o.Record(ctx)
		}
		log.InfoContext(ctx, o.Message, append([]any{"order_id", orderID}, o.Attrs...)...)
	}
	out, err := New(o.Subject, cause.OrderID, o.Payload)
	if err != nil {
		return err
	}
	if err := Publish(ctx, js, out); err != nil {
		return err
	}
	if !first {
		log.DebugContext(ctx, "re-published stored outcome", "order_id", orderID, "subject", string(o.Subject))
	}
	return nil
}
