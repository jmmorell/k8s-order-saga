package events

import (
	"context"
	"fmt"
	"time"

	"github.com/nats-io/nats.go/jetstream"
)

// Per-stream size caps. The JetStream file store is a 1Gi PVC (deploy/local/values/nats.yaml;
// deploy/gcp has no nats override, so GKE uses the same size) and the server's max_storage is
// 1073741824 bytes. Without MaxBytes, loadgen at ~2 orders/s filled the store in ~3.5 days and
// every publish failed with 503 "insufficient resources" (docs/evidence/drills/jetstream-full/).
// The caps sum to 700 MiB, leaving ~30 % of the store as headroom; raise them together with the
// PVC. MaxAge stays as an upper bound on retention.
const (
	sagaStreamMaxBytes = 200 << 20 // ORDERS, INVENTORY, PAYMENTS
	// DLQ discards old too: a full DLQ must not block dead-lettering. Nothing alerts on the DLQ's
	// size; EventsDeadLettered (saga.rules.yaml) fires on each new dead letter, so a dead letter
	// is announced long before it can age out of a 100 MiB stream.
	dlqMaxBytes = 100 << 20
)

// Stream is the name of a JetStream stream.
type Stream string

const (
	StreamOrders    Stream = "ORDERS"    // orders.*
	StreamInventory Stream = "INVENTORY" // inventory.*
	StreamPayments  Stream = "PAYMENTS"  // payments.*
	StreamDLQ       Stream = "DLQ"       // dlq.>
)

var streams = []jetstream.StreamConfig{
	{Name: string(StreamOrders), Subjects: []string{"orders.*"}, MaxBytes: sagaStreamMaxBytes},
	{Name: string(StreamInventory), Subjects: []string{"inventory.*"}, MaxBytes: sagaStreamMaxBytes},
	{Name: string(StreamPayments), Subjects: []string{"payments.*"}, MaxBytes: sagaStreamMaxBytes},
	{Name: string(StreamDLQ), Subjects: []string{"dlq.>"}, MaxBytes: dlqMaxBytes},
}

// EnsureStreams creates or updates the four streams. It is idempotent, so
// every service can call it at startup.
//
// Upgrade hazard: CreateOrUpdateStream applies this version's config, so during a rollout a
// pod still on an older image that restarts sets the streams back to its own limits (no
// MaxBytes). The caps hold once all five services run an image with them.
func EnsureStreams(ctx context.Context, js jetstream.JetStream) error {
	for _, cfg := range streams {
		cfg.Storage = jetstream.FileStorage
		cfg.MaxAge = 7 * 24 * time.Hour
		cfg.Discard = jetstream.DiscardOld
		cfg.Duplicates = 2 * time.Minute
		if _, err := js.CreateOrUpdateStream(ctx, cfg); err != nil {
			return fmt.Errorf("ensure stream %s: %w", cfg.Name, err)
		}
	}
	return nil
}
