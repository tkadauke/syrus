package api

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"testing"
)

func TestListJobsSendsBearerToken(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/app/jobs" {
			t.Fatalf("path = %s", r.URL.Path)
		}
		if got := r.Header.Get("Authorization"); got != "Bearer secret-token" {
			t.Fatalf("Authorization = %q", got)
		}
		if got := r.Header.Get("X-Syrus-CLI-Command"); got != "get.jobs" {
			t.Fatalf("X-Syrus-CLI-Command = %q", got)
		}
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(`{"v":1,"count":0,"jobs":[]}`))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}

	list, err := client.ListJobs(context.Background(), nil)
	if err != nil {
		t.Fatalf("ListJobs returned error: %v", err)
	}
	if list.Count != 0 {
		t.Fatalf("Count = %d", list.Count)
	}
}

func TestAPIVersionMismatchRequestsCLIUpdate(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(`{"v":2,"count":0,"jobs":[]}`))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}

	_, err = client.ListJobs(context.Background(), nil)
	if err == nil || !strings.Contains(err.Error(), "update the syrus CLI") {
		t.Fatalf("expected CLI update error, got %v", err)
	}
}

func TestAPIVersionAllowsUnknownFields(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(`{"v":1,"future_field":true,"count":0,"jobs":[]}`))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}

	if _, err := client.ListJobs(context.Background(), nil); err != nil {
		t.Fatalf("ListJobs returned error for unknown field: %v", err)
	}
}

func TestAPIResponseSizeIsBounded(t *testing.T) {
	response := &http.Response{
		Body:          io.NopCloser(strings.NewReader("12345")),
		ContentLength: -1,
	}

	_, err := readResponseBodyWithLimit(response, 4)
	if err == nil || !strings.Contains(err.Error(), "response exceeds") {
		t.Fatalf("expected bounded response error, got %v", err)
	}
}

func TestAPIErrorUsesJSONMessage(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
		w.Write([]byte(`{"error":{"code":"unauthorized","message":"Provide a valid API token."}}`))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "bad-token")
	if err != nil {
		t.Fatal(err)
	}

	_, err = client.GetJob(context.Background(), "123")
	var apiErr *Error
	if !errors.As(err, &apiErr) {
		t.Fatalf("expected *Error, got %T: %v", err, err)
	}
	if !strings.HasPrefix(apiErr.Message, "Provide a valid API token.") {
		t.Fatalf("message = %q", apiErr.Message)
	}
	// A 401 must point at the fix, not just restate the server's rejection.
	if !strings.Contains(apiErr.Message, "syrus login") {
		t.Fatalf("expected 401 message to suggest 'syrus login', got %q", apiErr.Message)
	}
}

func TestAPIErrorForInternalAuthDoesNotSuggestLogin(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
		w.Write([]byte(`{"error":{"code":"unauthorized","message":"Sign in to use the app API."}}`))
	}))
	defer server.Close()

	client, err := NewClientWithOptions(server.URL, "bad-token", ClientOptions{InternalAuth: true})
	if err != nil {
		t.Fatal(err)
	}

	_, err = client.GetJob(context.Background(), "123")
	var apiErr *Error
	if !errors.As(err, &apiErr) {
		t.Fatalf("expected *Error, got %T: %v", err, err)
	}
	if strings.Contains(apiErr.Message, "syrus login") {
		t.Fatalf("internal auth message suggested login: %q", apiErr.Message)
	}
	if !strings.Contains(apiErr.Message, "invocation context") {
		t.Fatalf("expected invocation context hint, got %q", apiErr.Message)
	}
}

func TestAPIErrorNon401DoesNotSuggestLogin(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnprocessableEntity)
		w.Write([]byte(`{"error":{"code":"invalid","message":"Job is not approvable."}}`))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "good-token")
	if err != nil {
		t.Fatal(err)
	}

	_, err = client.GetJob(context.Background(), "123")
	var apiErr *Error
	if !errors.As(err, &apiErr) {
		t.Fatalf("expected *Error, got %T: %v", err, err)
	}
	if apiErr.Message != "Job is not approvable." {
		t.Fatalf("message = %q", apiErr.Message)
	}
}

func TestJobActionsPostToAppEndpoints(t *testing.T) {
	var actions []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			actions = append(actions, r.Method+" "+r.URL.Path)
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}

	if err := client.ApproveJob(context.Background(), "456", 17); err != nil {
		t.Fatalf("ApproveJob returned error: %v", err)
	}
	if err := client.RunJobAction(context.Background(), "443", "run_again"); err != nil {
		t.Fatalf("RunJobAction returned error: %v", err)
	}

	want := []string{
		"POST /api/v1/app/jobs/456/approve",
		"POST /api/v1/app/jobs/443/run_again",
	}
	if !slices.Equal(actions, want) {
		t.Fatalf("job mutations = %v, want %v", actions, want)
	}
}

func TestNetworkErrorIsShort(t *testing.T) {
	client, err := NewClient("http://127.0.0.1:1", "secret-token")
	if err != nil {
		t.Fatal(err)
	}

	_, err = client.GetJob(context.Background(), "123")
	if err == nil {
		t.Fatal("expected network error")
	}
	var failure *url.Error
	if !errors.As(err, &failure) || !strings.Contains(err.Error(), "network error:") {
		t.Fatalf("error = %q", err.Error())
	}
}

// Client.Do is exported for plugin CLI modules, and newRequest resolved the
// path against the instance URL and then always attached the bearer token, so
// an absolute or scheme-relative path sent the user's token to another host.
// A request is only ever built for the selected instance's origin.
func TestRequestsNeverCarryTheTokenToAnotherOrigin(t *testing.T) {
	var foreignHits int
	foreign := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		foreignHits++
		if got := r.Header.Get("Authorization"); got != "" {
			t.Errorf("foreign host received Authorization %q", got)
		}
		w.Write([]byte(`{"v":1}`))
	}))
	defer foreign.Close()
	instance := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(`{"v":1}`))
	}))
	defer instance.Close()

	client, err := NewClient(instance.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}
	foreignHost := strings.TrimPrefix(foreign.URL, "http://")
	for _, path := range []string{foreign.URL + "/api/v1/app/jobs", "//" + foreignHost + "/api/v1/app/jobs"} {
		if err := client.Do(context.Background(), http.MethodGet, path, nil, nil); err == nil {
			t.Errorf("Do(%q) succeeded; want an error refusing a foreign origin", path)
		}
	}
	if foreignHits != 0 {
		t.Fatalf("foreign host was contacted %d times", foreignHits)
	}

	if err := client.Do(context.Background(), http.MethodGet, "/api/v1/app/jobs", nil, nil); err != nil {
		t.Fatalf("instance path failed: %v", err)
	}
}
