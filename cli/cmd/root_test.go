package cmd

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tkadauke/syrus/cli/internal/config"
	"github.com/tkadauke/syrus/cli/pkg/api"
)

func TestRootCommandReportsMissingCredentials(t *testing.T) {
	t.Setenv("HOME", t.TempDir())

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected missing credentials error")
	}
	if err.Error() != loginMessage {
		t.Fatalf("error = %q", err.Error())
	}
}

func TestRootCommandReportsMissingInvocationContextInsideSyrus(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SYRUS_CLI_INTERNAL", "1")
	t.Setenv("SYRUS_CLI_URL", "https://syrus.example.com")

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected missing invocation context error")
	}
	if err.Error() != invocationContextMessage {
		t.Fatalf("error = %q", err.Error())
	}
}

func TestLoginCommandWritesCredentials(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	input := strings.NewReader("https://syrus.example.com\nsecret-token\n")
	output := &bytes.Buffer{}
	command := NewLoginCommand()
	command.SetIn(input)
	command.SetOut(output)

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}

	creds, err := config.LoadCredentials(filepath.Join(home, ".syrus", "credentials"))
	if err != nil {
		t.Fatal(err)
	}
	if creds.URL != "https://syrus.example.com" || creds.Token != "secret-token" {
		t.Fatalf("unexpected saved URL %q or token", creds.URL)
	}
}

func TestRootCommandSelectsExistingSessionAndRunsREPL(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	writeRootTestCredentials(t, home, "")

	var streamedBody struct {
		Content string `json:"content"`
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/v1/app/chats":
			w.Header().Set("Content-Type", "application/json")
			w.Write([]byte(`{"chats":[{"id":42,"title":"Planning open source release","repository":{"id":7,"slug":"tkadauke/syrus"},"updated_at":"2026-06-11T12:00:00Z"}]}`))
		case "/api/v1/app/chats/new":
			w.Header().Set("Content-Type", "application/json")
			w.Write([]byte(`{"repositories":[{"id":7,"slug":"tkadauke/syrus"}]}`))
		case "/api/v1/app/chats/42":
			w.Header().Set("Content-Type", "application/json")
			w.Write([]byte(`{"chat":{"id":42,"title":"Planning open source release","repository":{"id":7,"slug":"tkadauke/syrus"}},"has_more_older":false,"messages":[{"id":1,"role":"user","text":"Earlier question"},{"id":2,"role":"assistant","text":"Earlier answer"}]}`))
		case "/api/v1/app/chats/42/message":
			if err := json.NewDecoder(r.Body).Decode(&streamedBody); err != nil {
				t.Error(err)
			}
			w.Header().Set("Content-Type", "text/event-stream")
			w.Write([]byte("event: text_chunk\ndata: {\"content\":\"Ave\"}\n\n"))
			w.Write([]byte("event: turn_complete\ndata: {}\n\n"))
		default:
			t.Fatalf("unexpected path %s", r.URL.Path)
		}
	}))
	defer server.Close()
	writeRootTestCredentials(t, home, server.URL)

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetIn(strings.NewReader("1\nhello\n"))
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if streamedBody.Content != "hello" {
		t.Fatalf("streamed body = %v", streamedBody)
	}
	if got := output.String(); !strings.Contains(got, "Recent sessions:") || !strings.Contains(got, "Earlier question") || !strings.Contains(got, "> ") || !strings.Contains(got, "Ave") {
		t.Fatalf("output = %q", got)
	}
}

func TestApproveCommandApprovesJob(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet {
			_, _ = w.Write([]byte(`{"job":{"id":456,"entity_revision":11}}`))
			return
		}
		if r.Method != http.MethodPost {
			t.Fatalf("method = %s", r.Method)
		}
		if r.URL.Path != "/api/v1/app/jobs/456/approve" {
			t.Fatalf("path = %s", r.URL.Path)
		}
		if got := r.Header.Get("Authorization"); got != "Bearer secret-token" {
			t.Fatalf("Authorization = %q", got)
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()

	writeCredentials(t, home, server.URL, "secret-token")

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"approve", "JOB-456"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if got := output.String(); got != "Approved JOB-456. Landing will begin shortly.\n" {
		t.Fatalf("output = %q", got)
	}
}

func TestRootCommandCreatesRepoAttachedSession(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	repoDir := initGitRepo(t, "git@github.com:tkadauke/syrus.git")
	oldwd, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chdir(repoDir); err != nil {
		t.Fatal(err)
	}
	defer os.Chdir(oldwd)

	var createPayload struct {
		RepositoryID int64 `json:"repository_id"`
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/v1/app/chats":
			if r.Method == http.MethodGet {
				w.Header().Set("Content-Type", "application/json")
				w.Write([]byte(`{"chats":[]}`))
				return
			}
			if err := json.NewDecoder(r.Body).Decode(&createPayload); err != nil {
				t.Fatal(err)
			}
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusCreated)
			w.Write([]byte(`{"chat":{"id":99,"title":"syrus","repository":{"id":7,"slug":"tkadauke/syrus"}}}`))
		case "/api/v1/app/chats/new":
			w.Header().Set("Content-Type", "application/json")
			w.Write([]byte(`{"repositories":[{"id":7,"slug":"tkadauke/syrus"}]}`))
		case "/api/v1/app/chats/99":
			w.Header().Set("Content-Type", "application/json")
			w.Write([]byte(`{"chat":{"id":99,"title":"syrus","repository":{"id":7,"slug":"tkadauke/syrus"}},"has_more_older":false,"messages":[]}`))
		case "/api/v1/app/chats/99/message":
			w.Header().Set("Content-Type", "text/event-stream")
			w.Write([]byte("event: text_chunk\ndata: {\"content\":\"Done\"}\n\n"))
			w.Write([]byte("event: turn_complete\ndata: {}\n\n"))
		default:
			t.Fatalf("unexpected path %s", r.URL.Path)
		}
	}))
	defer server.Close()
	writeRootTestCredentials(t, home, server.URL)

	command := NewRootCommand()
	command.SetIn(strings.NewReader("1\nstart\n"))
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if createPayload.RepositoryID != 7 {
		t.Fatalf("repository_id = %d", createPayload.RepositoryID)
	}
}

func writeRootTestCredentials(t *testing.T, home string, serverURL string) {
	t.Helper()
	if serverURL == "" {
		serverURL = "https://syrus.example.com"
	}
	if err := os.MkdirAll(filepath.Join(home, ".syrus"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, ".syrus", "credentials"), []byte("url="+serverURL+"\ntoken=secret-token\n"), 0600); err != nil {
		t.Fatal(err)
	}
}

func initGitRepo(t *testing.T, remote string) string {
	t.Helper()
	dir := t.TempDir()
	for _, args := range [][]string{
		{"init"},
		{"remote", "add", "origin", remote},
	} {
		cmd := exec.Command("git", args...)
		cmd.Dir = dir
		if output, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %s failed: %v\n%s", strings.Join(args, " "), err, output)
		}
	}
	return dir
}

func TestApproveCommandReturnsAPIErrorMessage(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnprocessableEntity)
		w.Write([]byte(`{"error":{"message":"Job is not ready for approval."}}`))
	}))
	defer server.Close()

	writeCredentials(t, home, server.URL, "secret-token")

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"approve", "JOB-456"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected API error")
	}
	var failure *api.Error
	if !errors.As(err, &failure) || failure.StatusCode != http.StatusUnprocessableEntity || failure.Message != "Job is not ready for approval." {
		t.Fatalf("error = %q", err.Error())
	}
}

func writeCredentials(t *testing.T, home string, url string, token string) {
	t.Helper()
	t.Setenv("SYRUS_CLI_URL", "")
	t.Setenv("SYRUS_CLI_INVOCATION_CONTEXT", "")
	t.Setenv("SYRUS_CLI_INTERNAL", "")

	path := filepath.Join(home, ".syrus", "credentials")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	contents := "url=" + url + "\ntoken=" + token + "\n"
	if err := os.WriteFile(path, []byte(contents), 0600); err != nil {
		t.Fatal(err)
	}
}
