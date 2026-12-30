package cmd

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/tkadauke/syrus/cli/pkg/api"
)

func TestCheckoutCommandFetchesAndChecksOutJobBranch(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/app/jobs/456" {
			t.Fatalf("path = %s", r.URL.Path)
		}
		if got := r.Header.Get("Authorization"); got != "Bearer secret-token" {
			t.Fatalf("Authorization = %q", got)
		}
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"job":{"kind":"issue","id":456,"state":"running","branch_name":"syrus/issue-42-456"},"repository":{"slug":"acme/widgets"}}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "syrus/issue-42-456")

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "JOB-456"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}

	repo.assertTracking()
	wantOutput := "Checked out syrus/issue-42-456 — run 'syrus test-plan JOB-456' to see the test plan.\n"
	if output.String() != wantOutput {
		t.Fatalf("output = %q", output.String())
	}
}

func TestCheckoutCommandRunsPostCheckoutHooks(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"job":{"kind":"issue","id":456,"state":"running","branch_name":"syrus/issue-42-456"},"repository":{"slug":"acme/widgets"}}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "syrus/issue-42-456")
	writeCheckoutConfig(t, repo.origin, "", "hooks:\n  post_checkout:\n    - echo first\n    - bin/setup\n")
	fixtureGit(t, repo.origin, "add", ".")
	fixtureGit(t, repo.origin, "commit", "-m", "add hooks")
	repoRoot := repo.git("rev-parse", "--show-toplevel")
	var hookCalls []struct {
		dir     string
		command string
	}
	checkoutRunHookCommand = func(ctx context.Context, dir string, command string, stdout io.Writer, stderr io.Writer) error {
		hookCalls = append(hookCalls, struct {
			dir     string
			command string
		}{dir: dir, command: command})
		return nil
	}
	t.Cleanup(func() { checkoutRunHookCommand = runHookCommand })

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "JOB-456", "--hooks"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}

	wantHooks := []struct {
		dir     string
		command string
	}{
		{dir: repoRoot, command: "echo first"},
		{dir: repoRoot, command: "bin/setup"},
	}
	if !reflect.DeepEqual(hookCalls, wantHooks) {
		t.Fatalf("hook calls = %#v", hookCalls)
	}
}

func TestCheckoutCommandSkipsPostCheckoutHooksWithNoHooksFlag(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"job":{"kind":"issue","id":456,"state":"running","branch_name":"syrus/issue-42-456"},"repository":{"slug":"acme/widgets"}}`)
	})
	writeTestCredentials(t, server.URL)

	repo := checkoutFixture(t, "syrus/issue-42-456")
	repo.forbidHookDiscovery()
	checkoutRunHookCommand = func(ctx context.Context, dir string, command string, stdout io.Writer, stderr io.Writer) error {
		t.Fatalf("hook command should not run")
		return nil
	}
	t.Cleanup(func() { checkoutRunHookCommand = runHookCommand })

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "--no-hooks", "JOB-456"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}

	repo.assertTracking()
}

func TestCheckoutCommandSkipsPostCheckoutHooksForExternalPRJob(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"job":{"id":456,"kind":"external_pr","state":"running","branch_name":"contributor/change"},"repository":{"slug":"acme/widgets"}}`)
	})
	writeTestCredentials(t, server.URL)

	repo := checkoutFixture(t, "contributor/change")
	repo.forbidHookDiscovery()
	checkoutRunHookCommand = func(ctx context.Context, dir string, command string, stdout io.Writer, stderr io.Writer) error {
		t.Fatalf("external PR hook command should not run")
		return nil
	}
	t.Cleanup(func() { checkoutRunHookCommand = runHookCommand })

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "JOB-456"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	repo.assertTracking()
}

func TestPostCheckoutHooksReportFailingCommandExitStatus(t *testing.T) {
	repoRoot := t.TempDir()
	if err := os.WriteFile(filepath.Join(repoRoot, ".syrus.yml"), []byte("hooks:\n  post_checkout:\n    - printf hook-output\n    - exit 7\n    - echo skipped\n"), 0600); err != nil {
		t.Fatal(err)
	}

	var gitCalls [][]string
	runner := func(ctx context.Context, dir string, args ...string) (string, error) {
		gitCalls = append(gitCalls, append([]string{}, args...))
		if strings.Join(args, " ") == "rev-parse --show-toplevel" {
			return repoRoot + "\n", nil
		}
		return "", fmt.Errorf("unexpected git command: %v", args)
	}

	stdout := &bytes.Buffer{}
	err := runPostCheckoutHooks(context.Background(), runner, runHookCommand, stdout, &bytes.Buffer{}, postCheckoutHookOptions{allowUntrusted: true})
	if err == nil {
		t.Fatal("expected hook failure")
	}
	want := `post-checkout hook failed: "exit 7" exited with status 7`
	if err.Error() != want {
		t.Fatalf("error = %q", err.Error())
	}
	if stdout.String() != "hook-output" {
		t.Fatalf("stdout = %q", stdout.String())
	}
}

func TestPostCheckoutHooksRunAffectedNestedProjectHooks(t *testing.T) {
	repo := checkoutFixture(t, "syrus/issue-42")
	repo.prepareProjectHooks()
	repo.git("fetch", "origin", "HEAD")
	repo.git("checkout", "--detach", "FETCH_HEAD")
	repoRoot := repo.git("rev-parse", "--show-toplevel")
	hookCalls := []struct {
		dir     string
		command string
	}{}
	hookRunner := func(ctx context.Context, dir string, command string, stdout io.Writer, stderr io.Writer) error {
		hookCalls = append(hookCalls, struct {
			dir     string
			command string
		}{dir: dir, command: command})
		return nil
	}

	stderr := &bytes.Buffer{}
	err := runPostCheckoutHooks(t.Context(), runGit, hookRunner, &bytes.Buffer{}, stderr, postCheckoutHookOptions{baseBranch: "release/4.2", defaultBranch: "main", headRef: "HEAD", allowUntrusted: true})
	if err != nil {
		t.Fatalf("runPostCheckoutHooks returned error: %v", err)
	}

	wantHooks := []struct {
		dir     string
		command string
	}{
		{dir: repoRoot, command: "bin/root-hook"},
		{dir: filepath.Join(repoRoot, "apps/api"), command: "bin/api-hook"},
	}
	if !reflect.DeepEqual(hookCalls, wantHooks) {
		t.Fatalf("hook calls = %#v", hookCalls)
	}
	if !strings.Contains(stderr.String(), "running post-checkout hook from apps/api/.syrus.yml (project API (apps/api)): bin/api-hook") {
		t.Fatalf("stderr = %q", stderr.String())
	}
}

func TestPostCheckoutHooksRunMultipleAffectedProjectHooks(t *testing.T) {
	repoRoot := t.TempDir()
	writeCheckoutConfig(t, repoRoot, "", "hooks:\n  post_checkout:\n    - bin/root-hook\n")
	writeCheckoutConfig(t, repoRoot, "apps/api", "hooks:\n  post_checkout:\n    - bin/api-hook\n")
	writeCheckoutConfig(t, repoRoot, "packages/shared", "hooks:\n  post_checkout:\n    - bin/shared-hook\n")

	runner := func(ctx context.Context, dir string, args ...string) (string, error) {
		switch strings.Join(args, " ") {
		case "rev-parse --show-toplevel":
			return repoRoot + "\n", nil
		case "fetch origin +refs/heads/main:refs/remotes/origin/main":
			return "", nil
		case "diff --name-only refs/remotes/origin/main...HEAD":
			return "apps/api/app.go\npackages/shared/index.ts\n", nil
		default:
			return "", fmt.Errorf("unexpected git command: %v", args)
		}
	}

	var hookCommands []string
	hookRunner := func(ctx context.Context, dir string, command string, stdout io.Writer, stderr io.Writer) error {
		hookCommands = append(hookCommands, command)
		return nil
	}

	err := runPostCheckoutHooks(context.Background(), runner, hookRunner, &bytes.Buffer{}, &bytes.Buffer{}, postCheckoutHookOptions{defaultBranch: "main", allowUntrusted: true})
	if err != nil {
		t.Fatalf("runPostCheckoutHooks returned error: %v", err)
	}
	want := []string{"bin/root-hook", "bin/api-hook", "bin/shared-hook"}
	if !reflect.DeepEqual(hookCommands, want) {
		t.Fatalf("hook commands = %#v", hookCommands)
	}
}

func TestPostCheckoutHooksRunAllProjectHooksWhenDiffUnknown(t *testing.T) {
	repoRoot := t.TempDir()
	writeCheckoutConfig(t, repoRoot, "", "hooks:\n  post_checkout:\n    - bin/root-hook\n")
	writeCheckoutConfig(t, repoRoot, "apps/api", "hooks:\n  post_checkout:\n    - bin/api-hook\n")
	writeCheckoutConfig(t, repoRoot, "apps/web", "hooks:\n  post_checkout:\n    - bin/web-hook\n")

	runner := func(ctx context.Context, dir string, args ...string) (string, error) {
		switch strings.Join(args, " ") {
		case "rev-parse --show-toplevel":
			return repoRoot + "\n", nil
		case "fetch origin +refs/heads/main:refs/remotes/origin/main":
			return "", fmt.Errorf("exit status 128")
		default:
			return "", fmt.Errorf("unexpected git command: %v", args)
		}
	}

	var hookCommands []string
	hookRunner := func(ctx context.Context, dir string, command string, stdout io.Writer, stderr io.Writer) error {
		hookCommands = append(hookCommands, command)
		return nil
	}

	stderr := &bytes.Buffer{}
	err := runPostCheckoutHooks(context.Background(), runner, hookRunner, &bytes.Buffer{}, stderr, postCheckoutHookOptions{defaultBranch: "main", allowUntrusted: true})
	if err != nil {
		t.Fatalf("runPostCheckoutHooks returned error: %v", err)
	}
	want := []string{"bin/root-hook", "bin/api-hook", "bin/web-hook"}
	if !reflect.DeepEqual(hookCommands, want) {
		t.Fatalf("hook commands = %#v", hookCommands)
	}
	if !strings.Contains(stderr.String(), "warning: could not determine affected projects for post-checkout hooks; running all discovered project hooks") {
		t.Fatalf("stderr = %q", stderr.String())
	}
}

func TestCheckoutCommandHandlesAlreadyCheckedOutBranch(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"job":{"kind":"issue","id":456,"state":"running","branch_name":"syrus/issue-42-456"},"repository":{"slug":"acme/widgets"}}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "syrus/issue-42-456")
	repo.git("checkout", "-b", repo.branch)
	repo.advanceOrigin()

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "JOB-456"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}

	repo.assertHead(repo.branch, fixtureGit(t, repo.origin, "rev-parse", "HEAD"))
}

func TestCheckoutCommandUpdatesExistingBranchAfterForcePush(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"job":{"kind":"issue","id":456,"state":"running","branch_name":"syrus/issue-42-456"},"repository":{"slug":"acme/widgets"}}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "syrus/issue-42-456")
	repo.git("checkout", "-b", repo.branch)
	repo.git("commit", "--allow-empty", "-m", "local work")
	original := repo.git("rev-parse", "HEAD")
	repo.advanceOrigin()
	repo.git("checkout", "base")

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "JOB-456"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}

	repo.assertHead(repo.branch, fixtureGit(t, repo.origin, "rev-parse", "HEAD"))
	if got := repo.git("for-each-ref", "--format=%(objectname)", "refs/heads/syrus/backup/syrus-issue-42-456-*"); got != original {
		t.Fatalf("backup points at %s, want %s", got, original)
	}
}

func TestCheckoutCommandRejectsDirtyCheckedOutBranch(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"job":{"kind":"issue","id":456,"state":"running","branch_name":"syrus/issue-42-456"},"repository":{"slug":"acme/widgets"}}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "syrus/issue-42-456")
	repo.git("checkout", "-b", repo.branch)
	original := repo.git("rev-parse", "HEAD")
	repo.advanceOrigin()
	if err := os.WriteFile("work.txt", []byte("unsaved"), 0600); err != nil {
		t.Fatal(err)
	}
	repo.git("add", "work.txt")

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "JOB-456"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error")
	}
	want := "cannot update syrus/issue-42-456 because it is currently checked out with local changes; commit or stash them first"
	if err.Error() != want {
		t.Fatalf("error = %q", err.Error())
	}

	repo.assertHead(repo.branch, original)
	if got := repo.git("show", ":work.txt"); got != "unsaved" {
		t.Fatalf("lost staged changes: %q", got)
	}
}

func TestCheckoutCommandReportsMissingBranch(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"job":{"kind":"issue","id":456,"state":"queued","branch_name":""},"repository":{"slug":"acme/widgets"}}`)
	})
	writeTestCredentials(t, server.URL)

	checkoutRunGit = func(ctx context.Context, dir string, args ...string) (string, error) {
		t.Fatalf("git should not be called")
		return "", nil
	}
	t.Cleanup(func() { checkoutRunGit = runGit })

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "JOB-456"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error")
	}
	if err.Error() != "Job JOB-456 does not have a branch yet (state: queued)" {
		t.Fatalf("error = %q", err.Error())
	}
}

func TestCheckoutCommandReportsMissingBranchForSlug(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"job":{"kind":"issue","id":456,"state":"queued","branch_name":""},"repository":{"slug":"acme/widgets"}}`)
	})
	writeTestCredentials(t, server.URL)

	checkoutRunGit = func(ctx context.Context, dir string, args ...string) (string, error) {
		t.Fatalf("git should not be called")
		return "", nil
	}
	t.Cleanup(func() { checkoutRunGit = runGit })

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "repair-aqueduct"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error")
	}
	if err.Error() != "Job repair-aqueduct does not have a branch yet (state: queued)" {
		t.Fatalf("error = %q", err.Error())
	}
}

func TestCheckoutCommandRejectsWrongRepository(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"job":{"kind":"issue","id":456,"state":"running","branch_name":"syrus/issue-42-456"},"repository":{"slug":"acme/widgets"}}`)
	})
	writeTestCredentials(t, server.URL)

	checkoutRunGit = func(ctx context.Context, dir string, args ...string) (string, error) {
		switch strings.Join(args, " ") {
		case "rev-parse --is-inside-work-tree":
			return "true\n", nil
		case "remote get-url origin":
			return "https://github.com/other/repo.git\n", nil
		default:
			t.Fatalf("unexpected git command after repo mismatch: %v", args)
			return "", nil
		}
	}
	t.Cleanup(func() { checkoutRunGit = runGit })

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "JOB-456"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error")
	}
	want := "Current git remote origin (https://github.com/other/repo.git) does not match job repository acme/widgets."
	if err.Error() != want {
		t.Fatalf("error = %q", err.Error())
	}
}

func TestCheckoutJobBranchAcceptsCredentialedGitHubRemote(t *testing.T) {
	fetchErr := errors.New("fetch failed")
	runner := func(ctx context.Context, dir string, args ...string) (string, error) {
		switch strings.Join(args, " ") {
		case "rev-parse --is-inside-work-tree":
			return "true\n", nil
		case "remote get-url origin":
			return "https://x-access-token:ghs_SECRET@github.com/acme/widgets.git\n", nil
		case "fetch origin +refs/heads/topic:refs/remotes/origin/topic":
			return "", fetchErr
		default:
			t.Fatalf("unexpected git command: %v", args)
			return "", nil
		}
	}

	err := checkoutJobBranch(context.Background(), runner, "acme/widgets", "topic")
	if !errors.Is(err, fetchErr) {
		t.Fatalf("error = %v", err)
	}
}

func TestCheckoutJobBranchRedactsCredentialsFromMismatch(t *testing.T) {
	runner := func(ctx context.Context, dir string, args ...string) (string, error) {
		if strings.Join(args, " ") == "rev-parse --is-inside-work-tree" {
			return "true\n", nil
		}
		return "https://x-access-token:ghs_SECRET@github.com/other/repo.git\n", nil
	}

	err := checkoutJobBranch(context.Background(), runner, "acme/widgets", "topic")
	if err == nil || strings.Contains(err.Error(), "ghs_SECRET") {
		t.Fatalf("error = %v", err)
	}
	if !strings.Contains(err.Error(), "https://github.com/other/repo.git") {
		t.Fatalf("error = %q", err)
	}
}

func TestRunGitRedactsCredentialsFromOutputAndError(t *testing.T) {
	alias := `alias.credential-leak=!echo "fatal: https://x-access-token:ghs_SECRET@github.com/acme/repo.git" >&2; exit 1`
	output, err := runGit(context.Background(), "", "-c", alias, "credential-leak")
	if err == nil {
		t.Fatal("expected error")
	}
	if strings.Contains(output, "ghs_SECRET") || strings.Contains(err.Error(), "ghs_SECRET") {
		t.Fatalf("output = %q, error = %q", output, err)
	}
	if !strings.Contains(err.Error(), "https://github.com/acme/repo.git") {
		t.Fatalf("error = %q", err)
	}
}

func TestCheckoutCommandFallsBackToPlainBranchWithoutRunningHooks(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/app/jobs/main" {
			t.Fatalf("path = %s", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		fmt.Fprint(w, `{"error":{"message":"Job not found"}}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "main")
	repo.forbidHookDiscovery()

	var hookCalls []string
	checkoutRunHookCommand = func(ctx context.Context, dir string, command string, stdout io.Writer, stderr io.Writer) error {
		hookCalls = append(hookCalls, command)
		return nil
	}
	t.Cleanup(func() { checkoutRunHookCommand = runHookCommand })

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "main"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}

	if output.String() != "Checked out main.\n" {
		t.Fatalf("output = %q", output.String())
	}
	if len(hookCalls) != 0 {
		t.Fatalf("hook calls = %#v", hookCalls)
	}
	repo.assertTracking()
}

func TestCheckoutCommandPlainBranchFallbackRespectsNoHooksFlag(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		fmt.Fprint(w, `{"error":{"message":"Job not found"}}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "main")
	repo.forbidHookDiscovery()

	checkoutRunHookCommand = func(ctx context.Context, dir string, command string, stdout io.Writer, stderr io.Writer) error {
		t.Fatalf("hook command should not run")
		return nil
	}
	t.Cleanup(func() { checkoutRunHookCommand = runHookCommand })

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "--no-hooks", "main"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if output.String() != "Checked out main.\n" {
		t.Fatalf("output = %q", output.String())
	}
	repo.assertTracking()
}

func TestCheckoutCommandFoundJobAndEpicDoNotFallBackToBranch(t *testing.T) {
	t.Run("job", func(t *testing.T) {
		server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprint(w, `{"job":{"kind":"issue","id":456,"state":"running","branch_name":"syrus/issue-42-456"},"repository":{"slug":"acme/widgets"}}`)
		})
		writeTestCredentials(t, server.URL)

		repo := checkoutFixture(t, "syrus/issue-42-456")

		command := NewRootCommand()
		command.SetOut(&bytes.Buffer{})
		command.SetErr(&bytes.Buffer{})
		command.SetArgs([]string{"checkout", "JOB-456"})

		if err := command.Execute(); err != nil {
			t.Fatalf("Execute returned error: %v", err)
		}
		repo.assertTracking()
	})

	t.Run("epic", func(t *testing.T) {
		server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprint(w, `{"epic":{"id":42,"number":42,"title":"Add auth","repository_slug":"acme/widgets"},"jobs":[{"kind":"issue","id":45,"state":"open","title":"Add OAuth","branch_name":"syrus/issue-45","depends_on_job_ids":[]}]}`)
		})
		writeTestCredentials(t, server.URL)

		repo := checkoutFixture(t, "syrus/issue-45")

		command := NewRootCommand()
		command.SetOut(&bytes.Buffer{})
		command.SetErr(&bytes.Buffer{})
		command.SetArgs([]string{"checkout", "EPIC-42"})

		if err := command.Execute(); err != nil {
			t.Fatalf("Execute returned error: %v", err)
		}
		repo.assertTracking()
	})
}

func TestCheckoutCommandDoesNotFallBackOnNon404Error(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusInternalServerError)
		fmt.Fprint(w, `{"error":{"message":"boom"}}`)
	})
	writeTestCredentials(t, server.URL)

	checkoutRunGit = func(ctx context.Context, dir string, args ...string) (string, error) {
		t.Fatalf("git should not be called")
		return "", nil
	}
	t.Cleanup(func() { checkoutRunGit = runGit })

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "main"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error")
	}
	var failure *api.Error
	if !errors.As(err, &failure) || failure.StatusCode != http.StatusInternalServerError || failure.Message != "boom" {
		t.Fatalf("error = %q", err.Error())
	}
}

func TestCheckoutCommandDoesNotFallBackOnNetworkError(t *testing.T) {
	writeTestCredentials(t, "http://127.0.0.1:1")

	checkoutRunGit = func(ctx context.Context, dir string, args ...string) (string, error) {
		t.Fatalf("git should not be called")
		return "", nil
	}
	t.Cleanup(func() { checkoutRunGit = runGit })

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "main"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error")
	}
	var failure *url.Error
	if !errors.As(err, &failure) {
		t.Fatalf("error = %q", err.Error())
	}
}

func TestCheckoutCommandPlainBranchRejectsDirtyWorktree(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		fmt.Fprint(w, `{"error":{"message":"Job not found"}}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "main")
	repo.git("checkout", "-b", repo.branch)
	original := repo.git("rev-parse", "HEAD")
	repo.advanceOrigin()
	if err := os.WriteFile("work.txt", []byte("unsaved"), 0600); err != nil {
		t.Fatal(err)
	}
	repo.git("add", "work.txt")

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "main"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error")
	}
	want := "cannot check out main because the current worktree has local changes; commit or stash them first"
	if err.Error() != want {
		t.Fatalf("error = %q", err.Error())
	}

	repo.assertHead(repo.branch, original)
	if got := repo.git("show", ":work.txt"); got != "unsaved" {
		t.Fatalf("lost staged changes: %q", got)
	}
}

func TestCheckoutCommandPlainBranchReportsMissingBranch(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		fmt.Fprint(w, `{"error":{"message":"Job not found"}}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "main")

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "nonexistent-branch"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error")
	}
	want := `branch "nonexistent-branch" was not found locally or on origin`
	if err.Error() != want {
		t.Fatalf("error = %q", err.Error())
	}
	repo.assertHead("base", fixtureGit(t, repo.origin, "rev-parse", "HEAD"))
}

func TestCheckoutCommandPlainBranchFastForwardsAlreadyCheckedOutBranch(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		fmt.Fprint(w, `{"error":{"message":"Job not found"}}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "main")
	repo.git("checkout", "-b", repo.branch)
	repo.advanceOrigin()

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "main"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if output.String() != "Checked out main.\n" {
		t.Fatalf("output = %q", output.String())
	}

	repo.assertHead(repo.branch, fixtureGit(t, repo.origin, "rev-parse", "HEAD"))
}

func TestCheckoutCommandPlainBranchSwitchesToExistingLocalBranch(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		fmt.Fprint(w, `{"error":{"message":"Job not found"}}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "main")
	repo.git("checkout", "-b", repo.branch)
	repo.advanceOrigin()
	repo.git("checkout", "base")

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "main"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if output.String() != "Checked out main.\n" {
		t.Fatalf("output = %q", output.String())
	}

	repo.assertHead(repo.branch, fixtureGit(t, repo.origin, "rev-parse", "HEAD"))
}

// A local branch with unpushed commits is safe to check out even though
// its tip is not an ancestor of the remote tip.
func TestCheckoutCommandPlainBranchSucceedsWhenLocalIsAheadOfOrigin(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		fmt.Fprint(w, `{"error":{"message":"Job not found"}}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "main")
	repo.git("checkout", "-b", repo.branch)
	repo.git("commit", "--allow-empty", "-m", "local work")
	original := repo.git("rev-parse", "HEAD")

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "main"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if output.String() != "Checked out main.\n" {
		t.Fatalf("output = %q", output.String())
	}
	repo.assertHead(repo.branch, original)
}

func TestCheckoutCommandPlainBranchRejectsDivergedBranch(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		fmt.Fprint(w, `{"error":{"message":"Job not found"}}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "main")
	repo.git("checkout", "-b", repo.branch)
	repo.git("commit", "--allow-empty", "-m", "local work")
	original := repo.git("rev-parse", "HEAD")
	repo.advanceOrigin()

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "main"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error")
	}
	want := "local branch main has diverged from origin/main; commit, stash, or reconcile your local branch first"
	if err.Error() != want {
		t.Fatalf("error = %q", err.Error())
	}

	repo.assertHead(repo.branch, original)
}

func TestCheckoutCommandPlainBranchWarnsWhenFetchFailsButLocalBranchExists(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		fmt.Fprint(w, `{"error":{"message":"Job not found"}}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "main")
	repo.git("checkout", "-b", repo.branch)
	original := repo.git("rev-parse", "HEAD")
	repo.advanceOrigin()
	repo.git("fetch", "origin")
	repo.git("remote", "set-url", "origin", filepath.Join(t.TempDir(), "missing"))

	output := &bytes.Buffer{}
	stderr := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(stderr)
	command.SetArgs([]string{"checkout", "main"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if output.String() != "Checked out main.\n" {
		t.Fatalf("output = %q", output.String())
	}
	if !strings.Contains(stderr.String(), "could not fetch origin for main") {
		t.Fatalf("stderr = %q", stderr.String())
	}

	repo.assertHead(repo.branch, original)
}

func TestCheckoutCommandChecksOutSingleSinkEpicJob(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/app/epics/EPIC-42" {
			t.Fatalf("path = %s", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":42,"number":42,"title":"Add auth system","repository_slug":"acme/widgets"},"jobs":[{"kind":"issue","id":40,"state":"closed","title":"Add user model","branch_name":"syrus/issue-40","depends_on_job_ids":[]},{"kind":"issue","id":45,"state":"open","title":"Add OAuth login endpoint","branch_name":"syrus/issue-45","depends_on_job_ids":[40]}]}`)
	})
	writeTestCredentials(t, server.URL)

	var pickerCalled bool
	originalPicker := epicPickerFunc
	epicPickerFunc = func(epicRef string, candidates []epicCandidate) (*api.JobItem, error) {
		pickerCalled = true
		return nil, nil
	}
	t.Cleanup(func() { epicPickerFunc = originalPicker })

	repo := checkoutFixture(t, "syrus/issue-45")

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "EPIC-42"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if pickerCalled {
		t.Fatal("picker should not be called for a single sink")
	}
	wantOutput := "Checked out syrus/issue-45 — run 'syrus test-plan JOB-45' to see the test plan.\n"
	if output.String() != wantOutput {
		t.Fatalf("output = %q", output.String())
	}
	repo.assertTracking()
}

func TestCheckoutCommandSkipsPostCheckoutHooksForExternalPREpicJob(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":42,"number":42,"repository_slug":"acme/widgets"},"jobs":[{"id":45,"kind":"external_pr","state":"implemented","branch_name":"contributor/change","depends_on_job_ids":[]}]}`)
	})
	writeTestCredentials(t, server.URL)

	repo := checkoutFixture(t, "contributor/change")
	repo.forbidHookDiscovery()
	checkoutRunHookCommand = func(ctx context.Context, dir string, command string, stdout io.Writer, stderr io.Writer) error {
		t.Fatalf("external PR hook command should not run")
		return nil
	}
	t.Cleanup(func() { checkoutRunHookCommand = runHookCommand })

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "EPIC-42"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	repo.assertTracking()
}

func TestCheckoutCommandChecksOutSelectedEpicJob(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":42,"number":42,"title":"Add auth system","repository_slug":"acme/widgets"},"jobs":[{"kind":"issue","id":42,"state":"closed","title":"Add user model","branch_name":"syrus/issue-42","depends_on_job_ids":[]},{"kind":"issue","id":45,"state":"open","title":"Add OAuth login endpoint","branch_name":"syrus/issue-45","depends_on_job_ids":[42]},{"kind":"issue","id":47,"state":"implemented","title":"Add role-based access control","branch_name":"syrus/issue-47","depends_on_job_ids":[42]}]}`)
	})
	writeTestCredentials(t, server.URL)

	originalPicker := epicPickerFunc
	epicPickerFunc = func(epicRef string, candidates []epicCandidate) (*api.JobItem, error) {
		if epicRef != "EPIC-42 · Add auth system (3 jobs)" {
			t.Fatalf("epicRef = %q", epicRef)
		}
		if len(candidates) != 2 {
			t.Fatalf("candidates = %#v", candidates)
		}
		if len(candidates[0].ancestors) != 1 || candidates[0].ancestors[0].ID != 42 {
			t.Fatalf("ancestors = %#v", candidates[0].ancestors)
		}
		return &candidates[0].job, nil
	}
	t.Cleanup(func() { epicPickerFunc = originalPicker })

	repo := checkoutFixture(t, "syrus/issue-45")

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "EPIC-42"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	wantOutput := "Checked out syrus/issue-45 — run 'syrus test-plan JOB-45' to see the test plan.\n"
	if output.String() != wantOutput {
		t.Fatalf("output = %q", output.String())
	}
	repo.assertTracking()
}

func TestCheckoutCommandCancelsEpicPicker(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":42,"number":42,"title":"Add auth system","repository_slug":"acme/widgets"},"jobs":[{"kind":"issue","id":45,"state":"open","title":"Add OAuth login endpoint","branch_name":"syrus/issue-45","depends_on_job_ids":[]},{"kind":"issue","id":47,"state":"implemented","title":"Add role-based access control","branch_name":"syrus/issue-47","depends_on_job_ids":[]}]}`)
	})
	writeTestCredentials(t, server.URL)

	originalPicker := epicPickerFunc
	epicPickerFunc = func(epicRef string, candidates []epicCandidate) (*api.JobItem, error) {
		return nil, nil
	}
	t.Cleanup(func() { epicPickerFunc = originalPicker })

	checkoutRunGit = func(ctx context.Context, dir string, args ...string) (string, error) {
		t.Fatalf("git should not be called")
		return "", nil
	}
	t.Cleanup(func() { checkoutRunGit = runGit })

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "EPIC-42"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if output.String() != "Cancelled.\n" {
		t.Fatalf("output = %q", output.String())
	}
}

func TestCheckoutCommandRejectsEpicWithNoJobs(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":42,"number":42,"title":"Add auth system","repository_slug":"acme/widgets"},"jobs":[]}`)
	})
	writeTestCredentials(t, server.URL)

	checkoutRunGit = func(ctx context.Context, dir string, args ...string) (string, error) {
		t.Fatalf("git should not be called")
		return "", nil
	}
	t.Cleanup(func() { checkoutRunGit = runGit })

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "EPIC-42"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error")
	}
	if err.Error() != "Epic EPIC-42 has no jobs" {
		t.Fatalf("error = %q", err.Error())
	}
}

func TestCheckoutCommandRejectsEpicWithNoSinkBranches(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":42,"number":42,"title":"Add auth system","repository_slug":"acme/widgets"},"jobs":[{"kind":"issue","id":40,"state":"closed","title":"Add user model","branch_name":"syrus/issue-40","depends_on_job_ids":[]},{"kind":"issue","id":45,"state":"queued","title":"Add OAuth login endpoint","branch_name":"","depends_on_job_ids":[40]}]}`)
	})
	writeTestCredentials(t, server.URL)

	checkoutRunGit = func(ctx context.Context, dir string, args ...string) (string, error) {
		t.Fatalf("git should not be called")
		return "", nil
	}
	t.Cleanup(func() { checkoutRunGit = runGit })

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "EPIC-42"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error")
	}
	if err.Error() != "Epic EPIC-42 has no jobs with a branch yet" {
		t.Fatalf("error = %q", err.Error())
	}
}

func TestCheckoutCommandRoutesJobRefsToJobCheckout(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/app/jobs/42" {
			t.Fatalf("path = %s", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"job":{"kind":"issue","id":42,"state":"running","branch_name":"syrus/issue-42"},"repository":{"slug":"acme/widgets"}}`)
	})
	writeTestCredentials(t, server.URL)

	repo := checkoutFixture(t, "syrus/issue-42")

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "JOB-42"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	repo.assertTracking()
}

func TestCheckoutCompleteChecksOutMergeTrainBranch(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/app/epics/EPIC-42" {
			t.Fatalf("path = %s", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":42,"number":42,"title":"Add auth system","repository_slug":"acme/widgets"},"jobs":[{"kind":"issue","id":45,"state":"open","title":"Add OAuth login endpoint","branch_name":"syrus/issue-45","depends_on_job_ids":[]},{"kind":"issue","id":47,"state":"implemented","title":"Add role-based access control","branch_name":"syrus/issue-47","depends_on_job_ids":[45]}],"merge_train_branch":"syrus/merge-train-epic-42-7"}`)
	})
	writeTestCredentials(t, server.URL)

	repo := checkoutFixture(t, "syrus/merge-train-epic-42-7")

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "--complete", "EPIC-42"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	wantOutput := "Checked out syrus/merge-train-epic-42-7.\n"
	if output.String() != wantOutput {
		t.Fatalf("output = %q", output.String())
	}
	repo.assertTracking()
}

func TestCheckoutCompleteSkipsHooksWhenMergeTrainContainsExternalPR(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":42,"number":42,"repository_slug":"acme/widgets"},"jobs":[{"id":45,"kind":"external_pr","branch_name":"contributor/change","depends_on_job_ids":[]},{"id":47,"kind":"issue","branch_name":"syrus/issue-47","depends_on_job_ids":[45]}],"merge_train_branch":"syrus/merge-train-epic-42-7"}`)
	})
	writeTestCredentials(t, server.URL)

	repo := checkoutFixture(t, "syrus/merge-train-epic-42-7")
	repo.forbidHookDiscovery()
	checkoutRunHookCommand = func(ctx context.Context, dir string, command string, stdout io.Writer, stderr io.Writer) error {
		t.Fatalf("merge train containing an external PR must not run hooks")
		return nil
	}
	t.Cleanup(func() { checkoutRunHookCommand = runHookCommand })

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "--complete", "EPIC-42"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	repo.assertTracking()
}

func TestCheckoutCompleteChecksOutLinearStackTip(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":42,"number":42,"title":"Add auth system","repository_slug":"acme/widgets"},"jobs":[{"kind":"issue","id":45,"state":"closed","title":"Add user model","branch_name":"syrus/issue-45","depends_on_job_ids":[]},{"kind":"issue","id":47,"state":"implemented","title":"Add OAuth login","branch_name":"syrus/issue-47","depends_on_job_ids":[45]}],"merge_train_branch":""}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "syrus/issue-47")
	fixtureGit(t, repo.origin, "branch", "syrus/issue-45")
	repo.advanceOrigin()

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "--complete", "EPIC-42"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	wantOutput := "Checked out syrus/issue-47 — run 'syrus test-plan JOB-47' to see the test plan.\n"
	if output.String() != wantOutput {
		t.Fatalf("output = %q", output.String())
	}
	repo.assertTracking()
}

func TestCheckoutCompleteSkipsHooksWhenLinearStackContainsExternalPR(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":42,"number":42,"repository_slug":"acme/widgets"},"jobs":[{"id":45,"kind":"external_pr","branch_name":"contributor/change","depends_on_job_ids":[]},{"id":47,"kind":"issue","branch_name":"syrus/issue-47","depends_on_job_ids":[45]}],"merge_train_branch":""}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "syrus/issue-47")
	fixtureGit(t, repo.origin, "branch", "contributor/change")
	repo.advanceOrigin()
	repo.forbidHookDiscovery()

	checkoutRunHookCommand = func(ctx context.Context, dir string, command string, stdout io.Writer, stderr io.Writer) error {
		t.Fatalf("stack containing an external PR must not run hooks")
		return nil
	}
	t.Cleanup(func() { checkoutRunHookCommand = runHookCommand })

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "--complete", "EPIC-42"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	repo.assertTracking()
}

func TestCheckoutCompleteRejectsUnstackedBranches(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":42,"number":42,"title":"Add auth system","repository_slug":"acme/widgets"},"jobs":[{"kind":"issue","id":45,"state":"implemented","title":"Branch A","branch_name":"syrus/issue-45","depends_on_job_ids":[]},{"kind":"issue","id":47,"state":"implemented","title":"Branch B","branch_name":"syrus/issue-47","depends_on_job_ids":[]}],"merge_train_branch":""}`)
	})
	writeTestCredentials(t, server.URL)
	repo := checkoutFixture(t, "syrus/issue-47")
	fixtureGit(t, repo.origin, "branch", "syrus/issue-45")
	repo.advanceOrigin()
	fixtureGit(t, repo.origin, "checkout", "syrus/issue-45")
	fixtureGit(t, repo.origin, "commit", "--allow-empty", "-m", "independent")

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "--complete", "EPIC-42"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error")
	}
	want := "Epic EPIC-42 branches are not linearly stacked. Run 'syrus checkout EPIC-42' to select a specific job."
	if err.Error() != want {
		t.Fatalf("error = %q", err.Error())
	}
	repo.assertHead("base", fixtureGit(t, repo.origin, "rev-parse", "HEAD^"))
}

func TestCheckoutCompleteRejectsEpicWithNoImplementedBranches(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":42,"number":42,"title":"Add auth system","repository_slug":"acme/widgets"},"jobs":[{"kind":"issue","id":45,"state":"queued","title":"Add user model","branch_name":"","depends_on_job_ids":[]},{"kind":"issue","id":47,"state":"queued","title":"Add OAuth login","branch_name":"","depends_on_job_ids":[]}],"merge_train_branch":""}`)
	})
	writeTestCredentials(t, server.URL)

	checkoutRunGit = func(ctx context.Context, dir string, args ...string) (string, error) {
		t.Fatalf("git should not be called")
		return "", nil
	}
	t.Cleanup(func() { checkoutRunGit = runGit })

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "--complete", "EPIC-42"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error")
	}
	if err.Error() != "Epic EPIC-42 has no implemented jobs yet." {
		t.Fatalf("error = %q", err.Error())
	}
}

func TestCheckoutWithoutCompleteIgnoresCompleteFlag(t *testing.T) {
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":42,"number":42,"title":"Add auth system","repository_slug":"acme/widgets"},"jobs":[{"kind":"issue","id":45,"state":"open","title":"Add OAuth login endpoint","branch_name":"syrus/issue-45","depends_on_job_ids":[]},{"kind":"issue","id":47,"state":"implemented","title":"Add role-based access control","branch_name":"syrus/issue-47","depends_on_job_ids":[]}],"merge_train_branch":""}`)
	})
	writeTestCredentials(t, server.URL)

	var pickerCalled bool
	originalPicker := epicPickerFunc
	epicPickerFunc = func(epicRef string, candidates []epicCandidate) (*api.JobItem, error) {
		pickerCalled = true
		return &candidates[0].job, nil
	}
	t.Cleanup(func() { epicPickerFunc = originalPicker })

	repo := checkoutFixture(t, "syrus/issue-45")

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "EPIC-42"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if !pickerCalled {
		t.Fatal("picker should have been called for multiple sink candidates without --complete")
	}
	repo.assertTracking()
}

func TestParseJobRefAcceptsSlugs(t *testing.T) {
	cases := []struct {
		input   string
		wantRef string
		wantID  string
		isErr   bool
	}{
		{"JOB-42", "JOB-42", "42", false},
		{"job-42", "JOB-42", "42", false},
		{"42", "JOB-42", "42", false},
		{"add-user-avatar-upload", "add-user-avatar-upload", "add-user-avatar-upload", false},
		{"my-feature", "my-feature", "my-feature", false},
		{"", "", "", true},
		{"JOB-", "", "", true},
	}
	for _, tc := range cases {
		ref, id, err := parseJobRef(tc.input)
		if tc.isErr {
			if err == nil {
				t.Errorf("parseJobRef(%q) expected error, got ref=%q id=%q", tc.input, ref, id)
			}
			continue
		}
		if err != nil {
			t.Errorf("parseJobRef(%q) error: %v", tc.input, err)
			continue
		}
		if ref != tc.wantRef || id != tc.wantID {
			t.Errorf("parseJobRef(%q) = (%q, %q), want (%q, %q)", tc.input, ref, id, tc.wantRef, tc.wantID)
		}
	}
}

func TestParseEpicRefAcceptsSlugs(t *testing.T) {
	cases := []struct {
		input   string
		wantRef string
		wantID  string
		isErr   bool
	}{
		{"EPIC-42", "EPIC-42", "EPIC-42", false},
		{"epic-99", "EPIC-99", "EPIC-99", false},
		{"EPIC-add-auth-system", "EPIC-add-auth-system", "add-auth-system", false},
		{"add-auth-system", "add-auth-system", "add-auth-system", false},
		{"", "", "", true},
		{"EPIC-", "", "", true},
	}
	for _, tc := range cases {
		ref, id, err := parseEpicRef(tc.input)
		if tc.isErr {
			if err == nil {
				t.Errorf("parseEpicRef(%q) expected error, got ref=%q id=%q", tc.input, ref, id)
			}
			continue
		}
		if err != nil {
			t.Errorf("parseEpicRef(%q) error: %v", tc.input, err)
			continue
		}
		if ref != tc.wantRef || id != tc.wantID {
			t.Errorf("parseEpicRef(%q) = (%q, %q), want (%q, %q)", tc.input, ref, id, tc.wantRef, tc.wantID)
		}
	}
}

func TestCheckoutCommandAcceptsJobSlug(t *testing.T) {
	var requestedPath string
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		requestedPath = r.URL.Path
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"job":{"kind":"issue","id":456,"state":"running","branch_name":"syrus/issue-42-456"},"repository":{"slug":"acme/widgets"}}`)
	})
	writeTestCredentials(t, server.URL)

	repo := checkoutFixture(t, "syrus/issue-42-456")

	var stdout bytes.Buffer
	command := NewRootCommand()
	command.SetOut(&stdout)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "add-user-avatar-upload"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if requestedPath != "/api/v1/app/jobs/add-user-avatar-upload" {
		t.Fatalf("unexpected request path: %s", requestedPath)
	}
	wantMessage := "Checked out syrus/issue-42-456 — run 'syrus test-plan add-user-avatar-upload' to see the test plan.\n"
	if stdout.String() != wantMessage {
		t.Fatalf("output = %q, want %q", stdout.String(), wantMessage)
	}
	repo.assertTracking()
}

func TestCheckoutCommandAcceptsEpicSlugWithPrefix(t *testing.T) {
	var requestedPath string
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		requestedPath = r.URL.Path
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":42,"number":42,"title":"Add auth system","repository_slug":"acme/widgets"},"jobs":[{"kind":"issue","id":45,"state":"open","title":"Add OAuth login endpoint","branch_name":"syrus/issue-45","depends_on_job_ids":[]}]}`)
	})
	writeTestCredentials(t, server.URL)

	originalPicker := epicPickerFunc
	epicPickerFunc = func(epicRef string, candidates []epicCandidate) (*api.JobItem, error) {
		t.Fatal("picker should not be called for a single sink")
		return nil, nil
	}
	t.Cleanup(func() { epicPickerFunc = originalPicker })

	repo := checkoutFixture(t, "syrus/issue-45")

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "EPIC-add-auth-system"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if requestedPath != "/api/v1/app/epics/add-auth-system" {
		t.Fatalf("unexpected request path: %s", requestedPath)
	}
	repo.assertTracking()
}

func TestCheckoutCommandForwardsEpicDisplayRef(t *testing.T) {
	var requestedPath string
	server := checkoutServer(t, func(w http.ResponseWriter, r *http.Request) {
		requestedPath = r.URL.Path
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"epic":{"id":5,"number":42,"title":"Add auth system","repository_slug":"acme/widgets"},"jobs":[{"kind":"issue","id":45,"state":"open","title":"Add OAuth login endpoint","branch_name":"syrus/issue-45","depends_on_job_ids":[]}]}`)
	})
	writeTestCredentials(t, server.URL)

	originalPicker := epicPickerFunc
	epicPickerFunc = func(epicRef string, candidates []epicCandidate) (*api.JobItem, error) {
		t.Fatal("picker should not be called for a single sink")
		return nil, nil
	}
	t.Cleanup(func() { epicPickerFunc = originalPicker })

	repo := checkoutFixture(t, "syrus/issue-45")

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"checkout", "EPIC-42"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if requestedPath != "/api/v1/app/epics/EPIC-42" {
		t.Fatalf("unexpected request path: %s", requestedPath)
	}
	repo.assertTracking()
}

func checkoutServer(t *testing.T, handler http.HandlerFunc) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	return server
}

func writeTestCredentials(t *testing.T, url string) {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	path := filepath.Join(home, ".syrus", "credentials")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	contents := fmt.Sprintf("url=%s\ntoken=secret-token\n", url)
	if err := os.WriteFile(path, []byte(contents), 0600); err != nil {
		t.Fatal(err)
	}
}

// Keep both ends of fetch local. Only the GitHub identity used for
// repository validation is supplied by the test.
type branchFixture struct {
	t                     *testing.T
	local, origin, branch string
}

func fixtureGit(t *testing.T, dir string, args ...string) string {
	t.Helper()
	out, err := runGit(t.Context(), dir, args...)
	if err != nil {
		t.Fatalf("git %v in %s: %v", args, dir, err)
	}
	return strings.TrimSpace(out)
}

func newBranchFixture(t *testing.T, branch string) branchFixture {
	t.Helper()
	t.Setenv("GIT_CONFIG_GLOBAL", os.DevNull)
	t.Setenv("GIT_CONFIG_NOSYSTEM", "1")
	for _, role := range []string{"AUTHOR", "COMMITTER"} {
		t.Setenv("GIT_"+role+"_NAME", "Test")
		t.Setenv("GIT_"+role+"_EMAIL", "test@example.org")
	}
	origin := t.TempDir()
	fixtureGit(t, origin, "init", "-b", branch)
	fixtureGit(t, origin, "commit", "--allow-empty", "-m", "base")
	local := initGitRepo(t, origin)
	fixtureGit(t, local, "fetch", "origin", "HEAD")
	fixtureGit(t, local, "checkout", "-b", "base", "FETCH_HEAD")
	t.Chdir(local)
	return branchFixture{t, local, origin, branch}
}

func checkoutFixture(t *testing.T, branch string) branchFixture {
	t.Helper()
	repo := newBranchFixture(t, branch)
	previous := checkoutRunGit
	t.Cleanup(func() { checkoutRunGit = previous })
	checkoutRunGit = func(ctx context.Context, dir string, args ...string) (string, error) {
		if strings.Join(args, " ") == "remote get-url origin" {
			return "git@github.com:acme/widgets.git\n", nil
		}
		return runGit(ctx, dir, args...)
	}
	return repo
}

func (r branchFixture) git(args ...string) string {
	r.t.Helper()
	return fixtureGit(r.t, r.local, args...)
}

// The release branch includes both projects. Only the API has changed
// since then. Comparing with main would incorrectly run the web hook too.
func (r branchFixture) prepareProjectHooks() {
	r.t.Helper()
	fixtureGit(r.t, r.origin, "branch", "main")
	writeCheckoutConfig(r.t, r.origin, "", "hooks:\n  post_checkout:\n    - bin/root-hook\n")
	writeCheckoutConfig(r.t, r.origin, "apps/api", "project:\n  id: api\n  label: API\nhooks:\n  post_checkout:\n    - bin/api-hook\n")
	writeCheckoutConfig(r.t, r.origin, "apps/web", "hooks:\n  post_checkout:\n    - bin/web-hook\n")
	fixtureGit(r.t, r.origin, "add", ".")
	fixtureGit(r.t, r.origin, "commit", "-m", "configure project hooks")
	fixtureGit(r.t, r.origin, "branch", "release/4.2")
	if err := os.WriteFile(filepath.Join(r.origin, "apps/api/main.go"), []byte("package main\n"), 0600); err != nil {
		r.t.Fatal(err)
	}
	fixtureGit(r.t, r.origin, "add", ".")
	fixtureGit(r.t, r.origin, "commit", "-m", "change API only")
}

func (r branchFixture) advanceOrigin() {
	r.t.Helper()
	fixtureGit(r.t, r.origin, "commit", "--allow-empty", "-m", "remote update")
}

func (r branchFixture) assertHead(branch, commit string) {
	r.t.Helper()
	if got := r.git("branch", "--show-current"); got != branch {
		r.t.Fatalf("checked out %q, want %q", got, branch)
	}
	if got := r.git("rev-parse", "HEAD"); got != commit {
		r.t.Fatalf("%s points at %s, want %s", branch, got, commit)
	}
}

func (r branchFixture) assertTracking() {
	r.t.Helper()
	r.assertHead(r.branch, fixtureGit(r.t, r.origin, "rev-parse", r.branch))
	if got := r.git("rev-parse", "--symbolic-full-name", "@{upstream}"); got != "refs/remotes/origin/"+r.branch {
		r.t.Fatalf("upstream = %q, want origin/%s", got, r.branch)
	}
}

// An invalid config makes even attempted hook discovery observable.
func (r branchFixture) forbidHookDiscovery() {
	r.t.Helper()
	writeCheckoutConfig(r.t, r.origin, "", "hooks: [")
	fixtureGit(r.t, r.origin, "add", ".syrus.yml")
	fixtureGit(r.t, r.origin, "commit", "-m", "invalid hook configuration")
}

func writeCheckoutConfig(t *testing.T, repoRoot string, relDir string, contents string) {
	t.Helper()
	dir := filepath.Join(repoRoot, filepath.FromSlash(relDir))
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".syrus.yml"), []byte(contents), 0600); err != nil {
		t.Fatal(err)
	}
}

func TestHookShellCommandLine(t *testing.T) {
	hook := "bundle install && npm ci"

	tests := []struct {
		name        string
		goos        string
		shAvailable bool
		wantName    string
		wantArgs    []string
	}{
		{name: "linux uses sh", goos: "linux", shAvailable: true, wantName: "sh", wantArgs: []string{"-c", hook}},
		{name: "darwin uses sh", goos: "darwin", shAvailable: true, wantName: "sh", wantArgs: []string{"-c", hook}},
		{name: "windows with Git for Windows sh prefers sh", goos: "windows", shAvailable: true, wantName: "sh", wantArgs: []string{"-c", hook}},
		{name: "windows without sh falls back to cmd", goos: "windows", shAvailable: false, wantName: "cmd", wantArgs: []string{"/d", "/s", "/c", hook}},
		// shAvailable is only probed on windows; a POSIX host without sh on
		// PATH still gets sh -c (and the resulting exec error surfaces).
		{name: "linux ignores shAvailable=false", goos: "linux", shAvailable: false, wantName: "sh", wantArgs: []string{"-c", hook}},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			name, args := hookShellCommandLine(tt.goos, tt.shAvailable, hook)
			if name != tt.wantName {
				t.Errorf("name = %q, want %q", name, tt.wantName)
			}
			if !reflect.DeepEqual(args, tt.wantArgs) {
				t.Errorf("args = %v, want %v", args, tt.wantArgs)
			}
		})
	}
}
