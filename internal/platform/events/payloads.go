package events

import (
	"errors"
	"fmt"
	"strings"

	"github.com/google/uuid"
)

// Reason says why an order was rejected, failed or cancelled.
type Reason string

const (
	ReasonOutOfStock    Reason = "out_of_stock"   // inventory.rejected, orders.cancelled
	ReasonUnknownSKU    Reason = "unknown_sku"    // inventory.rejected, orders.cancelled
	ReasonPaymentFailed Reason = "payment_failed" // orders.cancelled
	ReasonDeclined      Reason = "declined"       // payments.failed
)

// Limits of an order, enforced by ValidateItems.
const (
	maxItems = 20
	maxQty   = 100
)

type Item struct {
	SKU string `json:"sku"`
	Qty int    `json:"qty"`
}

// ValidateItems reports why items cannot make up an order, or nil. The orders
// API calls it on requests and returns the message to the client; inventory
// calls it again on events, which any NATS publisher can send. A SKU may
// repeat: only the API forbids that.
func ValidateItems(items []Item) error {
	if len(items) < 1 || len(items) > maxItems {
		return fmt.Errorf("items must have between 1 and %d entries", maxItems)
	}
	for _, it := range items {
		if it.SKU == "" {
			return errors.New("item sku must not be empty")
		}
		if strings.ContainsRune(it.SKU, 0) {
			return errors.New("item sku must not contain NUL")
		}
		if it.Qty < 1 || it.Qty > maxQty {
			return fmt.Errorf("item qty must be between 1 and %d", maxQty)
		}
	}
	return nil
}

type OrderCreatedPayload struct {
	CustomerEmail string `json:"customer_email"`
	Items         []Item `json:"items"`
}

type InventoryReservedPayload struct {
	Items       []Item `json:"items"`
	AmountCents int64  `json:"amount_cents"`
}

type InventoryRejectedPayload struct {
	Reason Reason `json:"reason"`
	SKU    string `json:"sku"`
}

type InventoryReleasedPayload struct{}

type PaymentSucceededPayload struct {
	PaymentID   uuid.UUID `json:"payment_id"`
	AmountCents int64     `json:"amount_cents"`
}

type PaymentFailedPayload struct {
	Reason Reason `json:"reason"`
}

type OrderConfirmedPayload struct {
	CustomerEmail string `json:"customer_email"`
	AmountCents   int64  `json:"amount_cents"`
}

type OrderCancelledPayload struct {
	CustomerEmail string `json:"customer_email"`
	Reason        Reason `json:"reason"`
}
