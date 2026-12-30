package cmd

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/tkadauke/syrus/cli/pkg/api"
)

func inboxClient(t *testing.T, handler http.HandlerFunc) *api.Client {
	t.Helper()
	if handler == nil {
		handler = func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodGet {
				t.Errorf("unexpected inbox mutation: %s %s", r.Method, r.URL)
			}
			w.Write([]byte("{}"))
		}
	}
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	return newTestAPIClient(t, server.URL)
}

func inboxActionClient(t *testing.T, path string, revision int64) (*api.Client, *atomic.Int32) {
	t.Helper()
	var actions atomic.Int32
	client := inboxClient(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet {
			w.Write([]byte("{}"))
			return
		}
		if r.Method != http.MethodPost || r.URL.Path != path {
			t.Errorf("unexpected inbox action: %s %s", r.Method, r.URL)
		}
		if revision != 0 {
			var body struct {
				ExpectedRevision int64 `json:"expected_revision"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.ExpectedRevision != revision {
				t.Errorf("approval body = %v, want revision %d (error %v)", body, revision, err)
			}
		}
		actions.Add(1)
		w.WriteHeader(http.StatusNoContent)
	})
	return client, &actions
}

func TestFetchInboxJobsScopesToRepoAndAttentionStates(t *testing.T) {
	lists := map[string][]api.JobItem{
		"implemented": {{ID: 1, State: "implemented", UpdatedAt: "2026-06-12T10:00:00Z"}},
		"failed":      {{ID: 2, State: "failed", UpdatedAt: "2026-06-12T11:00:00Z"}},
	}
	client := inboxClient(t, func(w http.ResponseWriter, r *http.Request) {
		filters := r.URL.Query()
		jobs, ok := lists[filters.Get("state")]
		if r.URL.Path != "/api/v1/app/jobs" || !ok || filters.Get("repo") != "tkadauke/myapp" {
			t.Errorf("unexpected inbox scope: %s", r.URL)
		}
		json.NewEncoder(w).Encode(api.JobList{Count: len(jobs), Jobs: jobs})
	})
	jobs, err := fetchInboxJobs(t.Context(), client, "tkadauke/myapp")
	if err != nil {
		t.Fatal(err)
	}
	if len(jobs) != len(lists) || jobs[0].ID != 2 || jobs[1].ID != 1 {
		t.Fatalf("expected both attention states newest first, got %v", jobs)
	}
}

func TestInboxApproveMarksRowHandledAfterConfirmation(t *testing.T) {
	client, approvals := inboxActionClient(t, "/api/v1/app/jobs/456/approve", 19)
	model := newInboxModel(client, inboxOptions{})
	model.jobs = []api.JobItem{{ID: 456, EntityRevision: 19, State: "implemented", Title: "Add dark mode"}}

	updated, cmd := model.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("a")})
	model = updated.(inboxModel)
	if model.confirm != "approve" || model.pendingID != 456 {
		t.Fatalf("confirm = %q pendingID = %d", model.confirm, model.pendingID)
	}

	updated, cmd = model.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("y")})
	model = updated.(inboxModel)
	msg := cmd().(inboxActionMsg)
	if msg.err != nil {
		t.Fatal(msg.err)
	}
	if approvals.Load() != 1 {
		t.Fatalf("expected one confirmed approval, got %d", approvals.Load())
	}

	updated, refreshCmd := model.Update(msg)
	model = updated.(inboxModel)
	if refreshCmd == nil {
		t.Fatalf("expected refresh after handled action")
	}
	if len(model.jobs) != 1 {
		t.Fatalf("jobs after approve = %v", model.jobs)
	}
	if model.handled[456] != "approve" {
		t.Fatalf("handled marker = %q", model.handled[456])
	}
	if !model.isRead(456) {
		t.Fatalf("approved row was not marked read")
	}
	if !strings.Contains(model.View(), "done: approved") {
		t.Fatalf("view does not show handled marker:\n%s", model.View())
	}
}

func TestInboxApproveRefusesMissingCachedJob(t *testing.T) {
	client, approvals := inboxActionClient(t, "/api/v1/app/jobs/456/approve", 19)
	model := newInboxModel(client, inboxOptions{})
	model.jobs = []api.JobItem{{ID: 456, State: "implemented", EntityRevision: 19}}
	model = pressKey(model, "a")
	// Simulate eviction while the confirmation prompt is open.
	model.jobs = []api.JobItem{{ID: 457, State: "implemented"}}

	pending, cmd := model.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("y")})
	if cmd == nil {
		t.Fatal("confirmation did not check the stale job")
	}
	msg := cmd().(inboxActionMsg)

	if msg.err == nil || msg.jobID != 456 || msg.kind != "approve" {
		t.Fatalf("error = %v", msg.err)
	}
	updated, _ := pending.Update(msg)
	if !strings.Contains(updated.View(), "no longer in the inbox") {
		t.Fatalf("missing stale approval warning: %s", updated.View())
	}
	if approvals.Load() != 0 {
		t.Fatalf("approved = %v", approvals.Load())
	}
}

func TestInboxRefreshPreservesExistingOrderAndHandledRows(t *testing.T) {
	model := newInboxModel(inboxClient(t, nil), inboxOptions{})
	model.jobs = []api.JobItem{
		{ID: 1, State: "implemented", Title: "First"},
		{ID: 2, State: "failed", Title: "Second"},
	}
	model.handled[1] = "approve"
	model.read[1] = "approve"

	updated, _ := model.Update(inboxRefreshMsg{jobs: []api.JobItem{
		{ID: 3, State: "implemented", Title: "Third", UpdatedAt: "2026-06-12T12:00:00Z"},
		{ID: 4, State: "implemented", Title: "Fourth", UpdatedAt: "2026-06-12T11:00:00Z"},
		{ID: 2, State: "failed", Title: "Second refreshed"},
	}})
	model = updated.(inboxModel)

	var ids []int64
	for _, job := range model.jobs {
		ids = append(ids, job.ID)
	}
	if want := []int64{1, 2, 4, 3}; !reflect.DeepEqual(ids, want) {
		t.Fatalf("ids after refresh = %v, want %v", ids, want)
	}
	if model.jobs[1].Title != "Second refreshed" {
		t.Fatalf("existing row did not refresh: %q", model.jobs[1].Title)
	}
	if model.handled[1] != "approve" {
		t.Fatalf("handled row lost marker")
	}
	if !model.isRead(1) {
		t.Fatalf("read row lost marker")
	}
	if model.isRead(3) || model.isRead(4) {
		t.Fatalf("new rows should start unread")
	}
}

func TestInboxOpenPRMarksRowRead(t *testing.T) {
	model := newInboxModel(inboxClient(t, nil), inboxOptions{})
	model.jobs = []api.JobItem{{ID: 5, State: "implemented", PRURL: "https://example.com/pr"}}

	updated, cmd := model.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("o")})
	model = updated.(inboxModel)

	if cmd == nil {
		t.Fatalf("expected open URL command")
	}
	if !model.isRead(5) {
		t.Fatalf("opened PR row was not marked read")
	}
}

func TestInboxOpenSyrusMarksRowRead(t *testing.T) {
	model := newInboxModel(inboxClient(t, nil), inboxOptions{appURL: "https://syrus.example.com"})
	model.jobs = []api.JobItem{{ID: 5, State: "implemented"}}

	updated, cmd := model.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("s")})
	model = updated.(inboxModel)

	if cmd == nil {
		t.Fatalf("expected open Syrus command")
	}
	if !model.isRead(5) {
		t.Fatalf("opened Syrus row was not marked read")
	}
	if !strings.Contains(model.status, "Opened Syrus page for JOB-5") {
		t.Fatalf("status = %q", model.status)
	}
}

func TestInboxSuccessfulReadActionsMarkRowsRead(t *testing.T) {
	model := newInboxModel(inboxClient(t, nil), inboxOptions{})
	model.jobs = []api.JobItem{{ID: 9, State: "implemented"}, {ID: 10, State: "implemented"}}

	updated, _ := model.Update(inboxActionMsg{jobID: 9, kind: "checkout", read: true})
	model = updated.(inboxModel)
	updated, _ = model.Update(inboxActionMsg{jobID: 10, kind: "diff", read: true})
	model = updated.(inboxModel)

	if !model.isRead(9) {
		t.Fatalf("checkout row was not marked read")
	}
	if !model.isRead(10) {
		t.Fatalf("diff row was not marked read")
	}
}

func TestInboxUsesAvailableTerminalWidth(t *testing.T) {
	model := newInboxModel(inboxClient(t, nil), inboxOptions{})
	model.jobs = []api.JobItem{{
		ID:    12,
		State: "implemented",
		Title: "This title keeps going beyond the old fixed inbox title width",
	}}

	updated, _ := model.Update(tea.WindowSizeMsg{Width: 118, Height: 40})
	model = updated.(inboxModel)
	view := model.View()

	if !strings.Contains(view, strings.Repeat("─", 118)) {
		t.Fatalf("view does not use full terminal width:\n%s", view)
	}
	if !strings.Contains(view, "beyond the old fixed inbox title width") {
		t.Fatalf("job title was still truncated to the old fixed width:\n%s", view)
	}
}

func TestInboxOpenDetailShowsLoadingBeforeFetchCompletes(t *testing.T) {
	model := newInboxModel(inboxClient(t, nil), inboxOptions{})
	model.jobs = []api.JobItem{{ID: 12, State: "implemented", Title: "Summarize me"}}

	updated, cmd := model.Update(tea.KeyMsg{Type: tea.KeyEnter})
	model = updated.(inboxModel)

	if cmd == nil {
		t.Fatalf("expected detail fetch command")
	}
	if !strings.Contains(model.View(), "Loading details...") {
		t.Fatalf("view does not show loading detail state:\n%s", model.View())
	}
	if strings.Contains(model.View(), "No summary captured yet.") {
		t.Fatalf("view shows empty summary before detail fetch completes:\n%s", model.View())
	}
}

func TestInboxFetchesDetailWhenSelectionChangesWithPanelOpen(t *testing.T) {
	client := inboxClient(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/v1/app/jobs/2" {
			json.NewEncoder(w).Encode(api.JobDetail{Summary: &api.JobSummary{Text: "Second job summary"}})
			return
		}
		w.Write([]byte("{}"))
	})
	model := newInboxModel(client, inboxOptions{})
	model.jobs = []api.JobItem{
		{ID: 1, State: "implemented", Title: "First"},
		{ID: 2, State: "implemented", Title: "Second"},
	}
	model.detailOpen = true
	model.details[1] = "First job summary"
	model.detailDone[1] = true

	updated, cmd := model.Update(tea.KeyMsg{Type: tea.KeyDown})
	model = updated.(inboxModel)

	if model.cursor != 1 {
		t.Fatalf("cursor = %d, want 1", model.cursor)
	}
	if cmd == nil {
		t.Fatalf("expected detail fetch command")
	}
	msg := cmd().(inboxDetailMsg)
	if msg.err != nil {
		t.Fatal(msg.err)
	}
	updated, _ = model.Update(msg)
	model = updated.(inboxModel)

	if !strings.Contains(model.View(), "Second job summary") {
		t.Fatalf("view does not show fetched detail:\n%s", model.View())
	}
}

func TestInboxRetryOnlyAppliesToFailedJobs(t *testing.T) {
	client, retries := inboxActionClient(t, "/api/v1/app/jobs/8/run_again", 0)
	model := newInboxModel(client, inboxOptions{})
	model.jobs = []api.JobItem{{ID: 7, State: "implemented"}, {ID: 8, State: "failed"}}

	updated, _ := model.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("r")})
	model = updated.(inboxModel)
	if model.confirm != "" {
		t.Fatalf("unexpected retry confirmation for implemented job")
	}

	model.cursor = 1
	updated, cmd := model.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("r")})
	model = updated.(inboxModel)
	if model.confirm != "retry" || model.pendingID != 8 {
		t.Fatalf("confirm = %q pendingID = %d", model.confirm, model.pendingID)
	}
	updated, cmd = model.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("y")})
	model = updated.(inboxModel)
	msg := cmd().(inboxActionMsg)
	if msg.err != nil {
		t.Fatal(msg.err)
	}
	if got := retries.Load(); got != 1 {
		t.Fatalf("retried = %v", got)
	}
	updated, _ = model.Update(msg)
	model = updated.(inboxModel)
	if !model.isRead(8) {
		t.Fatalf("retried row was not marked read")
	}
}

func TestInboxActionErrorKeepsRow(t *testing.T) {
	model := newInboxModel(inboxClient(t, nil), inboxOptions{})
	model.jobs = []api.JobItem{{ID: 9, State: "implemented"}}

	updated, _ := model.Update(inboxActionMsg{jobID: 9, kind: "approve", handled: true, err: errors.New("nope")})
	model = updated.(inboxModel)

	if len(model.jobs) != 1 {
		t.Fatalf("jobs removed on error")
	}
	if model.err != "nope" {
		t.Fatalf("err = %q", model.err)
	}
}

func TestDetailPanelTextPrefersTestPlanArtifact(t *testing.T) {
	detail := api.JobDetail{
		Summary: &api.JobSummary{Text: "Implemented the switch."},
		Workflows: []api.WorkflowBrief{{
			Artifacts: map[string]any{
				"pr_body": "Adds a switch.\n\n## Test plan\n1. Open settings\n2. Toggle it\n\n## Notes\nNone",
			},
		}},
	}

	got := detailPanelText(detail)
	want := "Test plan:\n1. Open settings\n2. Toggle it"
	if got != want {
		t.Fatalf("detailPanelText = %q, want %q", got, want)
	}
}

func TestPagerCommandLine(t *testing.T) {
	tests := []struct {
		name      string
		goos      string
		pagerEnv  string
		wantName  string
		wantArgs  []string
		wantPager bool
	}{
		{name: "unset PAGER defaults to less on linux", goos: "linux", pagerEnv: "", wantName: "less", wantArgs: []string{}, wantPager: true},
		{name: "unset PAGER defaults to less on darwin", goos: "darwin", pagerEnv: "", wantName: "less", wantArgs: []string{}, wantPager: true},
		{name: "unset PAGER prints directly on windows", goos: "windows", pagerEnv: "", wantPager: false},
		{name: "blank PAGER prints directly on windows", goos: "windows", pagerEnv: "   ", wantPager: false},
		{name: "set PAGER honored on windows", goos: "windows", pagerEnv: "more.com", wantName: "more.com", wantArgs: []string{}, wantPager: true},
		{name: "PAGER with args split into fields", goos: "linux", pagerEnv: "less -RFX", wantName: "less", wantArgs: []string{"-RFX"}, wantPager: true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			name, args, usePager := pagerCommandLine(tt.goos, tt.pagerEnv)
			if usePager != tt.wantPager {
				t.Fatalf("usePager = %v, want %v", usePager, tt.wantPager)
			}
			if !usePager {
				return
			}
			if name != tt.wantName {
				t.Errorf("name = %q, want %q", name, tt.wantName)
			}
			if !reflect.DeepEqual(args, tt.wantArgs) {
				t.Errorf("args = %v, want %v", args, tt.wantArgs)
			}
		})
	}
}

func filterTestModel(t *testing.T) inboxModel {
	t.Helper()
	m := newInboxModel(inboxClient(t, nil), inboxOptions{})
	m.jobs = []api.JobItem{
		{ID: 1, Title: "one", State: "implemented"},
		{ID: 2, Title: "two", State: "failed"},
		{ID: 3, Title: "three", State: "implemented"},
	}
	return m
}

func pressKey(m inboxModel, key string) inboxModel {
	next, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune(key)})
	return next.(inboxModel)
}

func TestInboxFilterCyclesAndLabelsHeader(t *testing.T) {
	m := filterTestModel(t)
	if !strings.Contains(m.View(), "filter: all") || !strings.Contains(m.View(), "3 jobs") {
		t.Fatalf("unfiltered view missing label:\n%s", m.View())
	}
	m = pressKey(m, "f")
	view := m.View()
	if !strings.Contains(view, "filter: implemented") || !strings.Contains(view, "2 of 3 jobs") || strings.Contains(view, "JOB-2 ") {
		t.Fatalf("implemented view wrong:\n%s", view)
	}
	m = pressKey(m, "f")
	view = m.View()
	if !strings.Contains(view, "filter: failed") || !strings.Contains(view, "JOB-2") || strings.Contains(view, "JOB-1 ") {
		t.Fatalf("failed view wrong:\n%s", view)
	}
	m = pressKey(m, "f")
	if m.filter != inboxFilterAll || !strings.Contains(m.View(), "JOB-1") {
		t.Fatalf("filter did not wrap to all")
	}
}

func TestInboxFilterKeepsSelectionWhenStillVisible(t *testing.T) {
	m := filterTestModel(t)
	m.cursor = 2 // JOB-3
	m = pressKey(m, "f")
	if job, _ := m.selectedJob(); job.ID != 3 || m.cursor != 1 {
		t.Fatalf("selection = JOB-%d cursor %d, want JOB-3 cursor 1", job.ID, m.cursor)
	}
	m = pressKey(m, "f") // failed: JOB-3 hidden, clamp
	if job, ok := m.selectedJob(); !ok || job.ID != 2 {
		t.Fatalf("selection after clamp = %+v", job)
	}
}

func TestInboxFilterEmptyStateAndNavigation(t *testing.T) {
	m := filterTestModel(t)
	m.jobs = []api.JobItem{{ID: 1, Title: "one", State: "implemented"}}
	m = pressKey(m, "f")
	m = pressKey(m, "f")
	view := m.View()
	if !strings.Contains(view, "No failed jobs") {
		t.Fatalf("missing empty state:\n%s", view)
	}
	m = pressKey(m, "j")
	m = pressKey(m, "a")
	if _, ok := m.selectedJob(); ok || m.confirm != "" {
		t.Fatalf("actions must be inert with empty filtered list")
	}
	m = pressKey(m, "\r")
	m, _ = func() (inboxModel, tea.Cmd) {
		n, c := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
		return n.(inboxModel), c
	}()
	if m.detailOpen {
		t.Fatalf("detail must not open on empty filtered list")
	}
}

func TestInboxFilterSurvivesRefreshAndKeepsSelection(t *testing.T) {
	m := filterTestModel(t)
	m = pressKey(m, "f")
	m = pressKey(m, "j") // JOB-3
	next, _ := m.Update(inboxRefreshMsg{jobs: []api.JobItem{
		{ID: 1, Title: "one", State: "implemented"},
		{ID: 2, Title: "two", State: "failed"},
		{ID: 3, Title: "three", State: "implemented"},
		{ID: 4, Title: "four", State: "failed"},
	}})
	m = next.(inboxModel)
	if m.filter != inboxFilterImplemented {
		t.Fatalf("filter reset by refresh")
	}
	if job, _ := m.selectedJob(); job.ID != 3 {
		t.Fatalf("selected JOB-%d after refresh, want JOB-3", job.ID)
	}
	if strings.Contains(m.View(), "JOB-4") {
		t.Fatalf("failed job leaked into implemented filter")
	}
}

func TestInboxFilterDetailAndHandledState(t *testing.T) {
	m := filterTestModel(t)
	m = pressKey(m, "f")
	next, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = next.(inboxModel)
	if !m.detailOpen || !strings.Contains(m.View(), "JOB-1 · one") {
		t.Fatalf("detail not shown while filtered:\n%s", m.View())
	}
	delete(m.pending, 1)
	m.handled[1] = "approve"
	m.markRead(1, "approve")
	view := m.View()
	if !strings.Contains(view, "done: approved") {
		t.Fatalf("handled label missing under filter:\n%s", view)
	}
}

func TestInboxFilterHelpAndNarrowWidth(t *testing.T) {
	m := filterTestModel(t)
	m = pressKey(m, "?")
	if !strings.Contains(m.View(), "f cycle filter") {
		t.Fatalf("help missing filter docs")
	}
	m = pressKey(m, "f")
	m = pressKey(m, "\r")
	next, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = next.(inboxModel)
	for _, width := range []int{20, 30, 40, 60} {
		next, _ := m.Update(tea.WindowSizeMsg{Width: width})
		m = next.(inboxModel)
		view := m.View()
		if !strings.Contains(view, "filter:") || !strings.Contains(view, "implemented") {
			t.Fatalf("width %d lost filter label:\n%s", width, view)
		}
		for _, line := range strings.Split(strings.TrimRight(view, "\n"), "\n") {
			if w := lipgloss.Width(line); w > width {
				t.Fatalf("width %d: line is %d wide: %q", width, w, line)
			}
		}
	}
}
