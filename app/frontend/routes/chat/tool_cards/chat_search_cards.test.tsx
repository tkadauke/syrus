import { fireEvent, render, screen, within } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import type { ToolCardContext } from "@app/pluginToolCards"
import listChatsToolCard from "./list_chats"
import searchChatsToolCard from "./search_chats"
import readChatMessagesToolCard, { examples as readChatMessagesExamples } from "./read_chat_messages"
import { normalizedToolCardParsedResult, normalizedToolName } from "../toolRendering"

function context(toolName: string, overrides: Partial<ToolCardContext> = {}): ToolCardContext {
  return {
    toolName,
    resultBody: "",
    resultError: false,
    parsedResult: null,
    ...overrides
  }
}

describe("chat search/history tool cards", () => {
  it("registers under the exact MCP tool names", () => {
    expect(listChatsToolCard.toolName).toBe("list_chats")
    expect(searchChatsToolCard.toolName).toBe("search_chats")
    expect(readChatMessagesToolCard.toolName).toBe("read_chat_messages")
  })

  it("uses a preview-safe stored image in the read-chat catalog example", () => {
    const example = readChatMessagesExamples.find(({ id }) => id === "markdown_media_and_deletion")
    const result = example?.parsedResult as { messages?: Array<{ content?: { attachments?: Array<Record<string, unknown>> } }> }
    const attachments = result?.messages?.flatMap((message) => message.content?.attachments ?? []) ?? []
    const attachment = attachments.find(({ id }) => id === 91)

    expect(attachment).toMatchObject({ id: 91, mime_type: "image/png", url: "/icon.png" })
    expect(attachment).not.toHaveProperty("data")
  })

  it("renders chat list rows with mode, linked entities, attached Jobs, filters, timestamps, and pagination", () => {
    const parsedResult = {
      chats: [
        {
          id: 42,
          title: "Landing queue notes",
          mode: "coding",
          repository_id: 7,
          repository: "acme/widgets",
          message_count: 9,
          updated_at: "2026-09-01T12:00:00Z",
          attached_jobs_count: 1,
          attached_jobs: [{ id: 101, slug: "repair-queue", title: "Repair queue", state: "running", repository_id: 7, repository: "acme/widgets" }]
        }
      ],
      pagination: { page: 1, per_page: 20, total_count: 1, total_pages: 1, has_next_page: false }
    }

    expect(listChatsToolCard.collapsedSummary?.(context("list_chats", { parsedResult }))).toBe("1 chat")
    render(<>{listChatsToolCard.renderExpanded(context("list_chats", { input: { mode: "coding", job_id: 101, has_attached_jobs: true }, parsedResult }))}</>)

    expect(screen.getByRole("link", { name: "Landing queue notes" })).toHaveAttribute("href", "/chats/42")
    for (const link of screen.getAllByRole("link", { name: "acme/widgets" })) expect(link).toHaveAttribute("href", "/repositories/7")
    expect(screen.getByRole("link", { name: "repair-queue" })).toHaveAttribute("href", "/jobs/101")
    expect(screen.getByText("Repair queue")).toBeInTheDocument()
    expect(screen.getByText("Running")).toBeInTheDocument()
    expect(screen.getByText("coding")).toBeInTheDocument()
    expect(screen.getByText("Mode: coding")).toBeInTheDocument()
    expect(screen.getByText("Job:")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "JOB-101" })).toHaveAttribute("href", "/jobs/101")
    expect(screen.getByText("Has attached Jobs")).toBeInTheDocument()
    expect(screen.getByText("9 messages")).toBeInTheDocument()
    expect(screen.getByText("1 attached Job")).toBeInTheDocument()
    expect(screen.getByText("Page 1 of 1 · 1 total · End of results")).toBeInTheDocument()
  })

  it("renders empty list and message-only search states", () => {
    render(
      <>
        {listChatsToolCard.renderExpanded(
          context("list_chats", { input: { has_attached_jobs: false }, parsedResult: { chats: [], pagination: { total_count: 0, has_next_page: false } } })
        )}
      </>
    )
    expect(screen.getByText("No chats found.")).toBeInTheDocument()
    expect(screen.getByText("No attached Jobs")).toBeInTheDocument()
    expect(screen.getByText("0 total · End of results")).toBeInTheDocument()

    render(
      <>
        {searchChatsToolCard.renderExpanded(
          context("search_chats", { input: { query: "missing", limit: 5 }, parsedResult: { message: "No matching messages found." } })
        )}
      </>
    )
    expect(screen.getByText("No matching messages found.")).toBeInTheDocument()
    expect(screen.getByText("missing")).toBeInTheDocument()
    expect(screen.getByText("5")).toBeInTheDocument()
  })

  it("renders a dedicated error card even when the error body is not JSON", () => {
    const error = context("list_chats", { resultError: true, resultBody: "Chat service unavailable", parsedResult: null })
    expect(listChatsToolCard.collapsedSummary?.(error)).toBeNull()
    render(<>{listChatsToolCard.renderExpanded(error)}</>)

    expect(screen.getByText("Could not list chats")).toBeInTheDocument()
    expect(screen.getByText("Chat service unavailable")).toBeInTheDocument()
    expect(screen.getByText("failed")).toBeInTheDocument()

    render(<>{searchChatsToolCard.renderExpanded(context("search_chats", { resultError: true, resultBody: "Search unavailable" }))}</>)
    expect(screen.getByText("Could not search chats")).toBeInTheDocument()
    expect(screen.getByText("Search unavailable")).toBeInTheDocument()
  })

  it("normalizes provider-prefixed names and MCP result envelopes before rendering", () => {
    const payload = {
      chats: [{ id: 42, title: "Envelope chat", mode: "planning", attached_jobs_count: 0, attached_jobs: [] }],
      pagination: { total_count: 1, has_next_page: true }
    }
    const envelope = { content: [{ type: "text", text: JSON.stringify(payload) }] }

    expect(normalizedToolName("mcp__syrus-chat-sidecar__list_chats")).toBe("list_chats")
    const parsedResult = normalizedToolCardParsedResult(envelope)
    expect(listChatsToolCard.collapsedSummary?.(context(normalizedToolName("syrus-chat-sidecar.list_chats"), { parsedResult }))).toBe("1 chat")
    render(<>{listChatsToolCard.renderExpanded(context("list_chats", { parsedResult }))}</>)
    expect(screen.getByRole("link", { name: "Envelope chat" })).toHaveAttribute("href", "/chats/42")
    expect(screen.getByText("1 total · More available")).toBeInTheDocument()
  })

  it("renders search hits with match counts, snippets, and message anchors", () => {
    const parsedResult = {
      results: [
        {
          chat_session_id: 42,
          message_id: 100,
          chat_title: "Landing queue notes",
          mode: "coding",
          repository_id: 7,
          repository: "acme/widgets",
          role: "assistant",
          snippet: "Found <b>needle</b> in the queue.",
          created_at: "2026-09-01T12:00:00Z",
          attached_jobs_count: 1,
          attached_jobs: [
            {
              id: 101,
              slug: "repair-queue",
              title: "Repair queue",
              state: "running",
              repository_id: 8,
              repository: "acme/worker"
            }
          ]
        },
        {
          chat_session_id: 42,
          message_id: 101,
          chat_title: "Landing queue notes",
          repository: "acme/widgets",
          role: "user",
          snippet: "Another <b>needle</b>.",
          created_at: "2026-09-01T12:01:00Z"
        }
      ]
    }

    expect(searchChatsToolCard.collapsedSummary?.(context("search_chats", { input: { query: "needle" }, parsedResult }))).toBe('"needle" - 2 hits')
    render(<>{searchChatsToolCard.renderExpanded(context("search_chats", { input: { query: "needle", limit: 20 }, parsedResult }))}</>)

    const hits = screen.getAllByRole("article")
    for (const result of parsedResult.results) {
      const href = `/chats/${result.chat_session_id}#message-${result.message_id}`
      const hit = hits.find((item) => within(item).queryByRole("link", { name: result.chat_title })?.getAttribute("href") === href)
      if (!hit) throw new Error(`Missing search result for ${href}`)
      expect(within(hit).getByText("2 matches in chat")).toBeInTheDocument()
      expect(within(hit).getByRole("strong")).toHaveTextContent("needle")
    }
    expect(screen.getByText("assistant")).toBeInTheDocument()
    expect(screen.getByText("coding")).toBeInTheDocument()
    for (const link of screen.getAllByRole("link", { name: "acme/widgets" })) expect(link).toHaveAttribute("href", "/repositories/7")
    expect(screen.getByRole("link", { name: "repair-queue" })).toHaveAttribute("href", "/jobs/101")
    expect(screen.getByRole("link", { name: "acme/worker" })).toHaveAttribute("href", "/repositories/8")
    expect(screen.getByText("20")).toBeInTheDocument()
  })

  it("renders admin deletion metadata and keeps untrusted snippet HTML inert", () => {
    const parsedResult = {
      results: [
        {
          chat_session_id: 42,
          message_id: 100,
          chat_title: "Deleted discussion",
          mode: "planning",
          role: "assistant",
          snippet: "Found <b>needle</b> <img src=x onerror=alert(1)> " + "more markdown details ".repeat(60),
          created_at: "2026-09-01T12:00:00Z",
          chat_session_deleted_at: "2026-09-03T12:00:00Z",
          chat_session_deleted_by: { id: 9, name: "Ada Admin", email: "ada@example.test" },
          deleted_at: "2026-09-02T12:00:00Z",
          deleted_by: { id: 9, email: "ada@example.test" }
        }
      ]
    }

    render(<>{searchChatsToolCard.renderExpanded(context("search_chats", { input: { query: "needle" }, parsedResult }))}</>)

    expect(screen.getByText(/Chat by Ada Admin/)).toBeInTheDocument()
    expect(screen.getByText(/Message by ada@example.test/)).toBeInTheDocument()
    expect(screen.getAllByText("deleted")).toHaveLength(2)
    expect(document.querySelector("img")).toBeNull()
    expect(screen.getByText(/<img src=x onerror=alert\(1\)>/)).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Show more" })).toBeInTheDocument()
  })

  it("normalizes a differently shaped search result envelope", () => {
    const payload = {
      results: [{ chat_session_id: 9, message_id: 3, chat_title: "Codex envelope", snippet: "A <b>match</b>." }]
    }
    const parsedResult = normalizedToolCardParsedResult({ structured_content: payload })

    expect(normalizedToolName("mcp__custom-provider__search_chats")).toBe("search_chats")
    render(<>{searchChatsToolCard.renderExpanded(context(normalizedToolName("custom-provider.search_chats"), { parsedResult }))}</>)
    expect(screen.getByRole("link", { name: "Codex envelope" })).toHaveAttribute("href", "/chats/9#message-3")
  })

  it("renders transcript messages as expandable markdown without destroying structure", () => {
    const parsedResult = {
      chat_title: "Current chat",
      page: 1,
      has_more: true,
      next_page: 2,
      messages: [
        {
          id: 7,
          role: "user",
          content: { text: `## Heading\n\nSee JOB-42 and https://example.test.\n\n\`\`\`ruby\n${"puts :ok\n".repeat(80)}\`\`\`` },
          created_at: "2026-09-01T12:00:00Z"
        },
        { id: 8, role: "assistant", content: { text: "Short reply" }, created_at: "2026-09-01T12:01:00Z" }
      ]
    }

    expect(readChatMessagesToolCard.collapsedSummary?.(context("read_chat_messages", { input: { chat_session_id: 42 }, parsedResult }))).toBe(
      "Current chat - 2 messages"
    )
    render(<>{readChatMessagesToolCard.renderExpanded(context("read_chat_messages", { input: { chat_session_id: 42 }, parsedResult }))}</>)

    expect(screen.getByRole("link", { name: "Current chat" })).toHaveAttribute("href", "/chats/42")
    expect(screen.getByText("more messages available")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "message 7" })).toHaveAttribute("href", "/chats/42#message-7")
    expect(screen.getByRole("link", { name: "https://example.test" })).toHaveAttribute("href", "https://example.test")
    fireEvent.click(screen.getByRole("button", { name: "Show more" }))
    const dialog = screen.getByRole("dialog", { name: "Message 7" })
    expect(within(dialog).getByRole("heading", { name: "Heading" })).toBeInTheDocument()
    expect(dialog).toHaveTextContent("JOB-42")
    expect(dialog).toHaveTextContent("puts :ok")
    expect(screen.getByText("Next page: 2")).toBeInTheDocument()
  })

  it("renders admin deletion metadata, attachment-only messages, and image previews", () => {
    const parsedResult = {
      chat_title: "Deleted chat",
      page: 1,
      chat_session_deleted_at: "2026-09-03T12:00:00Z",
      chat_session_deleted_by: { name: "Ada Admin" },
      messages: [
        {
          id: 8,
          role: "user",
          content: {
            text: "",
            media: [{ filename: "diagram.png", content_type: "image/png", data: "cGl4ZWxz" }],
            attachments: [{ name: "notes.pdf", mime_type: "application/pdf", url: "https://example.test/notes.pdf" }]
          },
          created_at: "2026-09-01T12:00:00Z",
          deleted_at: "2026-09-02T12:00:00Z",
          deleted_by: { email: "ada@example.test" }
        }
      ]
    }

    render(<>{readChatMessagesToolCard.renderExpanded(context("read_chat_messages", { input: { chat_session_id: 42 }, parsedResult }))}</>)

    expect(screen.getByText(/Chat by Ada Admin/)).toBeInTheDocument()
    expect(screen.getByText(/Message by ada@example.test/)).toBeInTheDocument()
    expect(screen.getAllByText("deleted")).toHaveLength(2)
    expect(screen.getByRole("button", { name: "Open diagram.png" })).toBeInTheDocument()
    expect(screen.getByRole("img", { name: "diagram.png" })).toHaveAttribute("src", "data:image/png;base64,cGl4ZWxz")
    expect(screen.getByRole("link", { name: "notes.pdf · application/pdf" })).toHaveAttribute("href", "https://example.test/notes.pdf")
  })

  it("keeps canonical assistant blocks and structured tool events in the transcript", () => {
    const parsedResult = {
      chat_title: "Canonical transcript",
      page: 1,
      messages: [
        {
          id: 10,
          role: "assistant",
          content: [
            { type: "thinking", thinking: "private chain of thought" },
            { type: "text", text: "First paragraph." },
            { type: "image", source: { type: "base64", media_type: "image/png", data: "cGl4ZWxz" } },
            { type: "text", text: "Second paragraph." }
          ],
          created_at: "2026-09-01T12:00:00Z"
        },
        {
          id: 11,
          role: "tool_use",
          content: { type: "tool_use", id: "toolu_1", name: "read_file", input: { path: "README.md", line: 4 } },
          created_at: "2026-09-01T12:01:00Z"
        },
        {
          id: 12,
          role: "tool_result",
          content: {
            type: "tool_result",
            tool_use_id: "toolu_1",
            is_error: false,
            content: [
              { type: "text", text: "Loaded file." },
              { type: "resource", uri: "file:///private/path" }
            ]
          },
          created_at: "2026-09-01T12:02:00Z"
        }
      ]
    }

    const cardContext = context("read_chat_messages", { input: { chat_session_id: 42 }, parsedResult })
    expect(readChatMessagesToolCard.collapsedSummary?.(cardContext)).toBe("Canonical transcript - 3 messages")
    render(<>{readChatMessagesToolCard.renderExpanded(cardContext)}</>)

    function messageRow(id: number) {
      const row = screen.getAllByRole("listitem").find((item) => within(item).queryByRole("link", { name: `message ${id}` }))
      if (!row) throw new Error(`Missing transcript row for message ${id}`)
      return row
    }
    const assistantRow = messageRow(10)
    expect(assistantRow).toHaveTextContent("First paragraph.")
    expect(assistantRow).toHaveTextContent("[Thinking block omitted]")
    expect(screen.queryByText("private chain of thought")).not.toBeInTheDocument()
    expect(screen.queryByText("cGl4ZWxz")).not.toBeInTheDocument()
    expect(assistantRow).toHaveTextContent("[image block]")
    expect(within(assistantRow).getByRole("img", { name: "Attachment 1" })).toHaveAttribute("src", "data:image/png;base64,cGl4ZWxz")
    fireEvent.click(within(assistantRow).getByRole("button", { name: "Show more" }))
    const assistantDialog = screen.getByRole("dialog", { name: "Message 10" })
    expect(assistantDialog).toHaveTextContent("Second paragraph.")
    expect(assistantDialog).not.toHaveTextContent("private chain of thought")
    fireEvent.click(within(assistantDialog).getByRole("button", { name: "Close" }))

    const toolUseRow = messageRow(11)
    expect(toolUseRow).toHaveTextContent("Tool call: read_file")
    expect(toolUseRow).toHaveTextContent("README.md")
    const toolResultRow = messageRow(12)
    expect(toolResultRow).toHaveTextContent("Tool result Loaded file. [resource block]")
  })

  it("renders read errors and provider-normalized envelopes", () => {
    render(
      <>{readChatMessagesToolCard.renderExpanded(context("read_chat_messages", { resultError: true, resultBody: "not_authorized: chat is inaccessible" }))}</>
    )
    expect(screen.getByText("Could not read chat messages")).toBeInTheDocument()
    expect(screen.getByText("not_authorized: chat is inaccessible")).toBeInTheDocument()

    const payload = { chat_title: "Envelope transcript", page: 1, messages: [{ id: 3, role: "assistant", content: "Plain payload", created_at: null }] }
    const parsedResult = normalizedToolCardParsedResult({ content: [{ type: "text", text: JSON.stringify(payload) }] })
    const toolName = normalizedToolName("mcp__custom-provider__read_chat_messages")
    const rendered = readChatMessagesToolCard.renderExpanded(context(toolName, { input: { chat_session_id: 9 }, parsedResult }))
    render(<>{rendered}</>)
    expect(screen.getByText("Envelope transcript")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "message 3" })).toHaveAttribute("href", "/chats/9#message-3")
    expect(within(screen.getByRole("list")).getByText("Plain payload")).toBeInTheDocument()
  })

  it("falls back to the generic renderer for malformed payloads", () => {
    expect(listChatsToolCard.renderExpanded(context("list_chats", { parsedResult: { oops: true } }))).toBeNull()
    expect(searchChatsToolCard.renderExpanded(context("search_chats", { parsedResult: "not json" }))).toBeNull()
    expect(readChatMessagesToolCard.renderExpanded(context("read_chat_messages", { parsedResult: { messages: "nope" } }))).toBeNull()
  })
})
