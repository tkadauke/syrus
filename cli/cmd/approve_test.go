package cmd

import (
	"bytes"
	"encoding/json"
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
		t.Run(tc.input, func(t *testing.T) {
			var approved string
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if tc.isErr {
					t.Errorf("invalid job reference reached %s", r.URL)
				}
				if r.Method == http.MethodGet {
					w.Write([]byte(`{"job":{"entity_revision":7}}`))
					return
				}
				if r.Method == http.MethodPost {
					approved = r.URL.Path
				}
				w.WriteHeader(http.StatusNoContent)
			}))
			defer server.Close()
			writeTestCredentials(t, server.URL)
			cmd := NewApproveCommand()
			cmd.SetArgs([]string{tc.input})
			cmd.SetOut(&bytes.Buffer{})
			err := cmd.Execute()
			if tc.isErr {
				if err == nil {
					t.Errorf("accepted invalid reference %q", tc.input)
				}
				return
			}
			if err != nil || approved != "/api/v1/app/jobs/"+tc.want+"/approve" {
				t.Errorf("approval of %q: path=%q, want job %s, err=%v", tc.input, approved, tc.want, err)
			}
		})
	}
}

func TestApproveCommandAcceptsNumericJobID(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	var requestedURL string
	var requestedBody struct {
		ExpectedRevision int64 `json:"expected_revision"`
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet {
			_, _ = w.Write([]byte(`{"job":{"id":42,"entity_revision":7}}`))
			return
		}
		requestedURL = r.URL.String()
		if err := json.NewDecoder(r.Body).Decode(&requestedBody); err != nil {
			t.Error(err)
		}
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
	if requestedBody.ExpectedRevision != 7 {
		t.Fatalf("unexpected request body: %v", requestedBody)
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
