package httpx

import (
	"net/http"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

func TestNewServer_LimitsSlowClients(t *testing.T) {
	srv := newServer(":0", http.NotFoundHandler())

	require.Equal(t, 5*time.Second, srv.ReadHeaderTimeout)
	require.Equal(t, 10*time.Second, srv.ReadTimeout, "a slow body must not hold a connection")
	require.Equal(t, 30*time.Second, srv.WriteTimeout)
	// The Google load balancer keeps idle backend connections for 600 s: closing
	// them earlier on this side races with its next request and gives a 502.
	require.Greater(t, srv.IdleTimeout, 600*time.Second)
}
