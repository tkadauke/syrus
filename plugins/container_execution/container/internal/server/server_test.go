package server

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/broker"
	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/docker"
	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/frame"
	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/policy"
)

const token = "0123456789abcdef0123456789abcdef"

type quietDocker struct{ broker.Docker }

func (quietDocker) ImageExists(context.Context, string) (bool, error) { return true, nil }
func (quietDocker) CreateContainer(context.Context, string, docker.CreateRequest) (string, error) {
	return "cid", nil
}
func (quietDocker) StartContainer(context.Context, string) error { return nil }
func (quietDocker) FollowLogs(_ context.Context, _ string, emit func(byte, []byte) error) error {
	return emit(1, []byte("hi\n"))
}
func (quietDocker) WaitContainer(context.Context, string) (int, error) { return 0, nil }
func (quietDocker) RemoveContainer(context.Context, string) error      { return nil }

func handler() http.Handler {
	b := broker.New(quietDocker{}, policy.Config{ImagePrefixes: []string{"ghcr.io/tkadauke/"}})
	return New(b, token, Info{Roots: []string{"/syrus-home"}})
}

func request(method, path, body, auth string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	if auth != "" {
		req.Header.Set("Authorization", "Bearer "+auth)
	}
	rec := httptest.NewRecorder()
	handler().ServeHTTP(rec, req)
	return rec
}

const run = `{"name":"syrus-exec-a","image":"ghcr.io/tkadauke/w:1","command":["true"],"user":"1000","network":"none"}`

func TestRequiresTheToken(t *testing.T) {
	for _, auth := range []string{"", "wrong"} {
		if got := request("POST", "/v1/runs", run, auth).Code; got != http.StatusUnauthorized {
			t.Fatalf("auth %q: status = %d", auth, got)
		}
	}
	if got := request("GET", "/healthz", "", "").Code; got != http.StatusOK {
		t.Fatalf("healthz = %d", got)
	}
}

func TestRefusesBeforeStreaming(t *testing.T) {
	rec := request("POST", "/v1/runs", strings.Replace(run, `"1000"`, `"0"`, 1), token)
	if rec.Code != http.StatusForbidden || !strings.Contains(rec.Body.String(), "non-root") {
		t.Fatalf("status = %d body = %s", rec.Code, rec.Body.String())
	}
	if got := request("POST", "/v1/runs", `{"name":"x","privileged":true}`, token).Code; got != http.StatusBadRequest {
		t.Fatalf("unknown field: status = %d", got)
	}
}

func TestStreamsFrames(t *testing.T) {
	rec := request("POST", "/v1/runs", run, token)
	reader := bytes.NewReader(rec.Body.Bytes())
	kind, payload, _ := frame.Read(reader)
	if kind != frame.Stdout || string(payload) != "hi\n" {
		t.Fatalf("first frame = %d %q", kind, payload)
	}
	kind, payload, _ = frame.Read(reader)
	var exit map[string]int
	_ = json.Unmarshal(payload, &exit)
	if kind != frame.Exit || exit["exit_code"] != 0 {
		t.Fatalf("last frame = %d %q", kind, payload)
	}
}

func TestSignalForUnknownRun(t *testing.T) {
	if got := request("POST", "/v1/runs/syrus-exec-a/signal?signal=TERM", "", token).Code; got != http.StatusNotFound {
		t.Fatalf("status = %d", got)
	}
}
