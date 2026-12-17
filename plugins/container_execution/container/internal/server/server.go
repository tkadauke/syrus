// Package server is the broker's HTTP API.
//
//	GET  /healthz                     liveness, no token
//	GET  /v1/info                     roots, networks and image prefixes
//	POST /v1/runs                     run a spec.Run; the response streams frames
//	POST /v1/runs/{name}/signal       forward ?signal= to a running command
//
// Every /v1 call needs the bearer token. Ending the /v1/runs request ends the
// run: the broker kills and removes the container.
package server

import (
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"

	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/broker"
	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/spec"
)

// maxRequest bounds a run request; stdin rides in it.
const maxRequest = 16 << 20

// Info is what /v1/info reports.
type Info struct {
	Roots         []string `json:"roots"`
	Networks      []string `json:"networks"`
	ImagePrefixes []string `json:"image_prefixes"`
}

// New returns the API handler.
func New(b *broker.Broker, token string, info Info) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(w, "ok\n") })
	mux.HandleFunc("GET /v1/info", authorized(token, func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"roots": info.Roots, "networks": info.Networks,
			"image_prefixes": info.ImagePrefixes, "running": b.Running()})
	}))
	mux.HandleFunc("POST /v1/runs", authorized(token, func(w http.ResponseWriter, r *http.Request) {
		var req spec.Run
		decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxRequest))
		decoder.DisallowUnknownFields()
		if err := decoder.Decode(&req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		approved, err := b.Policy().Check(req)
		if err != nil {
			writeJSON(w, http.StatusForbidden, map[string]string{"error": err.Error()})
			return
		}
		flusher, ok := w.(http.Flusher)
		if !ok {
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "streaming unsupported"})
			return
		}
		w.Header().Set("Content-Type", "application/x-syrus-run-frames")
		w.WriteHeader(http.StatusOK)
		flusher.Flush()
		_ = b.Run(r.Context(), approved, flushWriter{w, flusher})
	}))
	mux.HandleFunc("POST /v1/runs/{name}/signal", authorized(token, func(w http.ResponseWriter, r *http.Request) {
		err := b.Signal(r.Context(), r.PathValue("name"), strings.ToUpper(r.URL.Query().Get("signal")))
		switch {
		case err == nil:
			w.WriteHeader(http.StatusNoContent)
		case errors.Is(err, broker.ErrUnknownRun):
			writeJSON(w, http.StatusNotFound, map[string]string{"error": err.Error()})
		default:
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		}
	}))
	return mux
}

type flushWriter struct {
	io.Writer
	flusher http.Flusher
}

func (f flushWriter) Flush() { f.flusher.Flush() }

func authorized(token string, next http.HandlerFunc) http.HandlerFunc {
	want := []byte("Bearer " + token)
	return func(w http.ResponseWriter, r *http.Request) {
		got := []byte(r.Header.Get("Authorization"))
		if subtle.ConstantTimeCompare(got, want) != 1 {
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
			return
		}
		next(w, r)
	}
}

func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}
