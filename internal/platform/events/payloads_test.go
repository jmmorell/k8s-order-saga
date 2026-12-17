package events_test

import (
	"math"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/jmmorell/k8s-order-saga/internal/platform/events"
)

func items(n int, it events.Item) []events.Item {
	out := make([]events.Item, n)
	for i := range out {
		out[i] = it
	}
	return out
}

func TestValidateItems(t *testing.T) {
	ok := events.Item{SKU: "SKU-001", Qty: 1}
	const (
		badCount = "items must have between 1 and 20 entries"
		badQty   = "item qty must be between 1 and 100"
	)
	for name, tc := range map[string]struct {
		items []events.Item
		want  string // empty: valid
	}{
		"one item":          {items(1, ok), ""},
		"20 items":          {items(20, ok), ""},
		"quantity 100":      {[]events.Item{{SKU: "SKU-001", Qty: 100}}, ""},
		"repeated sku":      {items(2, ok), ""},
		"no items":          {nil, badCount},
		"21 items":          {items(21, ok), badCount},
		"quantity 0":        {[]events.Item{{SKU: "SKU-001", Qty: 0}}, badQty},
		"negative quantity": {[]events.Item{{SKU: "SKU-001", Qty: -5}}, badQty},
		"quantity 101":      {[]events.Item{{SKU: "SKU-001", Qty: 101}}, badQty},
		"huge quantity":     {[]events.Item{{SKU: "SKU-001", Qty: math.MaxInt}}, badQty},
		"empty sku":         {[]events.Item{{SKU: "", Qty: 1}}, "item sku must not be empty"},
		"nul in sku":        {[]events.Item{{SKU: "SKU\x00-1", Qty: 1}}, "item sku must not contain NUL"},
		"second item bad":   {[]events.Item{ok, {SKU: "SKU-002", Qty: 0}}, badQty},
	} {
		t.Run(name, func(t *testing.T) {
			err := events.ValidateItems(tc.items)
			if tc.want == "" {
				require.NoError(t, err)
				return
			}
			require.EqualError(t, err, tc.want)
		})
	}
}
