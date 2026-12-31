package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

type stubRenderer struct{}

func (stubRenderer) Render(markdown string) (string, error) {
	return "rendered:" + markdown, nil
}

func TestListChatsSendsBearerToken(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/v1/app/chats/new" {
			w.Write([]byte(`{"repositories":[{"id":7,"slug":"tkadauke/syrus"}]}`))
			return
		}
		if r.URL.Path != "/api/v1/app/chats" {
			t.Fatalf("path = %s", r.URL.Path)
		}
		if got := r.Header.Get("Authorization"); got != "Bearer secret-token" {
			t.Fatalf("Authorization = %q", got)
		}
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(`{"groups":[{"key":"repository-7","chats":[{"id":42,"title":"Planning","repository":{"id":7,"slug":"tkadauke/syrus"}}]}],"repositories":[{"id":7,"slug":"tkadauke/syrus"}]}`))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}

	list, err := client.ListChats(context.Background())
	if err != nil {
		t.Fatalf("ListChats returned error: %v", err)
	}
	if len(list.Chats) != 1 || list.Chats[0].ID != 42 {
		t.Fatalf("chats = %#v", list.Chats)
	}
	if len(list.Repositories) != 1 || list.Repositories[0].Slug != "tkadauke/syrus" {
		t.Fatalf("repositories = %#v", list.Repositories)
	}
}

func TestListChatsDeduplicatesGroupedChats(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/v1/app/chats/new" {
			w.Write([]byte(`{"repositories":[{"id":7,"slug":"tkadauke/syrus"}]}`))
			return
		}
		if r.URL.Path != "/api/v1/app/chats" {
			t.Fatalf("path = %s", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(`{"groups":[{"key":"status-active","chats":[{"id":42,"title":"Planning"}]},{"key":"repository-7","chats":[{"id":42,"title":"Planning"},{"id":43,"title":"Follow up"}]}],"repositories":[{"id":7,"slug":"tkadauke/syrus"}]}`))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}

	list, err := client.ListChats(context.Background())
	if err != nil {
		t.Fatalf("ListChats returned error: %v", err)
	}
	if len(list.Chats) != 2 || list.Chats[0].ID != 42 || list.Chats[1].ID != 43 {
		t.Fatalf("chats = %#v", list.Chats)
	}
}

func TestCreateChatPostsRepositoryID(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/app/chats" {
			t.Fatalf("path = %s", r.URL.Path)
		}
		var payload CreateChatRequest
		if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
			t.Fatal(err)
		}
		if payload.RepositoryID != 7 {
			t.Fatalf("repository_id = %d", payload.RepositoryID)
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusCreated)
		w.Write([]byte(`{"chat":{"id":99,"title":"syrus","repository":{"id":7,"slug":"tkadauke/syrus"}}}`))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}

	chat, err := client.CreateChat(context.Background(), 7)
	if err != nil {
		t.Fatalf("CreateChat returned error: %v", err)
	}
	if chat.ID != 99 {
		t.Fatalf("chat ID = %d", chat.ID)
	}
}

func TestGetChatFetchesMessages(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/app/chats/42" {
			t.Fatalf("path = %s", r.URL.Path)
		}
		if got := r.Header.Get("Authorization"); got != "Bearer secret-token" {
			t.Fatalf("Authorization = %q", got)
		}
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(`{"chat":{"id":42,"title":"Planning"},"has_more_older":true,"messages":[{"id":7,"role":"assistant","text":"Ave"}]}`))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}

	payload, err := client.GetChat(context.Background(), "42")
	if err != nil {
		t.Fatalf("GetChat returned error: %v", err)
	}
	if payload.Chat.ID != 42 || !payload.HasMoreOlder || len(payload.Messages) != 1 || payload.Messages[0].Text != "Ave" {
		t.Fatalf("payload = %#v", payload)
	}
}

func TestGetChatMessagesSendsBeforeCursor(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/app/chats/42/messages" {
			t.Fatalf("path = %s", r.URL.Path)
		}
		if got := r.URL.Query().Get("before"); got != "12" {
			t.Fatalf("before = %q", got)
		}
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(`{"has_more_older":false,"messages":[{"id":3,"role":"user","text":"Salve"}]}`))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}

	payload, err := client.GetChatMessages(context.Background(), "42", 12)
	if err != nil {
		t.Fatalf("GetChatMessages returned error: %v", err)
	}
	if payload.HasMoreOlder || len(payload.Messages) != 1 || payload.Messages[0].ID != 3 {
		t.Fatalf("payload = %#v", payload)
	}
}

func TestParseChatStreamDispatchesMultilineSSEEvents(t *testing.T) {
	var events []ChatStreamEvent
	err := ParseChatStream(strings.NewReader("event: text_chunk\ndata: {\"content\":\"hello\"}\n\nevent: turn_complete\ndata: {}\n\n"), func(event ChatStreamEvent) error {
		events = append(events, event)
		return nil
	})
	if err != nil {
		t.Fatalf("ParseChatStream returned error: %v", err)
	}
	if len(events) != 2 {
		t.Fatalf("events = %d", len(events))
	}
	if events[0].Event != "text_chunk" || string(events[0].Data) != `{"content":"hello"}` {
		t.Fatalf("first event = %#v", events[0])
	}
	if events[1].Event != "turn_complete" {
		t.Fatalf("second event = %#v", events[1])
	}
}

func TestStreamTurnPostsContentAndRendersTextChunks(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/app/chats/42/message" {
			t.Fatalf("path = %s", r.URL.Path)
		}
		if got := r.Header.Get("Authorization"); got != "Bearer secret-token" {
			t.Fatalf("Authorization = %q", got)
		}
		if got := r.Header.Get("Accept"); got != "text/event-stream" {
			t.Fatalf("Accept = %q", got)
		}
		var body struct {
			Content string `json:"content"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.Content != "Map **Rome**" {
			t.Errorf("unexpected chat content: %v, %v", body, err)
		}
		w.Header().Set("Content-Type", "text/event-stream")
		w.Write([]byte("event: text_chunk\ndata: {\"content\":\"**Done**\"}\n\n"))
		w.Write([]byte("event: turn_complete\ndata: {}\n\n"))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}
	out := &bytes.Buffer{}
	err = client.StreamTurn(context.Background(), "42", "Map **Rome**", StreamTurnOptions{
		Out:      out,
		Renderer: stubRenderer{},
	})
	if err != nil {
		t.Fatalf("StreamTurn returned error: %v", err)
	}
	if got := out.String(); got != "rendered:**Done**\n" {
		t.Fatalf("output = %q", got)
	}
}

func TestStreamTurnDispatchesProposalEventsWithoutRenderingPlaceholderText(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/app/chats/42/message" {
			t.Fatalf("path = %s", r.URL.Path)
		}

		w.Header().Set("Content-Type", "text/event-stream")
		w.Write([]byte("event: text_chunk\ndata: {\"content\":\"Proposal proposed.\",\"message\":{\"proposal\":{\"id\":5,\"title\":\"Add dark mode\"}}}\n\n"))
		w.Write([]byte("event: proposal\ndata: {\"proposal\":{\"id\":5,\"title\":\"Add dark mode\",\"scoped_repository_slug\":\"tkadauke/myapp\",\"app_confirm_path\":\"/api/v1/app/chats/42/proposals/5/confirm\",\"app_reject_path\":\"/api/v1/app/chats/42/proposals/5/reject\"}}\n\n"))
		w.Write([]byte("event: turn_complete\ndata: {}\n\n"))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}
	out := &bytes.Buffer{}
	var proposals []ChatProposal
	err = client.StreamTurn(context.Background(), "42", "draft it", StreamTurnOptions{
		Out:      out,
		Renderer: stubRenderer{},
		ProposalHandler: func(_ context.Context, proposal ChatProposal) error {
			proposals = append(proposals, proposal)
			return nil
		},
	})
	if err != nil {
		t.Fatalf("StreamTurn returned error: %v", err)
	}
	if got := out.String(); got != "" {
		t.Fatalf("output = %q", got)
	}
	if len(proposals) != 1 {
		t.Fatalf("proposals = %#v", proposals)
	}
	if proposals[0].ID != 5 || proposals[0].Title != "Add dark mode" || proposals[0].ConfirmPath == "" || proposals[0].RejectPath == "" {
		t.Fatalf("proposal = %#v", proposals[0])
	}
}

func TestStreamTurnRendersToolUseDuringLiveTurn(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.Write([]byte("event: message\ndata: {\"message\":{\"role\":\"tool_use\",\"tool_name\":\"read_job\"}}\n\n"))
		w.Write([]byte("event: turn_complete\ndata: {}\n\n"))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}
	out := &bytes.Buffer{}
	err = client.StreamTurn(context.Background(), "42", "check the job", StreamTurnOptions{
		Out:      out,
		Renderer: stubRenderer{},
	})
	if err != nil {
		t.Fatalf("StreamTurn returned error: %v", err)
	}
	if got := out.String(); !strings.Contains(got, "read_job") {
		t.Fatalf("output = %q, expected live tool_use activity", got)
	}
}

func TestStreamTurnRendersAssistantTextBeforeDispatchingProposalFromMessageEvent(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.Write([]byte("event: message\ndata: {\"message\":{\"role\":\"assistant\",\"text\":\"**Plan ready**\",\"proposal\":{\"id\":5,\"title\":\"Add dark mode\"}}}\n\n"))
		w.Write([]byte("event: turn_complete\ndata: {}\n\n"))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}
	out := &bytes.Buffer{}
	var proposals []ChatProposal
	err = client.StreamTurn(context.Background(), "42", "draft it", StreamTurnOptions{
		Out: out, Renderer: stubRenderer{},
		ProposalHandler: func(_ context.Context, proposal ChatProposal) error {
			proposals = append(proposals, proposal)
			return nil
		},
	})
	if err != nil {
		t.Fatalf("StreamTurn returned error: %v", err)
	}
	if got := out.String(); got != "rendered:**Plan ready**\n" {
		t.Fatalf("output = %q", got)
	}
	if len(proposals) != 1 || proposals[0].ID != 5 {
		t.Fatalf("proposals = %#v", proposals)
	}
}

func TestStreamTurnRendersToolResultSummaryDuringLiveTurn(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.Write([]byte("event: message\ndata: {\"message\":{\"role\":\"tool_result\",\"tool_name\":\"read_job\",\"content\":{\"is_error\":false,\"content\":[{\"type\":\"text\",\"text\":\"Job JOB-42 open\"}]}}}\n\n"))
		w.Write([]byte("event: turn_complete\ndata: {}\n\n"))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}
	out := &bytes.Buffer{}
	err = client.StreamTurn(context.Background(), "42", "check the job", StreamTurnOptions{
		Out:      out,
		Renderer: stubRenderer{},
	})
	if err != nil {
		t.Fatalf("StreamTurn returned error: %v", err)
	}
	if got := out.String(); !strings.Contains(got, "Job JOB-42 open") {
		t.Fatalf("output = %q, expected a tool_result summary", got)
	}
}

func TestStreamTurnRendersFailedToolResultAsError(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.Write([]byte("event: message\ndata: {\"message\":{\"role\":\"tool_result\",\"tool_name\":\"read_job\",\"content\":{\"is_error\":true}}}\n\n"))
		w.Write([]byte("event: turn_complete\ndata: {}\n\n"))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}
	out := &bytes.Buffer{}
	err = client.StreamTurn(context.Background(), "42", "check the job", StreamTurnOptions{
		Out:      out,
		Renderer: stubRenderer{},
	})
	if err != nil {
		t.Fatalf("StreamTurn returned error: %v", err)
	}
	if got := out.String(); !strings.Contains(got, "✗") {
		t.Fatalf("output = %q, expected a failure marker for the errored tool_result", got)
	}
}

func TestStreamTurnStaysSilentOnUninterestingToolResult(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.Write([]byte("event: message\ndata: {\"message\":{\"role\":\"tool_result\",\"tool_name\":\"write_memory\",\"content\":{\"is_error\":false,\"content\":{\"ok\":true}}}}\n\n"))
		w.Write([]byte("event: turn_complete\ndata: {}\n\n"))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}
	out := &bytes.Buffer{}
	err = client.StreamTurn(context.Background(), "42", "remember this", StreamTurnOptions{
		Out:      out,
		Renderer: stubRenderer{},
	})
	if err != nil {
		t.Fatalf("StreamTurn returned error: %v", err)
	}
	if got := out.String(); got != "" {
		t.Fatalf("output = %q, expected a boring successful tool_result to render nothing", got)
	}
}

func TestStreamTurnIgnoresUserEchoMessageEvent(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.Write([]byte("event: message\ndata: {\"role\":\"user\",\"content\":\"hello\",\"message\":{\"role\":\"user\",\"text\":\"hello\"}}\n\n"))
		w.Write([]byte("event: turn_complete\ndata: {}\n\n"))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}
	out := &bytes.Buffer{}
	err = client.StreamTurn(context.Background(), "42", "hello", StreamTurnOptions{
		Out:      out,
		Renderer: stubRenderer{},
	})
	if err != nil {
		t.Fatalf("StreamTurn returned error: %v", err)
	}
	if got := out.String(); got != "" {
		t.Fatalf("output = %q, expected the turn's own user echo to render nothing", got)
	}
}

func TestStreamTurnHidesSystemTelemetryByDefault(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.Write([]byte("event: error\ndata: {\"message\":\"[mcp_servers] syrus-chat-sidecar=connected\",\"message_record\":{\"role\":\"system\",\"text\":\"[mcp_servers] syrus-chat-sidecar=connected\"}}\n\n"))
		w.Write([]byte("event: error\ndata: {\"message\":\"[result] subtype=success, is_error=false, turns=1\"}\n\n"))
		w.Write([]byte("event: text_chunk\ndata: {\"content\":\"Hello\"}\n\n"))
		w.Write([]byte("event: turn_complete\ndata: {}\n\n"))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}
	out := &bytes.Buffer{}
	err = client.StreamTurn(context.Background(), "42", "hello", StreamTurnOptions{
		Out:      out,
		Renderer: PlainRenderer{},
	})
	if err != nil {
		t.Fatalf("StreamTurn returned error: %v", err)
	}
	if got := out.String(); got != "Hello\n" {
		t.Fatalf("output = %q", got)
	}
}

func TestStreamTurnCanDebugHiddenSystemTelemetry(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.Write([]byte("event: error\ndata: {\"message\":\"[mcp_servers] syrus-chat-sidecar=connected\"}\n\n"))
		w.Write([]byte("event: turn_complete\ndata: {}\n\n"))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}
	out := &bytes.Buffer{}
	debugOut := &bytes.Buffer{}
	err = client.StreamTurn(context.Background(), "42", "hello", StreamTurnOptions{
		Out:      out,
		DebugOut: debugOut,
	})
	if err != nil {
		t.Fatalf("StreamTurn returned error: %v", err)
	}
	if out.String() != "" {
		t.Fatalf("output = %q", out.String())
	}
	if !strings.Contains(debugOut.String(), "Debug: [mcp_servers] syrus-chat-sidecar=connected") {
		t.Fatalf("debug output = %q", debugOut.String())
	}
}

func TestStreamTurnStillPrintsRealErrors(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.Write([]byte("event: error\ndata: {\"message\":\"Chat turn timed out while waiting for the agent response.\"}\n\n"))
		w.Write([]byte("event: turn_complete\ndata: {}\n\n"))
	}))
	defer server.Close()

	client, err := NewClient(server.URL, "secret-token")
	if err != nil {
		t.Fatal(err)
	}
	out := &bytes.Buffer{}
	err = client.StreamTurn(context.Background(), "42", "hello", StreamTurnOptions{
		Out: out,
	})
	if err != nil {
		t.Fatalf("StreamTurn returned error: %v", err)
	}
	if got := out.String(); got != "Error: Chat turn timed out while waiting for the agent response.\n" {
		t.Fatalf("output = %q", got)
	}
}

func TestStreamTurnReturnsCanceledContext(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()

	client, err := NewClient("https://syrus.example.test", "secret-token")
	if err != nil {
		t.Fatal(err)
	}

	err = client.StreamTurn(ctx, "42", "hello", StreamTurnOptions{})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("expected context.Canceled, got %v", err)
	}
}
