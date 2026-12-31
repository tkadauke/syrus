package cmd

import (
	"bytes"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tkadauke/syrus/cli/pkg/api"
)

func TestJobsCommandListsOpenJobs(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	var gotQuery url.Values
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotQuery = r.URL.Query()
		if got := r.Header.Get("Authorization"); got != "Bearer secret-token" {
			t.Fatalf("Authorization = %q", got)
		}
		if r.URL.Path != "/api/v1/app/jobs" {
			t.Fatalf("path = %s", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(`{
			"count": 3,
			"jobs": [
				{"id":42,"repository_slug":"tkadauke/myapp","title":"Add avatar upload","state":"implemented","pr_number":98,"proposer":{"type":"human","id":7,"label":"Adrian","handle":"adrian"}},
				{"id":43,"repository_slug":"tkadauke/myapp","title":"Fix password reset email","state":"running","pr_number":null},
				{"id":44,"repository_slug":"tkadauke/other-repo","title":"Upgrade Rails to 8.1","state":"queued","pr_number":null}
			]
		}`))
	}))
	defer server.Close()
	writeStatusCredentials(t, home, server.URL)

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"jobs"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if gotQuery.Get("state") != "open" || gotQuery.Has("repo") {
		t.Fatalf("query = %q", gotQuery)
	}

	got := output.String()
	for _, want := range []string{
		"ID       REPO                   TITLE",
		"JOB-42   tkadauke/myapp",
		"Add avatar upload",
		"implemented",
		"@adrian",
		"#98",
		"JOB-43   tkadauke/myapp",
		"Fix password reset email",
		"running",
		"JOB-44   tkadauke/other-repo",
		"Upgrade Rails to 8.1",
		"queued",
	} {
		if !strings.Contains(got, want) {
			t.Fatalf("output missing %q:\n%s", want, got)
		}
	}
	if strings.Contains(got, "\033[") {
		t.Fatalf("buffer output should not include color escapes:\n%q", got)
	}
}

func TestJobsCommandFiltersClosedJobsByRepo(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	var gotQuery url.Values
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotQuery = r.URL.Query()
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(`{"count":0,"jobs":[]}`))
	}))
	defer server.Close()
	writeStatusCredentials(t, home, server.URL)

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"jobs", "--closed", "--repo", "tkadauke/myapp", "--proposer", "@adrian"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if gotQuery.Get("proposer") != "adrian" || gotQuery.Get("repo") != "tkadauke/myapp" || gotQuery.Get("state") != "closed" {
		t.Fatalf("query = %q", gotQuery)
	}
}

func TestJobsCommandTruncatesLongTitlesForEightyColumns(t *testing.T) {
	output := &bytes.Buffer{}
	renderStatus(output, []api.JobItem{{
		ID:             77,
		RepositorySlug: "tkadauke/myapp",
		Title:          "This title is intentionally far too long for the fixed eighty column status view",
		State:          "running",
		PRNumber:       1234,
	}}, 80, false)

	lines := strings.Split(strings.TrimRight(output.String(), "\n"), "\n")
	if len(lines) != 2 {
		t.Fatalf("lines = %d:\n%s", len(lines), output.String())
	}
	if len(lines[1]) > 80 {
		t.Fatalf("line length = %d, want <= 80:\n%s", len(lines[1]), lines[1])
	}
	if !strings.Contains(lines[1], "This title i.") {
		t.Fatalf("title was not truncated as expected:\n%s", lines[1])
	}
}

func writeStatusCredentials(t *testing.T, home string, serverURL string) {
	t.Helper()
	t.Setenv("SYRUS_CLI_INTERNAL", "")
	t.Setenv("SYRUS_CLI_URL", "")
	t.Setenv("SYRUS_CLI_INVOCATION_CONTEXT", "")
	path := filepath.Join(home, ".syrus", "credentials")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("url="+serverURL+"\ntoken=secret-token\n"), 0600); err != nil {
		t.Fatal(err)
	}
}
