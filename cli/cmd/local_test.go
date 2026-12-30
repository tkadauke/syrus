package cmd

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

var wsUpgrader = websocket.Upgrader{CheckOrigin: func(r *http.Request) bool { return true }}

func TestGetLocalRepoSlugHandlesAndRedactsCredentialedRemotes(t *testing.T) {
	repoRoot := t.TempDir()
	if output, err := exec.Command("git", "-C", repoRoot, "init").CombinedOutput(); err != nil {
		t.Fatalf("git init: %v: %s", err, output)
	}
	if output, err := exec.Command("git", "-C", repoRoot, "remote", "add", "origin", "https://x-access-token:ghs_SECRET@github.com/acme/repo.git").CombinedOutput(); err != nil {
		t.Fatalf("git remote add: %v: %s", err, output)
	}

	slug, err := getLocalRepoSlug(context.Background(), repoRoot)
	if err != nil || slug != "acme/repo" {
		t.Fatalf("getLocalRepoSlug() = %q, %v", slug, err)
	}

	if output, err := exec.Command("git", "-C", repoRoot, "remote", "set-url", "origin", "https://user:ghs_SECRET@example.com/acme/repo.git").CombinedOutput(); err != nil {
		t.Fatalf("git remote set-url: %v: %s", err, output)
	}
	_, err = getLocalRepoSlug(context.Background(), repoRoot)
	if err == nil || strings.Contains(err.Error(), "ghs_SECRET") {
		t.Fatalf("error = %v", err)
	}
	if !strings.Contains(err.Error(), "https://example.com/acme/repo.git") {
		t.Fatalf("error = %q", err)
	}
}

// newLocalWSServer starts a test WebSocket server. handler receives the
// upgraded connection and can exchange messages with the client.
func newLocalWSServer(t *testing.T, handler func(*websocket.Conn)) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := wsUpgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer conn.Close()
		handler(conn)
	}))
	t.Cleanup(srv.Close)
	return srv
}

// wsURL converts an httptest server URL to ws://.
func wsURL(t *testing.T, srv *httptest.Server) string {
	t.Helper()
	u, err := url.Parse(srv.URL)
	if err != nil {
		t.Fatal(err)
	}
	u.Scheme = "ws"
	u.Path = "/cable"
	return u.String()
}

// ---------------------------------------------------------------------------
// buildLocalCableURL
// ---------------------------------------------------------------------------

func TestBuildLocalCableURLConvertsHTTPtoWS(t *testing.T) {
	got, err := buildLocalCableURL("http://syrus.example.com?api_token=tok-abc")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !strings.HasPrefix(got, "ws://") {
		t.Fatalf("expected ws:// scheme, got %q", got)
	}
	if strings.Contains(got, "tok-abc") || strings.Contains(got, "api_token") {
		t.Fatalf("expected API token to be absent from URL, got %q", got)
	}
	if !strings.Contains(got, "/cable") {
		t.Fatalf("expected /cable path, got %q", got)
	}
}

func TestBuildLocalCableURLConvertsHTTPStoWSS(t *testing.T) {
	got, err := buildLocalCableURL("https://syrus.example.com")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !strings.HasPrefix(got, "wss://") {
		t.Fatalf("expected wss:// scheme, got %q", got)
	}
}

func TestBuildLocalCableURLRejectsUnknownScheme(t *testing.T) {
	_, err := buildLocalCableURL("ftp://syrus.example.com")
	if err == nil {
		t.Fatal("expected error for unsupported scheme")
	}
}

func TestLocalHandshakeErrorIncludesResponseStatusAndBody(t *testing.T) {
	response := &http.Response{
		StatusCode: http.StatusNotFound,
		Status:     "404 Not Found",
		Body:       io.NopCloser(strings.NewReader("Page not found")),
	}

	err := localHandshakeError(websocket.ErrBadHandshake, response)

	if !strings.Contains(err.Error(), "bad handshake") {
		t.Fatalf("expected handshake error, got %q", err.Error())
	}
	if !strings.Contains(err.Error(), "HTTP 404 404 Not Found") {
		t.Fatalf("expected HTTP status, got %q", err.Error())
	}
	if !strings.Contains(err.Error(), "Page not found") {
		t.Fatalf("expected response body, got %q", err.Error())
	}
}

func TestLocalCableOriginMatchesHTTPOriginForWebsocketURL(t *testing.T) {
	origin := localCableOrigin("wss://syrus.example.internal/cable?api_token=secret")

	if origin != "https://syrus.example.internal" {
		t.Fatalf("expected same-origin https origin, got %q", origin)
	}
}

func TestLocalCableOriginKeepsNonDefaultPort(t *testing.T) {
	origin := localCableOrigin("ws://localhost:3000/cable?api_token=secret")

	if origin != "http://localhost:3000" {
		t.Fatalf("expected local http origin with port, got %q", origin)
	}
}

func TestLocalDialerSendsAPITokenInAuthorizationHeader(t *testing.T) {
	headers := make(chan string, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		headers <- r.Header.Get("Authorization")
		conn, err := wsUpgrader.Upgrade(w, r, nil)
		if err == nil {
			conn.Close()
		}
	}))
	defer srv.Close()

	conn, err := localDialer(context.Background(), wsURL(t, srv), "syrus_account_token")
	if err != nil {
		t.Fatalf("unexpected dial error: %v", err)
	}
	conn.Close()

	if authorization := <-headers; authorization != "Bearer syrus_account_token" {
		t.Fatalf("expected bearer authorization header, got %q", authorization)
	}
}

// ---------------------------------------------------------------------------
// resolveLocalPath (boundary enforcement)
// ---------------------------------------------------------------------------

// canonicalTempDir returns t.TempDir() with symlinks resolved. resolveLocalPath
// returns canonical paths -- it has to, to catch a symlink that escapes the
// repo -- so expectations built from the raw temp dir only hold where temp
// dirs are not themselves behind a symlink. On macOS /var is a symlink to
// /private/var, and comparing against the raw path failed there while passing
// on Linux CI.
func canonicalTempDir(t *testing.T) string {
	t.Helper()
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatalf("resolve temp dir: %v", err)
	}
	return dir
}

func TestResolveLocalPathAllowsRelativePaths(t *testing.T) {
	root := canonicalTempDir(t)
	got, err := resolveLocalPath(root, "src/main.go")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if got != filepath.Join(root, "src/main.go") {
		t.Fatalf("got %q", got)
	}
}

func TestResolveLocalPathAllowsRepoRoot(t *testing.T) {
	root := canonicalTempDir(t)
	got, err := resolveLocalPath(root, ".")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if got != root {
		t.Fatalf("got %q, want %q", got, root)
	}
}

func TestResolveLocalPathRejectsDotDotEscape(t *testing.T) {
	root := t.TempDir()
	_, err := resolveLocalPath(root, "../etc/passwd")
	if err == nil {
		t.Fatal("expected error for path escaping repo root")
	}
}

func TestResolveLocalPathRejectsAbsolutePathOutsideRoot(t *testing.T) {
	root := t.TempDir()
	_, err := resolveLocalPath(root, "/etc/passwd")
	if err == nil {
		t.Fatal("expected error for absolute path outside repo root")
	}
}

func TestResolveLocalPathRejectsSymlinkEscape(t *testing.T) {
	root := t.TempDir()
	outside := t.TempDir()
	if err := os.WriteFile(filepath.Join(outside, "secret.txt"), []byte("secret"), 0644); err != nil {
		t.Fatalf("write outside file: %v", err)
	}
	link := filepath.Join(root, "linked-outside")
	if err := os.Symlink(outside, link); err != nil {
		t.Skipf("symlinks unavailable: %v", err)
	}

	_, err := resolveLocalPath(root, filepath.Join("linked-outside", "secret.txt"))
	if err == nil {
		t.Fatal("expected error for symlink escaping repo root")
	}
}

func TestResolveLocalPathAllowsAbsolutePathInsideRoot(t *testing.T) {
	root := canonicalTempDir(t)
	target := filepath.Join(root, "sub", "file.txt")
	got, err := resolveLocalPath(root, target)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if got != target {
		t.Fatalf("got %q, want %q", got, target)
	}
}

// ---------------------------------------------------------------------------
// executeLocalReadFile
// ---------------------------------------------------------------------------

func TestExecuteLocalReadFileReturnsContent(t *testing.T) {
	root := t.TempDir()
	if err := os.WriteFile(filepath.Join(root, "hello.txt"), []byte("world"), 0600); err != nil {
		t.Fatal(err)
	}

	params, _ := json.Marshal(readFileParams{Path: "hello.txt"})
	result := executeLocalReadFile(root, params)

	if result["error"] != nil {
		t.Fatalf("unexpected error: %v", result["error"])
	}
	if result["content"] != "world" {
		t.Fatalf("content = %q", result["content"])
	}
}

func TestExecuteLocalReadFileRejectsBoundaryEscape(t *testing.T) {
	root := t.TempDir()
	params, _ := json.Marshal(readFileParams{Path: "../secret"})
	result := executeLocalReadFile(root, params)
	if result["error"] == nil {
		t.Fatal("expected error for boundary escape")
	}
}

// ---------------------------------------------------------------------------
// executeLocalWriteFile
// ---------------------------------------------------------------------------

func TestExecuteLocalWriteFileCreatesFile(t *testing.T) {
	root := t.TempDir()
	params, _ := json.Marshal(writeFileParams{Path: "sub/new.txt", Content: "hello"})
	result := executeLocalWriteFile(root, params)
	if result["error"] != nil {
		t.Fatalf("unexpected error: %v", result["error"])
	}
	if result["success"] != true {
		t.Fatalf("expected success=true")
	}
	got, err := os.ReadFile(filepath.Join(root, "sub/new.txt"))
	if err != nil {
		t.Fatalf("file not created: %v", err)
	}
	if string(got) != "hello" {
		t.Fatalf("content = %q", got)
	}
}

func TestExecuteLocalWriteFileRejectsBoundaryEscape(t *testing.T) {
	root := t.TempDir()
	params, _ := json.Marshal(writeFileParams{Path: "../../outside.txt", Content: "x"})
	result := executeLocalWriteFile(root, params)
	if result["error"] == nil {
		t.Fatal("expected error for boundary escape")
	}
}

// ---------------------------------------------------------------------------
// executeLocalListFiles
// ---------------------------------------------------------------------------

func TestExecuteLocalListFilesReturnsEntries(t *testing.T) {
	root := t.TempDir()
	if err := os.WriteFile(filepath.Join(root, "a.txt"), []byte(""), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(root, "subdir"), 0755); err != nil {
		t.Fatal(err)
	}

	params, _ := json.Marshal(listFilesParams{Path: "."})
	result := executeLocalListFiles(root, params)
	if result["error"] != nil {
		t.Fatalf("unexpected error: %v", result["error"])
	}
	files, ok := result["files"].([]map[string]any)
	if !ok {
		t.Fatalf("files is not []map[string]any: %T", result["files"])
	}
	names := map[string]bool{}
	for _, f := range files {
		names[f["name"].(string)] = f["is_dir"].(bool)
	}
	if !names["subdir"] {
		t.Fatal("expected subdir to be a directory")
	}
	if names["a.txt"] {
		t.Fatal("expected a.txt to not be a directory")
	}
}

func TestExecuteLocalListFilesDefaultsToRoot(t *testing.T) {
	root := t.TempDir()
	if err := os.WriteFile(filepath.Join(root, "readme.md"), []byte(""), 0600); err != nil {
		t.Fatal(err)
	}

	params, _ := json.Marshal(listFilesParams{})
	result := executeLocalListFiles(root, params)
	if result["error"] != nil {
		t.Fatalf("unexpected error: %v", result["error"])
	}
}

// ---------------------------------------------------------------------------
// executeLocalRunCommand
// ---------------------------------------------------------------------------

func TestExecuteLocalRunCommandCapturesStdout(t *testing.T) {
	root := t.TempDir()
	params, _ := json.Marshal(runCommandParams{Command: "echo hello"})
	result := executeLocalRunCommand(context.Background(), root, params)
	if result["error"] != nil {
		t.Fatalf("unexpected error: %v", result["error"])
	}
	if !strings.Contains(result["stdout"].(string), "hello") {
		t.Fatalf("stdout = %q", result["stdout"])
	}
	if result["exit_code"].(int) != 0 {
		t.Fatalf("exit_code = %v", result["exit_code"])
	}
}

func TestExecuteLocalRunCommandCapturesNonZeroExit(t *testing.T) {
	root := t.TempDir()
	params, _ := json.Marshal(runCommandParams{Command: "exit 42"})
	result := executeLocalRunCommand(context.Background(), root, params)
	if result["error"] != nil {
		t.Fatalf("unexpected error: %v", result["error"])
	}
	if result["exit_code"].(int) != 42 {
		t.Fatalf("exit_code = %v", result["exit_code"])
	}
}

func TestExecuteLocalRunCommandRespectTimeout(t *testing.T) {
	root := t.TempDir()
	// 200ms timeout + 500ms WaitDelay headroom = should finish well under 3 seconds.
	params, _ := json.Marshal(runCommandParams{Command: "sleep 60", TimeoutMS: 200})
	start := time.Now()
	result := executeLocalRunCommand(context.Background(), root, params)
	elapsed := time.Since(start)
	if elapsed > 3*time.Second {
		t.Fatalf("command did not timeout in time: %v", elapsed)
	}
	// On a timeout the result carries an error (context kill) or a non-zero exit.
	hasOutcome := result["error"] != nil || result["exit_code"] != nil
	if !hasOutcome {
		t.Fatalf("expected result to contain error or exit_code, got: %v", result)
	}
	if result["killed"] != true {
		t.Fatalf("expected killed=true on timeout, got: %v", result)
	}
}

// runCommandParams' JSON key must be "command" to match the real wire shape
// LocalTunnelChannel#dispatch_tool_call transmits (RunCommandTool's MCP
// input_schema uses `command`, not `cmd`) -- decoding from a literal JSON
// string here, instead of round-tripping through the same struct, is what
// would have caught the "cmd"/"command" key mismatch this fixes.
func TestExecuteLocalRunCommandDecodesCommandKey(t *testing.T) {
	root := t.TempDir()
	result := executeLocalRunCommand(context.Background(), root, json.RawMessage(`{"command":"echo hello"}`))
	if result["error"] != nil {
		t.Fatalf("unexpected error: %v", result["error"])
	}
	if !strings.Contains(result["stdout"].(string), "hello") {
		t.Fatalf("stdout = %q", result["stdout"])
	}
}

// Wait for the shell to signal that it is running before cancelling it.
// The ticker only polls the marker. The deadline guards against a hung command.
func waitForLocalCommand(root string) error {
	ticker := time.NewTicker(10 * time.Millisecond)
	defer ticker.Stop()
	guard := time.NewTimer(time.Minute)
	defer guard.Stop()
	for {
		select {
		case <-ticker.C:
			if _, err := os.Stat(filepath.Join(root, "started")); !os.IsNotExist(err) {
				return err
			}
		case <-guard.C:
			return context.DeadlineExceeded
		}
	}
}

func TestExecuteLocalRunCommandCancelledByContext(t *testing.T) {
	root := t.TempDir()
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	// Keep a child holding the output pipes after cancellation kills its parent.
	// Only cleanup releases the child, so waiting for pipe EOF would hang.
	fifo := filepath.Join(root, "release")
	if err := exec.Command("mkfifo", fifo).Run(); err != nil {
		t.Fatal(err)
	}
	release, err := os.OpenFile(fifo, os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { release.Close() })
	params, _ := json.Marshal(runCommandParams{Command: `sh -c 'touch started && read signal' < release & wait`})

	done := make(chan map[string]any, 1)
	go func() { done <- executeLocalRunCommand(ctx, root, params) }()

	if err := waitForLocalCommand(root); err != nil {
		t.Fatalf("command never started: %v", err)
	}
	cancel()

	select {
	case result := <-done:
		if result["killed"] != true {
			t.Fatalf("expected killed=true on cancellation, got: %v", result)
		}
	case <-time.After(time.Minute):
		t.Fatal("cancellation waited for a child holding the output pipes")
	}
}

// ---------------------------------------------------------------------------
// Local activity formatting
// ---------------------------------------------------------------------------

func TestLocalToolCallDisplayIncludesUsefulToolDetails(t *testing.T) {
	input, _ := json.Marshal(readFileParams{Path: "app/models/job.rb"})
	call := localToolCallMsg{Tool: "read_file", Input: input}

	if got := localToolCallDisplay(call); got != "read_file(app/models/job.rb)" {
		t.Fatalf("display = %q", got)
	}

	input, _ = json.Marshal(runCommandParams{Command: "bin/rails test test/models/job_test.rb"})
	call = localToolCallMsg{Tool: "run_command", Input: input}

	if got := localToolCallDisplay(call); got != "run_command(bin/rails test test/models/job_test.rb)" {
		t.Fatalf("display = %q", got)
	}
}

func TestLocalRunCommandSummaryIncludesExitAndShortOutput(t *testing.T) {
	result := map[string]any{
		"stdout":    "hello\nworld\n",
		"stderr":    "warning\n",
		"exit_code": 7,
	}

	got := localRunCommandSummary(result)

	for _, want := range []string{"exit 7", "stdout: hello world", "stderr: warning"} {
		if !strings.Contains(got, want) {
			t.Fatalf("summary %q does not contain %q", got, want)
		}
	}
}

func TestLocalActivityTruncatesLongText(t *testing.T) {
	got := truncateLocalActivity(strings.Repeat("x", localActivityPreviewRunes+20))

	if len([]rune(got)) != localActivityPreviewRunes {
		t.Fatalf("truncated length = %d", len([]rune(got)))
	}
	if !strings.HasSuffix(got, "…") {
		t.Fatalf("expected ellipsis suffix, got %q", got)
	}
}

// ---------------------------------------------------------------------------
// Connection loop with mock WebSocket server
// ---------------------------------------------------------------------------

// subscribeIdentifier reads the client's "subscribe" command and returns its
// decoded identifier, so tests can assert chat_session_id/tunnel_token made
// it into the Action Cable subscribe frame.
func subscribeIdentifier(t *testing.T, conn *websocket.Conn) map[string]any {
	t.Helper()
	_, raw, err := conn.ReadMessage()
	if err != nil {
		t.Fatalf("reading subscribe command: %v", err)
	}
	var cmd struct {
		Identifier string `json:"identifier"`
	}
	if err := json.Unmarshal(raw, &cmd); err != nil {
		t.Fatalf("decoding subscribe command: %v", err)
	}
	var identifier map[string]any
	if err := json.Unmarshal([]byte(cmd.Identifier), &identifier); err != nil {
		t.Fatalf("decoding subscribe identifier: %v", err)
	}
	return identifier
}

func TestLocalConnectAndServeSendsChatSessionAndTokenInSubscribeIdentifier(t *testing.T) {
	var gotIdentifier map[string]any
	handled := make(chan struct{})
	srv := newLocalWSServer(t, func(conn *websocket.Conn) {
		defer close(handled)
		conn.WriteJSON(map[string]string{"type": "welcome"})
		gotIdentifier = subscribeIdentifier(t, conn)
		conn.WriteJSON(map[string]string{"type": "reject_subscription"})
	})

	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()

	localConnectAndServe(ctx, &strings.Builder{}, wsURL(t, srv), "api-token", t.TempDir(), "acme/widget", "main", 42, "tok-abc") //nolint:errcheck
	select {
	case <-handled:
	case <-ctx.Done():
		t.Fatal("WebSocket server did not finish handling the client frame")
	}

	if gotIdentifier["chat_session_id"] != float64(42) {
		t.Fatalf("chat_session_id = %v", gotIdentifier["chat_session_id"])
	}
	if gotIdentifier["tunnel_token"] != "tok-abc" {
		t.Fatalf("tunnel_token = %v", gotIdentifier["tunnel_token"])
	}
}

func TestLocalConnectAndServeHandlesConnected(t *testing.T) {
	srv := newLocalWSServer(t, func(conn *websocket.Conn) {
		// Send welcome.
		conn.WriteJSON(map[string]string{"type": "welcome"})
		// Read subscribe.
		conn.ReadMessage() //nolint:errcheck
		// Send confirm.
		conn.WriteJSON(map[string]string{"type": "confirm_subscription", "identifier": `{"channel":"LocalTunnelChannel"}`})
		// Read connect message.
		conn.ReadMessage() //nolint:errcheck
		// Send connected — matches LocalTunnelChannel#handle_connect's transmit({ type: "connected" }).
		conn.WriteJSON(map[string]any{
			"identifier": `{"channel":"LocalTunnelChannel"}`,
			"message":    map[string]any{"type": "connected"},
		})
		// Close gracefully.
		conn.WriteMessage(websocket.CloseMessage, websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""))
	})

	var out strings.Builder
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()

	localConnectAndServe(ctx, &out, wsURL(t, srv), "api-token", t.TempDir(), "acme/widget", "main", 42, "tok-abc") //nolint:errcheck

	if !strings.Contains(out.String(), "chat session #42") {
		t.Fatalf("output = %q", out.String())
	}
}

func TestLocalConnectAndServeSendsConnectWithRepoAndBranch(t *testing.T) {
	var gotConnect map[string]any
	handled := make(chan struct{})
	srv := newLocalWSServer(t, func(conn *websocket.Conn) {
		defer close(handled)
		conn.WriteJSON(map[string]string{"type": "welcome"})
		conn.ReadMessage() //nolint:errcheck
		conn.WriteJSON(map[string]string{"type": "confirm_subscription", "identifier": `{"channel":"LocalTunnelChannel"}`})

		_, raw, _ := conn.ReadMessage()
		var envelope struct {
			Data string `json:"data"`
		}
		if err := json.Unmarshal(raw, &envelope); err == nil {
			json.Unmarshal([]byte(envelope.Data), &gotConnect)
		}
		conn.WriteMessage(websocket.CloseMessage, websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""))
	})

	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()

	root := canonicalTempDir(t)
	localConnectAndServe(ctx, &strings.Builder{}, wsURL(t, srv), "api-token", root, "acme/widget", "feat-branch", 42, "tok-abc") //nolint:errcheck
	select {
	case <-handled:
	case <-ctx.Done():
		t.Fatal("WebSocket server did not finish handling the client frame")
	}

	if gotConnect["workspace_root"] != root {
		t.Fatalf("workspace_root = %v, want %v", gotConnect["workspace_root"], root)
	}

	if gotConnect["type"] != "connect" {
		t.Fatalf("type = %v", gotConnect["type"])
	}
	if gotConnect["repo"] != "acme/widget" {
		t.Fatalf("repo = %v", gotConnect["repo"])
	}
	if gotConnect["branch"] != "feat-branch" {
		t.Fatalf("branch = %v", gotConnect["branch"])
	}
}

func TestLocalConnectAndServeRespondsToPing(t *testing.T) {
	var gotPong map[string]any
	handled := make(chan struct{})
	srv := newLocalWSServer(t, func(conn *websocket.Conn) {
		defer close(handled)
		conn.WriteJSON(map[string]string{"type": "welcome"})
		conn.ReadMessage() //nolint:errcheck
		conn.WriteJSON(map[string]string{"type": "confirm_subscription", "identifier": `{"channel":"LocalTunnelChannel"}`})
		conn.ReadMessage() // connect

		conn.WriteJSON(map[string]any{
			"identifier": `{"channel":"LocalTunnelChannel"}`,
			"message":    map[string]any{"type": "ping"},
		})

		_, raw, _ := conn.ReadMessage()
		var envelope struct {
			Data string `json:"data"`
		}
		if err := json.Unmarshal(raw, &envelope); err == nil {
			json.Unmarshal([]byte(envelope.Data), &gotPong)
		}
		conn.WriteMessage(websocket.CloseMessage, websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""))
	})

	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()

	localConnectAndServe(ctx, &strings.Builder{}, wsURL(t, srv), "api-token", t.TempDir(), "acme/widget", "main", 42, "tok-abc") //nolint:errcheck
	select {
	case <-handled:
	case <-ctx.Done():
		t.Fatal("WebSocket server did not finish handling the client frame")
	}

	if gotPong["type"] != "pong" {
		t.Fatalf("expected a pong reply, got %v", gotPong)
	}
}

func TestLocalConnectAndServeReturnsErrorOnDisconnectedFrame(t *testing.T) {
	srv := newLocalWSServer(t, func(conn *websocket.Conn) {
		conn.WriteJSON(map[string]string{"type": "welcome"})
		conn.ReadMessage() //nolint:errcheck
		conn.WriteJSON(map[string]string{"type": "confirm_subscription", "identifier": `{"channel":"LocalTunnelChannel"}`})
		conn.ReadMessage() // connect

		conn.WriteJSON(map[string]any{
			"identifier": `{"channel":"LocalTunnelChannel"}`,
			"message":    map[string]any{"type": "disconnected", "reason": "heartbeat_timeout"},
		})
	})

	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()

	err := localConnectAndServe(ctx, &strings.Builder{}, wsURL(t, srv), "api-token", t.TempDir(), "acme/widget", "main", 42, "tok-abc")
	if err == nil {
		t.Fatal("expected error on disconnected frame")
	}
	if !strings.Contains(err.Error(), "heartbeat_timeout") {
		t.Fatalf("error = %q", err.Error())
	}
}

func TestLocalConnectAndServeExecutesToolCallAndReturnsResult(t *testing.T) {
	root := t.TempDir()
	if err := os.WriteFile(filepath.Join(root, "hello.txt"), []byte("hi there"), 0600); err != nil {
		t.Fatal(err)
	}

	var toolResultReceived map[string]any

	handled := make(chan struct{})
	srv := newLocalWSServer(t, func(conn *websocket.Conn) {
		defer close(handled)
		conn.WriteJSON(map[string]string{"type": "welcome"})
		conn.ReadMessage() //nolint:errcheck
		conn.WriteJSON(map[string]string{"type": "confirm_subscription", "identifier": `{"channel":"LocalTunnelChannel"}`})
		conn.ReadMessage() // connect
		// Send a connected message first.
		conn.WriteJSON(map[string]any{
			"identifier": `{"channel":"LocalTunnelChannel"}`,
			"message":    map[string]any{"type": "connected"},
		})
		// Send a tool_call — matches LocalTunnelChannel#dispatch_tool_call's
		// transmit({ type: "tool_call", tool_use_id:, tool:, input: }).
		input, _ := json.Marshal(readFileParams{Path: "hello.txt"})
		conn.WriteJSON(map[string]any{
			"identifier": `{"channel":"LocalTunnelChannel"}`,
			"message": map[string]any{
				"type":        "tool_call",
				"tool_use_id": "call-1",
				"tool":        "read_file",
				"input":       json.RawMessage(input),
			},
		})
		// Read the tool_result response.
		_, raw, _ := conn.ReadMessage()
		var envelope struct {
			Data string `json:"data"`
		}
		if err := json.Unmarshal(raw, &envelope); err == nil {
			json.Unmarshal([]byte(envelope.Data), &toolResultReceived)
		}
		conn.WriteMessage(websocket.CloseMessage, websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""))
	})

	var out strings.Builder
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()

	localConnectAndServe(ctx, &out, wsURL(t, srv), "api-token", root, "acme/widget", "main", 42, "tok-abc") //nolint:errcheck
	select {
	case <-handled:
	case <-ctx.Done():
		t.Fatal("WebSocket server did not finish handling the client frame")
	}

	if toolResultReceived == nil {
		t.Fatal("did not receive tool result")
	}
	if toolResultReceived["type"] != "tool_result" {
		t.Fatalf("type = %v", toolResultReceived["type"])
	}
	if toolResultReceived["tool_use_id"] != "call-1" {
		t.Fatalf("tool_use_id = %v", toolResultReceived["tool_use_id"])
	}
	content, _ := toolResultReceived["content"].(map[string]any)
	if content["content"] != "hi there" {
		t.Fatalf("content = %v", content["content"])
	}

	gotOutput := out.String()
	if !strings.Contains(gotOutput, "› read_file(hello.txt)") {
		t.Fatalf("expected read_file start activity, got %q", gotOutput)
	}
	if !strings.Contains(gotOutput, "⎿ read 8 bytes") {
		t.Fatalf("expected read_file completion activity, got %q", gotOutput)
	}
}

func TestLocalConnectAndServePrintsRunCommandActivity(t *testing.T) {
	root := t.TempDir()
	var toolResultReceived map[string]any

	handled := make(chan struct{})
	srv := newLocalWSServer(t, func(conn *websocket.Conn) {
		defer close(handled)
		conn.WriteJSON(map[string]string{"type": "welcome"})
		conn.ReadMessage() //nolint:errcheck
		conn.WriteJSON(map[string]string{"type": "confirm_subscription", "identifier": `{"channel":"LocalTunnelChannel"}`})
		conn.ReadMessage() // connect
		conn.WriteJSON(map[string]any{
			"identifier": `{"channel":"LocalTunnelChannel"}`,
			"message":    map[string]any{"type": "connected"},
		})

		input, _ := json.Marshal(runCommandParams{Command: "printf hello"})
		conn.WriteJSON(map[string]any{
			"identifier": `{"channel":"LocalTunnelChannel"}`,
			"message": map[string]any{
				"type":        "tool_call",
				"tool_use_id": "call-run-1",
				"tool":        "run_command",
				"input":       json.RawMessage(input),
			},
		})

		_, raw, _ := conn.ReadMessage()
		var envelope struct {
			Data string `json:"data"`
		}
		if err := json.Unmarshal(raw, &envelope); err == nil {
			json.Unmarshal([]byte(envelope.Data), &toolResultReceived)
		}
		conn.WriteMessage(websocket.CloseMessage, websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""))
	})

	var out strings.Builder
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()

	localConnectAndServe(ctx, &out, wsURL(t, srv), "api-token", root, "acme/widget", "main", 42, "tok-abc") //nolint:errcheck
	select {
	case <-handled:
	case <-ctx.Done():
		t.Fatal("WebSocket server did not finish handling the client frame")
	}

	if toolResultReceived == nil {
		t.Fatal("did not receive tool result")
	}

	gotOutput := out.String()
	if !strings.Contains(gotOutput, "› run_command(printf hello)") {
		t.Fatalf("expected run_command start activity, got %q", gotOutput)
	}
	if !strings.Contains(gotOutput, "⎿ exit 0 stdout: hello") {
		t.Fatalf("expected run_command completion activity, got %q", gotOutput)
	}
}

func TestLocalConnectAndServePrintsFailureActivity(t *testing.T) {
	root := t.TempDir()

	srv := newLocalWSServer(t, func(conn *websocket.Conn) {
		conn.WriteJSON(map[string]string{"type": "welcome"})
		conn.ReadMessage() //nolint:errcheck
		conn.WriteJSON(map[string]string{"type": "confirm_subscription", "identifier": `{"channel":"LocalTunnelChannel"}`})
		conn.ReadMessage() // connect
		conn.WriteJSON(map[string]any{
			"identifier": `{"channel":"LocalTunnelChannel"}`,
			"message":    map[string]any{"type": "connected"},
		})

		input, _ := json.Marshal(runCommandParams{Command: "echo nope >&2; exit 3"})
		conn.WriteJSON(map[string]any{
			"identifier": `{"channel":"LocalTunnelChannel"}`,
			"message": map[string]any{
				"type":        "tool_call",
				"tool_use_id": "call-run-fail-1",
				"tool":        "run_command",
				"input":       json.RawMessage(input),
			},
		})

		conn.ReadMessage() // tool_result
		conn.WriteMessage(websocket.CloseMessage, websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""))
	})

	var out strings.Builder
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()

	localConnectAndServe(ctx, &out, wsURL(t, srv), "api-token", root, "acme/widget", "main", 42, "tok-abc") //nolint:errcheck

	gotOutput := out.String()
	if !strings.Contains(gotOutput, "⎿ ✗ exit 3 stderr: nope") {
		t.Fatalf("expected failing run_command activity, got %q", gotOutput)
	}
}

// TestLocalConnectAndServeCancelsInFlightRunCommand exercises the
// the chat shell-command cancellation feature `!` command stop control end-to-end at the daemon level: a
// "cancel_tool_call" frame (LocalTunnelChannel#handle_cancel_broadcast) for
// an in-flight run_command tool_use_id must kill just that command and
// return a "killed": true result promptly, without waiting for the command's
// own (much longer) natural completion.
func TestLocalConnectAndServeCancelsInFlightRunCommand(t *testing.T) {
	root := t.TempDir()
	var toolResultReceived map[string]any

	handled := make(chan struct{})
	srv := newLocalWSServer(t, func(conn *websocket.Conn) {
		defer close(handled)
		conn.WriteJSON(map[string]string{"type": "welcome"})
		conn.ReadMessage() //nolint:errcheck
		conn.WriteJSON(map[string]string{"type": "confirm_subscription", "identifier": `{"channel":"LocalTunnelChannel"}`})
		conn.ReadMessage() // connect
		conn.WriteJSON(map[string]any{
			"identifier": `{"channel":"LocalTunnelChannel"}`,
			"message":    map[string]any{"type": "connected"},
		})

		input, _ := json.Marshal(runCommandParams{Command: "touch started; exec sleep 120"})
		conn.WriteJSON(map[string]any{
			"identifier": `{"channel":"LocalTunnelChannel"}`,
			"message": map[string]any{
				"type":        "tool_call",
				"tool_use_id": "call-cancel-1",
				"tool":        "run_command",
				"input":       json.RawMessage(input),
			},
		})
		if err := waitForLocalCommand(root); err != nil {
			t.Errorf("command never started: %v", err)
			return
		}

		conn.WriteJSON(map[string]any{
			"identifier": `{"channel":"LocalTunnelChannel"}`,
			"message": map[string]any{
				"type":        "cancel_tool_call",
				"tool_use_id": "call-cancel-1",
			},
		})

		_, raw, _ := conn.ReadMessage()
		var envelope struct {
			Data string `json:"data"`
		}
		if err := json.Unmarshal(raw, &envelope); err == nil {
			json.Unmarshal([]byte(envelope.Data), &toolResultReceived)
		}
		conn.WriteMessage(websocket.CloseMessage, websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""))
	})

	var out strings.Builder
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()

	localConnectAndServe(ctx, &out, wsURL(t, srv), "api-token", root, "acme/widget", "main", 42, "tok-abc") //nolint:errcheck
	select {
	case <-handled:
	case <-ctx.Done():
		t.Fatal("WebSocket server did not finish handling the client frame")
	}

	if toolResultReceived == nil {
		t.Fatal("did not receive tool result")
	}
	if toolResultReceived["tool_use_id"] != "call-cancel-1" {
		t.Fatalf("tool_use_id = %v", toolResultReceived["tool_use_id"])
	}
	content, _ := toolResultReceived["content"].(map[string]any)
	if content["killed"] != true {
		t.Fatalf("content = %v", content)
	}

	gotOutput := out.String()
	if !strings.Contains(gotOutput, "› run_command(touch started; exec sleep 120)") {
		t.Fatalf("expected cancellation start activity, got %q", gotOutput)
	}
	if !strings.Contains(gotOutput, "⎿ ✗ exit") || !strings.Contains(gotOutput, "killed") {
		t.Fatalf("expected cancellation completion activity, got %q", gotOutput)
	}
}

func TestLocalConnectAndServeCancelsToolCallWhenConnectionDrops(t *testing.T) {
	root := t.TempDir()
	var out strings.Builder

	srv := newLocalWSServer(t, func(conn *websocket.Conn) {
		conn.WriteJSON(map[string]string{"type": "welcome"})
		conn.ReadMessage() //nolint:errcheck
		conn.WriteJSON(map[string]string{"type": "confirm_subscription", "identifier": `{"channel":"LocalTunnelChannel"}`})
		conn.ReadMessage() // connect

		input, _ := json.Marshal(runCommandParams{Command: "echo $$ > pid; touch started; exec sleep 120"})
		conn.WriteJSON(map[string]any{
			"identifier": `{"channel":"LocalTunnelChannel"}`,
			"message": map[string]any{
				"type":        "tool_call",
				"tool_use_id": "call-dropped-1",
				"tool":        "run_command",
				"input":       json.RawMessage(input),
			},
		})
		if err := waitForLocalCommand(root); err != nil {
			t.Errorf("command never started: %v", err)
			return
		}
		conn.WriteMessage(websocket.CloseMessage, websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""))
	})

	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()

	err := localConnectAndServe(ctx, &out, wsURL(t, srv), "api-token", root, "acme/widget", "main", 42, "tok-abc")
	if err == nil || ctx.Err() != nil {
		t.Fatalf("expected connection drop before deadline, got %v (context: %v)", err, ctx.Err())
	}
	// exec preserves the shell PID, so a successful signal probe means
	// the command survived even if the client logged a cancellation.
	probe := exec.Command("sh", "-c", `read pid < pid && test -n "$pid" && ! kill -0 "$pid" 2>/dev/null`)
	probe.Dir = root
	if err := probe.Run(); err != nil {
		t.Fatalf("command still running or missing PID after disconnect: %v", err)
	}
	if !strings.Contains(out.String(), "killed") {
		t.Fatalf("connection returned without joining the killed command: %q", out.String())
	}
}

func TestLocalConnectAndServeReturnsErrorOnRejectSubscription(t *testing.T) {
	srv := newLocalWSServer(t, func(conn *websocket.Conn) {
		conn.WriteJSON(map[string]string{"type": "welcome"})
		conn.ReadMessage() //nolint:errcheck
		// The real Action Cable per-channel rejection frame — sent when
		// LocalTunnelChannel#subscribed calls reject.
		conn.WriteJSON(map[string]string{"type": "reject_subscription"})
	})

	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()

	err := localConnectAndServe(ctx, &strings.Builder{}, wsURL(t, srv), "api-token", t.TempDir(), "acme/widget", "main", 42, "tok-abc")
	if err == nil {
		t.Fatal("expected error on subscription rejection")
	}
	if !strings.Contains(err.Error(), "pairing rejected") {
		t.Fatalf("error = %q", err.Error())
	}
	if !strings.Contains(err.Error(), "42") {
		t.Fatalf("error should mention the chat session id: %q", err.Error())
	}
}

func TestLocalConnectAndServeReturnsErrorOnConnectionLevelDisconnect(t *testing.T) {
	srv := newLocalWSServer(t, func(conn *websocket.Conn) {
		conn.WriteJSON(map[string]string{"type": "welcome"})
		conn.ReadMessage() //nolint:errcheck
		conn.WriteJSON(map[string]string{"type": "disconnect", "reason": "unauthorized"})
	})

	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()

	err := localConnectAndServe(ctx, &strings.Builder{}, wsURL(t, srv), "api-token", t.TempDir(), "acme/widget", "main", 42, "tok-abc")
	if err == nil {
		t.Fatal("expected error on connection-level disconnect")
	}
	if !strings.Contains(err.Error(), "local_mode feature") {
		t.Fatalf("error = %q", err.Error())
	}
}

type reconnectOutput struct {
	buffer strings.Builder
	cancel context.CancelFunc
}

func (out *reconnectOutput) Write(p []byte) (int, error) {
	n, err := out.buffer.Write(p)
	if strings.Contains(out.buffer.String(), "Reconnecting...") {
		out.cancel()
	}
	return n, err
}

func TestRunLocalWithReconnectPrintsUnderlyingErrorBeforeReconnecting(t *testing.T) {
	srv := newLocalWSServer(t, func(conn *websocket.Conn) {
		conn.WriteJSON(map[string]string{"type": "welcome"})
		conn.ReadMessage() //nolint:errcheck
		conn.WriteJSON(map[string]string{"type": "reject_subscription"})
	})

	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()

	out := reconnectOutput{cancel: cancel}
	runLocalWithReconnect(ctx, &out, wsURL(t, srv), "api-token", t.TempDir(), "acme/widget", "main", 42, "tok-abc") //nolint:errcheck

	if !strings.Contains(out.buffer.String(), "pairing rejected") {
		t.Fatalf("expected the underlying error to be printed, got %q", out.buffer.String())
	}
	if !strings.Contains(out.buffer.String(), "Reconnecting...") {
		t.Fatalf("expected Reconnecting..., got %q", out.buffer.String())
	}
}

func TestLocalCommandFailsWithoutChatOrToken(t *testing.T) {
	command := NewRootCommand()
	command.SetOut(&strings.Builder{})
	command.SetErr(&strings.Builder{})
	command.SetArgs([]string{"local", "--dir", t.TempDir()})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error when --chat/--token are missing")
	}
	if !strings.Contains(err.Error(), "--chat and --token are required") {
		t.Fatalf("error = %q", err.Error())
	}
}

func TestLocalCommandFailsWithoutCredentials(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	command := NewRootCommand()
	command.SetOut(&strings.Builder{})
	command.SetErr(&strings.Builder{})
	command.SetArgs([]string{"local", "--dir", t.TempDir(), "--chat", "42", "--token", "tok-abc"})

	err := command.Execute()
	if err == nil {
		t.Fatal("expected error when credentials are missing")
	}
}
