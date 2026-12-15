package httpx

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"time"
)

const (
	shutdownTimeout = 10 * time.Second

	// Limits on how long one client can hold a connection.
	readHeaderTimeout = 5 * time.Second
	readTimeout       = 10 * time.Second
	writeTimeout      = 30 * time.Second
	// Longer than the 600 s for which the Google load balancer keeps an idle
	// backend connection, so that this side never closes one it is about to reuse.
	idleTimeout = 620 * time.Second
)

func newServer(addr string, h http.Handler) *http.Server {
	return &http.Server{
		Addr:              addr,
		Handler:           h,
		ReadHeaderTimeout: readHeaderTimeout,
		ReadTimeout:       readTimeout,
		WriteTimeout:      writeTimeout,
		IdleTimeout:       idleTimeout,
	}
}

// Serve runs an HTTP server on addr until ctx ends, then shuts it down gracefully
// (up to 10 s). It returns nil on a clean stop.
func Serve(ctx context.Context, addr string, h http.Handler, log *slog.Logger) error {
	srv := newServer(addr, h)

	errc := make(chan error, 1)
	go func() {
		log.Info("http server listening", "addr", addr)
		errc <- srv.ListenAndServe()
	}()

	select {
	case err := <-errc:
		return err
	case <-ctx.Done():
	}

	log.Info("http server shutting down")
	sctx, cancel := context.WithTimeout(context.Background(), shutdownTimeout)
	defer cancel()
	if err := srv.Shutdown(sctx); err != nil {
		return err
	}
	if err := <-errc; err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}
