// Package sagatest holds what the integration tests of the saga services share:
// a database and broker ready to use, and helpers to build and read events and
// log lines. The containers themselves come from testinfra.
package sagatest

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/nats-io/nats.go/jetstream"
	"github.com/stretchr/testify/require"

	"github.com/jmmorell/k8s-order-saga/internal/platform/events"
	"github.com/jmmorell/k8s-order-saga/internal/platform/pgutil"
	"github.com/jmmorell/k8s-order-saga/internal/platform/testinfra"
)

// Start returns a migrated database named db and a NATS connection with every
// stream created, both in containers of their own. It skips the test under -short.
func Start(t *testing.T, db string, migrations fs.FS) (*pgxpool.Pool, jetstream.JetStream) {
	t.Helper()
	if testing.Short() {
		t.Skip("integration test")
	}
	ctx := context.Background()
	pool, err := pgutil.Connect(ctx, testinfra.Postgres(t, db)[db])
	require.NoError(t, err)
	t.Cleanup(pool.Close)
	require.NoError(t, pgutil.Migrate(ctx, pool, migrations))

	nc, js, err := events.Connect(ctx, testinfra.NATS(t), "test")
	require.NoError(t, err)
	t.Cleanup(nc.Close)
	require.NoError(t, events.EnsureStreams(ctx, js))
	return pool, js
}

// Event returns a new envelope for the order.
func Event(t *testing.T, subject events.Subject, orderID uuid.UUID, payload any) events.Envelope {
	t.Helper()
	e, err := events.New(subject, orderID, payload)
	require.NoError(t, err)
	return e
}

// Published returns the number of messages in stream, whatever their subject,
// and the last envelope on subject, which is zero when there is none.
func Published(t *testing.T, js jetstream.JetStream, stream events.Stream, subject events.Subject) (total uint64, last events.Envelope) {
	t.Helper()
	ctx := context.Background()
	s, err := js.Stream(ctx, string(stream))
	require.NoError(t, err)
	info, err := s.Info(ctx)
	require.NoError(t, err)
	raw, err := s.GetLastMsgForSubject(ctx, string(subject))
	if errors.Is(err, jetstream.ErrMsgNotFound) {
		return info.State.Msgs, events.Envelope{}
	}
	require.NoError(t, err)
	require.NoError(t, json.Unmarshal(raw.Data, &last))
	return info.State.Msgs, last
}

// LogLines returns the JSON log lines in buf whose msg is msg, in order.
func LogLines(t *testing.T, buf *bytes.Buffer, msg string) []map[string]any {
	t.Helper()
	var out []map[string]any
	for l := range bytes.Lines(buf.Bytes()) {
		var m map[string]any
		require.NoError(t, json.Unmarshal(l, &m))
		if m["msg"] == msg {
			out = append(out, m)
		}
	}
	return out
}
