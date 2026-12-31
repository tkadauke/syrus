package cmd

import (
	"bytes"
	"encoding/json"
	"testing"
)

func TestStatusCommandReportsNotInGitRepository(t *testing.T) {
	t.Chdir(t.TempDir())

	command := NewRootCommand()
	command.SetOut(&bytes.Buffer{})
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"status"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error")
	}
	if err.Error() != "Current directory is not a git repository." {
		t.Fatalf("error = %q", err.Error())
	}
}

func TestStatusCommandReportsNotOnSyrusBranch(t *testing.T) {
	statusRepository(t, "main", 0)

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"status"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if got := output.String(); got != "Not on a Syrus job branch.\n" {
		t.Fatalf("output = %q", got)
	}
}

func TestStatusCommandReportsUpToDateSyrusBranch(t *testing.T) {
	statusRepository(t, "syrus/direct-91", 0)

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"status"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if got := output.String(); got != "JOB-91 (syrus/direct-91) — up to date\n" {
		t.Fatalf("output = %q", got)
	}
}

func TestStatusCommandReportsBehindSyrusBranch(t *testing.T) {
	statusRepository(t, "syrus/issue-20-91", 2)

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"status"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if got := output.String(); got != "JOB-91 (syrus/issue-20-91) — ⚠ 2 commit(s) behind remote\n" {
		t.Fatalf("output = %q", got)
	}
}

func TestStatusCommandPrintsJSONForSyrusBranch(t *testing.T) {
	statusRepository(t, "syrus/scheduled-4-99", 3)

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"status", "--json"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	assertStatusJSON(t, output, 99, "syrus/scheduled-4-99", 3)
}

func TestStatusCommandPrintsJSONForUpToDateSyrusBranch(t *testing.T) {
	statusRepository(t, "syrus/direct-91", 0)

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"status", "--json"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	assertStatusJSON(t, output, 91, "syrus/direct-91", 0)
}

func TestStatusCommandPrintsJSONWhenNotOnSyrusBranch(t *testing.T) {
	statusRepository(t, "main", 0)
	fixtureGit(t, "", "checkout", "--detach")

	output := &bytes.Buffer{}
	command := NewRootCommand()
	command.SetOut(output)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs([]string{"status", "--json"})

	if err := command.Execute(); err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	assertStatusJSON(t, output, 0, "", 0)
}

func TestStatusJobIDFromBranchRecognizesGeneratedBranchNames(t *testing.T) {
	cases := map[string]int{
		"syrus/direct-732":     732,
		"syrus/local-8":        8,
		"syrus/issue-720-456":  456,
		"syrus/scheduled-4-99": 99,
		"syrus/issue-42":       42,
		"syrus/scheduled-12":   12,
		"syrus/cron-77":        77,
	}

	repo := newBranchFixture(t, "main")
	for branch, want := range cases {
		t.Run(branch, func(t *testing.T) {
			fixtureGit(t, repo.origin, "branch", branch)
			repo.git("checkout", "-b", branch)
			output := &bytes.Buffer{}
			command := NewStatusCommand()
			command.SetOut(output)
			command.SetArgs([]string{"--json"})
			if err := command.Execute(); err != nil {
				t.Fatal(err)
			}
			assertStatusJSON(t, output, want, branch, 0)
		})
	}
	repo.git("checkout", "-b", "main")
	output := &bytes.Buffer{}
	command := NewStatusCommand()
	command.SetOut(output)
	command.SetArgs([]string{"--json"})
	if err := command.Execute(); err != nil {
		t.Fatal(err)
	}
	assertStatusJSON(t, output, 0, "", 0)
}

func statusRepository(t *testing.T, branch string, behind int) {
	t.Helper()
	repo := newBranchFixture(t, branch)
	repo.git("checkout", "-b", branch)
	for range behind {
		repo.advanceOrigin()
	}
}

func assertStatusJSON(t *testing.T, output *bytes.Buffer, id int, branch string, behind int) {
	t.Helper()
	var got struct {
		JobID  *int    `json:"job_id"`
		Branch *string `json:"branch"`
		Behind *int    `json:"behind"`
	}
	if err := json.Unmarshal(output.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if got.JobID == nil || *got.JobID != id || got.Branch == nil || *got.Branch != branch || got.Behind == nil || *got.Behind != behind {
		t.Fatalf("status = %v, want job %d on %q behind by %d", output.String(), id, branch, behind)
	}
}
