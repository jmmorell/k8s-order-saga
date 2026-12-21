package orders_test

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/jmmorell/k8s-order-saga/internal/orders"
	"github.com/jmmorell/k8s-order-saga/internal/platform/events"
	"github.com/jmmorell/k8s-order-saga/internal/platform/testinfra"
)

var validRequest = orders.CreateOrderRequest{
	CustomerEmail: "a@b.c",
	Items:         []events.Item{{SKU: "SKU-001", Qty: 2}},
}

func TestPlace_StoresPendingOrderAndPublishesCreated(t *testing.T) {
	e := setup(t)
	ctx := context.Background()

	id, err := e.svc.Place(ctx, validRequest)
	require.NoError(t, err)

	var status string
	require.NoError(t, e.pool.QueryRow(ctx, `SELECT status FROM orders WHERE id = $1`, id).Scan(&status))
	require.Equal(t, "PENDING", status)

	s, err := e.js.Stream(ctx, string(events.StreamOrders))
	require.NoError(t, err)
	raw, err := s.GetLastMsgForSubject(ctx, string(events.OrderCreated))
	require.NoError(t, err)
	var env events.Envelope
	require.NoError(t, json.Unmarshal(raw.Data, &env))
	require.Equal(t, id, env.OrderID)
	var p events.OrderCreatedPayload
	require.NoError(t, env.Decode(&p))
	require.Equal(t, validRequest.CustomerEmail, p.CustomerEmail)
	require.Equal(t, validRequest.Items, p.Items)
}

func TestPlace_InvalidRequestIsRejectedAndNothingIsStored(t *testing.T) {
	e := setup(t)
	req := orders.CreateOrderRequest{CustomerEmail: "nope", Items: validRequest.Items}

	_, err := e.svc.Place(context.Background(), req)

	var invalid *orders.InvalidOrderError
	require.ErrorAs(t, err, &invalid)
	require.EqualError(t, err, "customer_email must contain @") // clients see this text
	require.Equal(t, 0, e.orderCount(t))
	require.EqualValues(t, 0, e.streamMsgs(t, string(events.StreamOrders)))
}

// Without the orders.created event the saga never starts, so no PENDING order may stay.
func TestPlace_FailedPublishLeavesNoOrder(t *testing.T) {
	e := setup(t)
	nc, js, err := events.Connect(context.Background(), testinfra.NATS(t), "closed")
	require.NoError(t, err)
	nc.Close()
	svc := orders.NewService(e.pool, js, slog.New(slog.DiscardHandler))

	_, err = svc.Place(context.Background(), validRequest)

	require.Error(t, err)
	var invalid *orders.InvalidOrderError
	require.False(t, errors.As(err, &invalid), "a broker failure is not the client's fault")
	require.Equal(t, 0, e.orderCount(t))
}
