package sagatest_test

import (
	"bytes"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/jmmorell/k8s-order-saga/internal/platform/sagatest"
)

func TestLogLines_KeepsOnlyTheMessageInOrder(t *testing.T) {
	buf := bytes.NewBufferString(`{"msg":"a","n":1}
{"msg":"b","n":2}
{"msg":"a","n":3}
`)
	require.Equal(t, []map[string]any{{"msg": "a", "n": 1.0}, {"msg": "a", "n": 3.0}}, sagatest.LogLines(t, buf, "a"))
	require.Empty(t, sagatest.LogLines(t, buf, "c"))
	require.Empty(t, sagatest.LogLines(t, &bytes.Buffer{}, "a"))
}
