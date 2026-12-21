package orders

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/trace"

	"github.com/jmmorell/k8s-order-saga/internal/platform/events"
)

const (
	maxBodyBytes   = 64 << 10
	publishTimeout = 5 * time.Second
)

// CreateOrderRequest is the body of POST /orders.
type CreateOrderRequest struct {
	CustomerEmail string        `json:"customer_email"`
	Items         []events.Item `json:"items"`
}

// Validate reports why a request cannot become an order, or nil.
func Validate(r CreateOrderRequest) error {
	if !strings.Contains(r.CustomerEmail, "@") {
		return errors.New("customer_email must contain @")
	}
	if strings.ContainsRune(r.CustomerEmail, 0) {
		return errors.New("customer_email must not contain NUL")
	}
	if err := events.ValidateItems(r.Items); err != nil {
		return err
	}
	seen := make(map[string]bool, len(r.Items))
	for _, it := range r.Items {
		if seen[it.SKU] {
			return fmt.Errorf("duplicate sku %s", it.SKU)
		}
		seen[it.SKU] = true
	}
	return nil
}

// newRootMux serves the health endpoints and the API on one listener.
func newRootMux(health, api http.Handler) http.Handler {
	mux := http.NewServeMux()
	mux.Handle("/healthz", health)
	mux.Handle("/readyz", health)
	mux.Handle("/", traced(api))
	return mux
}

// traced records a server span per API request, named after the route the
// inner mux matched. otelhttp renames the span once the handler returns, when
// r.Pattern is known; before that (and on a 404) the root pattern "/" gives
// way to the method alone.
func traced(api http.Handler) http.Handler {
	// WithServerName pins server.address: otherwise otelhttp copies the
	// client-controlled Host header into it, on spans and metrics alike.
	return otelhttp.NewHandler(api, "orders",
		otelhttp.WithServerName("orders"),
		otelhttp.WithSpanNameFormatter(func(_ string, r *http.Request) string {
			if r.Pattern == "" || r.Pattern == "/" {
				return r.Method
			}
			return r.Pattern
		}))
}

// Routes returns the API routes.
func (s *Service) Routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /orders", s.create)
	mux.HandleFunc("GET /orders/{id}", s.get)
	return mux
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]string{"error": msg})
}

func (s *Service) create(w http.ResponseWriter, r *http.Request) {
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxBodyBytes))
	dec.DisallowUnknownFields()
	var req CreateOrderRequest
	if err := dec.Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid request body")
		return
	}
	if _, err := dec.Token(); !errors.Is(err, io.EOF) {
		writeError(w, http.StatusBadRequest, "invalid request body")
		return
	}

	id, err := s.Place(r.Context(), req)
	var invalid *InvalidOrderError
	switch {
	case errors.As(err, &invalid):
		writeError(w, http.StatusBadRequest, invalid.Error())
	case err != nil:
		writeError(w, http.StatusServiceUnavailable, "temporarily unavailable") // Place logged it
	default:
		writeJSON(w, http.StatusAccepted, map[string]any{"id": id, "status": StatusPending})
	}
}

func (s *Service) fail(ctx context.Context, w http.ResponseWriter, msg string, err error) {
	s.log.ErrorContext(ctx, msg, "error", err)
	writeError(w, http.StatusServiceUnavailable, "temporarily unavailable")
}

func (s *Service) get(w http.ResponseWriter, r *http.Request) {
	id, err := uuid.Parse(r.PathValue("id"))
	if err != nil {
		writeError(w, http.StatusBadRequest, "id must be a UUID")
		return
	}
	trace.SpanFromContext(r.Context()).SetAttributes(attribute.String("order.id", id.String()))
	var (
		o      Order
		reason *events.Reason
	)
	err = s.pool.QueryRow(r.Context(),
		`SELECT id, status, reason, customer_email, items, amount_cents, created_at, updated_at
		 FROM orders WHERE id = $1`, id).
		Scan(&o.ID, &o.Status, &reason, &o.CustomerEmail, &o.Items, &o.AmountCents, &o.CreatedAt, &o.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		writeError(w, http.StatusNotFound, "not found")
		return
	}
	if err != nil {
		s.fail(r.Context(), w, "read order", err)
		return
	}
	if reason != nil {
		o.Reason = *reason
	}
	writeJSON(w, http.StatusOK, o)
}
