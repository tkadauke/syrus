package cmd

import (
	"bytes"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestDeployCommandPostsRepositoryDeploy(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	var deployURL, deployBody string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet {
			_, _ = w.Write([]byte(`{"repositories":[{"id":7,"slug":"acme/widgets"}]}`))
			return
		}
		deployURL = r.URL.String()
		body, _ := io.ReadAll(r.Body)
		deployBody = string(body)
		w.WriteHeader(http.StatusAccepted)
		_, _ = w.Write([]byte(`{}`))
	}))
	defer server.Close()
	writeCredentials(t, home, server.URL, "secret-token")

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"deploy", "acme/widgets", "--sha", "abc1234"})
	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if deployURL != "/api/v1/app/repositories/7/deploy" {
		t.Fatalf("unexpected URL: %s", deployURL)
	}
	if deployBody != `{"sha":"abc1234"}` {
		t.Fatalf("unexpected body: %s", deployBody)
	}
	if got := output.String(); got != "Deploy requested for acme/widgets.\n" {
		t.Fatalf("output = %q", got)
	}
}

func TestDeployCommandOmitsShaByDefault(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	var deployBody string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet {
			_, _ = w.Write([]byte(`{"repositories":[{"id":7,"slug":"acme/widgets"}]}`))
			return
		}
		body, _ := io.ReadAll(r.Body)
		deployBody = string(body)
		w.WriteHeader(http.StatusAccepted)
		_, _ = w.Write([]byte(`{}`))
	}))
	defer server.Close()
	writeCredentials(t, home, server.URL, "secret-token")

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"deploy", "acme/widgets"})
	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if deployBody != `{}` {
		t.Fatalf("unexpected body: %s", deployBody)
	}
}

func TestDeployCommandRejectsUnknownRepository(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"repositories":[]}`))
	}))
	defer server.Close()
	writeCredentials(t, home, server.URL, "secret-token")

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"deploy", "acme/nope"})
	if err := command.Execute(); err == nil {
		t.Fatal("expected an error for an unknown repository")
	}
}
