package cmd

import (
	"bytes"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestNormalizeJobIDAcceptsSlugs(t *testing.T) {
	cases := []struct {
		input string
		want  string
		isErr bool
	}{
		{"JOB-123", "123", false},
		{"job-456", "456", false},
		{"123", "123", false},
		{"my-feature-slug", "my-feature-slug", false},
		{"add-user-avatar-upload", "add-user-avatar-upload", false},
		{"", "", true},
		{"JOB-", "", true},
	}
	for _, tc := range cases {
		got, err := normalizeJobID(tc.input)
		if tc.isErr {
			if err == nil {
				t.Errorf("normalizeJobID(%q) expected error, got %q", tc.input, got)
			}
			continue
		}
		if err != nil {
			t.Errorf("normalizeJobID(%q) error: %v", tc.input, err)
			continue
		}
		if got != tc.want {
			t.Errorf("normalizeJobID(%q) = %q, want %q", tc.input, got, tc.want)
		}
	}
}

func TestApproveCommandAcceptsNumericJobID(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	var requestedURL string
	var requestedBody string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet {
			_, _ = w.Write([]byte(`{"job":{"id":42,"entity_revision":7}}`))
			return
		}
		requestedURL = r.URL.String()
		body, _ := io.ReadAll(r.Body)
		requestedBody = string(body)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()

	writeCredentials(t, home, server.URL, "secret-token")

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"approve", "JOB-42"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if requestedURL != "/api/v1/app/jobs/42/approve" {
		t.Fatalf("unexpected request URL: %s", requestedURL)
	}
	if requestedBody != `{"expected_revision":7}` {
		t.Fatalf("unexpected request body: %s", requestedBody)
	}
	if got := output.String(); got != "Approved JOB-42. Landing will begin shortly.\n" {
		t.Fatalf("output = %q", got)
	}
}

func TestApproveCommandAcceptsJobSlug(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	var requestedURL string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet {
			_, _ = w.Write([]byte(`{"job":{"id":42,"entity_revision":9}}`))
			return
		}
		requestedURL = r.URL.String()
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()

	writeCredentials(t, home, server.URL, "secret-token")

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"approve", "my-feature-slug"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if requestedURL != "/api/v1/app/jobs/my-feature-slug/approve" {
		t.Fatalf("unexpected request URL: %s", requestedURL)
	}
	if got := output.String(); got != "Approved my-feature-slug. Landing will begin shortly.\n" {
		t.Fatalf("output = %q", got)
	}
}
