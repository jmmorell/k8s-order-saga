package events_test

import (
	"context"
	"testing"
	"time"

	"github.com/nats-io/nats.go/jetstream"
	"github.com/stretchr/testify/require"

	"github.com/jmmorell/k8s-order-saga/internal/platform/events"
	"github.com/jmmorell/k8s-order-saga/internal/platform/testinfra"
)

// jetStreamStore is the JetStream file store: the 1Gi PVC of deploy/local/values/nats.yaml.
const jetStreamStore = 1 << 30

var wantMaxBytes = map[string]int64{
	"ORDERS":    200 << 20,
	"INVENTORY": 200 << 20,
	"PAYMENTS":  200 << 20,
	"DLQ":       100 << 20,
}

func assertStreamLimits(t *testing.T, js jetstream.JetStream) {
	t.Helper()
	ctx := context.Background()
	var sum int64
	for name, want := range wantMaxBytes {
		s, err := js.Stream(ctx, name)
		require.NoError(t, err)
		cfg := s.CachedInfo().Config
		require.Equal(t, want, cfg.MaxBytes, "stream %s MaxBytes", name)
		require.Equal(t, jetstream.DiscardOld, cfg.Discard, "stream %s Discard", name)
		require.Equal(t, 7*24*time.Hour, cfg.MaxAge, "stream %s MaxAge", name)
		sum += cfg.MaxBytes
	}
	require.Less(t, sum, int64(jetStreamStore), "the streams together must fit in the JetStream store")
}

func TestEnsureStreams_CapsEveryStreamBySizeAndDiscardsOld(t *testing.T) {
	_, js := setup(t)
	assertStreamLimits(t, js)
}

// The upgrade path: streams created by an older version without MaxBytes must get the caps.
func TestEnsureStreams_AppliesTheCapsToExistingUncappedStreams(t *testing.T) {
	if testing.Short() {
		t.Skip()
	}
	nc, js, err := events.Connect(context.Background(), testinfra.NATS(t), "test")
	require.NoError(t, err)
	t.Cleanup(nc.Close)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	subjects := map[string]string{"ORDERS": "orders.*", "INVENTORY": "inventory.*", "PAYMENTS": "payments.*", "DLQ": "dlq.>"}
	for name, subject := range subjects {
		_, err := js.CreateStream(ctx, jetstream.StreamConfig{
			Name: name, Subjects: []string{subject}, Storage: jetstream.FileStorage,
			MaxAge: 7 * 24 * time.Hour, Duplicates: 2 * time.Minute,
		})
		require.NoError(t, err)
		s, err := js.Stream(ctx, name)
		require.NoError(t, err)
		require.Equal(t, int64(-1), s.CachedInfo().Config.MaxBytes, "precondition: %s uncapped", name)
	}

	require.NoError(t, events.EnsureStreams(ctx, js))
	assertStreamLimits(t, js)
}
