import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "../testSupport"
import {
  chatPaths,
  createChat,
  createEmptyChat,
  createGroupChat,
  fetchChats,
  fetchChatWhiteboard,
  fetchWhiteboardSnapshots,
  patchChatWhiteboard,
  searchChatJobs,
  sendChatMessage,
  uploadChatAttachment
} from "./chats"

function chatCreationBody(calls: Parameters<typeof fetch>[]) {
  const request = calls.find(([url, init]) => String(url) === "/api/v1/app/chats" && init?.method === "POST")
  expect(request, "Expected a chat creation POST").toBeDefined()
  return JSON.parse(String(request?.[1]?.body))
}

describe("chat API", () => {
  afterEach(() => {
    vi.restoreAllMocks()
  })

  it("derives stable core chat paths from the chat id", () => {
    expect(chatPaths(42)).toMatchObject({
      app_message_path: "/api/v1/app/chats/42/message",
      app_messages_path: "/api/v1/app/chats/42/messages",
      app_stop_path: "/api/v1/app/chats/42/stop",
      app_coding_diff_path: "/api/v1/app/chats/42/coding_diff"
    })
  })

  it("posts the selected provider when creating a chat with an initial message", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(createdChatPayload()))

    await createChat({ repositoryId: "7", text: "Plan this", chatProvider: "codex" })

    expect(chatCreationBody(fetchMock.mock.calls)).toMatchObject({
      repository_id: "7",
      chat_provider: "codex",
      chat_message: { text: "Plan this" }
    })
  })

  it("posts the selected provider when creating an empty chat", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(createdChatPayload()))

    await createEmptyChat(7, "claude")

    expect(chatCreationBody(fetchMock.mock.calls)).toMatchObject({
      repository_id: 7,
      chat_provider: "claude"
    })
  })

  it("uploads attachment bytes separately and sends only their id", async () => {
    const fetchMock = vi.spyOn(window, "fetch")
    fetchMock.mockImplementation(async (url) =>
      url === "/api/v1/app/chats/4/attachments"
        ? jsonResponse({ id: 9, name: "notes.txt", mime_type: "text/plain", size: 5, url: "/notes" })
        : jsonResponse({ messages: [] })
    )
    const file = new File(["hello"], "notes.txt", { type: "text/plain" })

    const uploaded = await uploadChatAttachment(4, file)
    await sendChatMessage("/api/v1/app/chats/4/message", "Inspect", [
      { id: uploaded.id, name: uploaded.name, mimeType: uploaded.mime_type, size: uploaded.size, url: uploaded.url }
    ])

    const upload = fetchMock.mock.calls.find(([url]) => url === "/api/v1/app/chats/4/attachments")
    expect((upload?.[1]?.body as FormData).get("file")).toBe(file)
    const message = fetchMock.mock.calls.find(([url]) => url === "/api/v1/app/chats/4/message")
    const body = JSON.parse(String(message?.[1]?.body))
    expect(body.chat_message.text).toBe("Inspect")
    expect(body.chat_message.attachments).toEqual([{ id: 9 }])
  })

  it("posts null when creating an explicitly repositoryless empty chat", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(createdChatPayload()))

    await createEmptyChat(null, "claude")

    expect(chatCreationBody(fetchMock.mock.calls)).toMatchObject({
      repository_id: null,
      chat_provider: "claude"
    })
  })

  it.each([null, ""])("posts null when creating an explicitly repositoryless message chat from %j", async (repositoryId) => {
    const fetchMock = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(createdChatPayload()))

    await createChat({ repositoryId, text: "Plan this" })

    expect(chatCreationBody(fetchMock.mock.calls)).toMatchObject({
      repository_id: null,
      chat_message: { text: "Plan this" }
    })
  })

  it.each([null, ""])("posts null when creating an explicitly repositoryless group chat from %j", async (repositoryId) => {
    const fetchMock = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(createdChatPayload()))

    await createGroupChat([5], repositoryId)

    expect(chatCreationBody(fetchMock.mock.calls)).toMatchObject({
      participant_user_ids: [5],
      repository_id: null
    })
  })

  it("adds selected chat type filters to the recent chats query string", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ groups: [], repositories: [] }))

    await fetchChats({
      show_archived: false,
      group_by: "repository",
      chat_types: ["agent", "external"],
      sort_by: "last_activity",
      show_empty_groups: false,
      unread_only: false,
      per_group: 10
    })

    expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/chats?chat_types=agent%2Cexternal", expect.anything())
  })

  it("adds agent grouping to the recent chats query string", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ groups: [], repositories: [] }))

    await fetchChats({
      show_archived: false,
      group_by: "agent",
      chat_types: [],
      sort_by: "last_activity",
      show_empty_groups: false,
      unread_only: false,
      per_group: 10
    })

    expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/chats?group_by=agent", expect.anything())
  })

  it("adds the unread filter and active chat exception to the recent chats query string", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ groups: [], repositories: [] }))

    await fetchChats({ unread_only: true }, 42)

    const request = fetchMock.mock.calls.map(([url]) => new URL(String(url), window.location.origin))
      .find((url) => url.pathname === "/api/v1/app/chats")
    expect(Object.fromEntries(request!.searchParams)).toMatchObject({ unread_only: "1", active_chat_id: "42" })
  })

  it("includes active work in job dependency searches", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ jobs: [] }))

    await searchChatJobs("running job")

    const request = fetchMock.mock.calls.map(([url]) => new URL(String(url), window.location.origin))
      .find((url) => url.pathname === "/api/v1/app/jobs")
    expect(Object.fromEntries(request!.searchParams)).toMatchObject({ q: "running job", fields: "picker", include_active_work: "true", limit: "10" })
  })

  it("loads whiteboard files separately from the scene", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      const path = String(input)
      if (path.endsWith("/files")) return jsonResponse({ files: { image: { id: "image" } } })
      return jsonResponse({ version: 3, scene_json: { elements: [{ id: "box" }], appState: {} } })
    })

    await expect(fetchChatWhiteboard("/api/v1/app/chats/8/whiteboard")).resolves.toEqual({
      version: 3,
      scene_json: { elements: [{ id: "box" }], appState: {}, files: { image: { id: "image" } } }
    })
    expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/chats/8/whiteboard", expect.anything())
    expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/chats/8/whiteboard/files", expect.anything())
  })

  it("returns the full conflict payload without refetching the whiteboard", async () => {
    const conflict = { version: 4, scene_json: { elements: [{ id: "remote" }], appState: {}, files: {} } }
    const fetchMock = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(conflict, 409))

    await expect(patchChatWhiteboard("/api/v1/app/chats/8/whiteboard", { elements: [], appState: {}, files: {}, expected_version: 3 })).resolves.toEqual({
      status: 409,
      payload: conflict
    })
    expect(fetchMock).toHaveBeenCalledTimes(1)
  })

  it("loads every snapshot page exposed by the paginated endpoint", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      const page = String(input).includes("page=2") ? 2 : 1
      return jsonResponse({
        whiteboard_snapshots: [{ id: page }],
        pagination: { page, per_page: 30, total: 31, total_pages: 2, has_next_page: page === 1, has_previous_page: page > 1 }
      })
    })

    const result = await fetchWhiteboardSnapshots(8)
    expect(result.whiteboard_snapshots).toEqual([{ id: 1 }, { id: 2 }])
  })
})

function createdChatPayload() {
  return {
    message: "Chat created.",
    redirect_to: "/chats/1",
    chat: {
      id: 1,
      title: null,
      title_pending: false,
      pinned: false,
      pinned_context: null,
      chat_provider: "claude",
      chat_path: "/chats/1",
      repository: null,
      stop_requested_at: null,
      cumulative_input_tokens: 0,
      cumulative_output_tokens: 0,
      cumulative_cost_usd: 0
    }
  }
}
