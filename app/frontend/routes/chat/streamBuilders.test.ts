import { describe, expect, it, vi } from "vitest"
import type { ChatMessageItem, ChatRenderItem, ChatToolGroupItem } from "../../api/chats"
import { collapseDismissedScopedEventTurns, createChatRenderCache, injectTemporalMarkers, renderChatMessages } from "./streamBuilders"
import { flushPerformanceMarkerQueue, resetPerformanceMarkersForTest } from "../../lib/performanceMarkers"

function toolUse(id: number, overrides: Partial<ChatMessageItem> & { toolUseId: string; toolName: string; input?: Record<string, unknown> }): ChatMessageItem {
  const { toolUseId, toolName, input, ...rest } = overrides
  return {
    type: "message",
    id,
    role: "tool_use",
    tool_name: toolName,
    content: { type: "tool_use", id: toolUseId, name: toolName, input: input || {} },
    text: "",
    bookmarkable: false,
    ...rest
  }
}

function toolResult(id: number, overrides: Partial<ChatMessageItem> & { toolUseId: string; content?: unknown; isError?: boolean }): ChatMessageItem {
  const { toolUseId, content, isError, ...rest } = overrides
  return {
    type: "message",
    id,
    role: "tool_result",
    content: { type: "tool_result", tool_use_id: toolUseId, content: content ?? "ok", is_error: isError === true },
    text: "",
    bookmarkable: false,
    ...rest
  }
}

function group(item: ChatRenderItem | undefined): ChatToolGroupItem {
  if (!item || item.type !== "tool_group") throw new Error("expected a tool_group render item")
  return item
}

describe("renderChatMessages tool grouping", () => {
  const dismissedEvent = {
    id: 41,
    disposition: "dismissed" as const,
    dismissal_reason: "No operator-facing change.",
    subject: { kind: "job" as const, id: 7, label: "JOB-7", path: "/jobs/7" },
    created_at: "2026-12-19T12:00:00Z",
    dismissed_at: "2026-12-19T12:01:00Z"
  }

  it("atomically collapses a dismissed event prompt and completed tools while keeping adjacent turns independent", () => {
    const messages = [
      { type: "message", id: 1, role: "system", content: { text: "Outcome" }, text: "Outcome", bookmarkable: false, scoped_event_turn: dismissedEvent },
      toolUse(2, { toolUseId: "tu_read", toolName: "read_job", scoped_event_turn: dismissedEvent }),
      toolResult(3, { toolUseId: "tu_read", content: "done", scoped_event_turn: dismissedEvent }),
      { type: "message", id: 4, role: "user", content: { text: "Hello" }, text: "Hello", bookmarkable: true }
    ] satisfies ChatMessageItem[]

    const items = collapseDismissedScopedEventTurns(messages, renderChatMessages(messages))

    expect(items).toHaveLength(2)
    expect(items[0]).toMatchObject({ type: "scoped_event_audit", event: { id: 41 }, items: [{ id: 1 }, { type: "tool_group" }] })
    expect(items[1]).toMatchObject({ type: "message", id: 4 })
  })

  it.each([
    ["active", {}],
    ["failed", {}],
    ["pending action", { disposition: "dismissed", pending_action: { id: 2 } }],
    ["tool failure", { disposition: "dismissed", toolError: true }]
  ] as Array<[string, { disposition?: string; role?: ChatMessageItem["role"]; pending_action?: { id: number }; toolError?: boolean }]>)(
    "keeps %s scoped-event work expanded",
    (_label, condition) => {
      const event = { ...dismissedEvent, disposition: (condition.disposition || _label) as typeof dismissedEvent.disposition }
      const role = condition.role || "system"
      const message = {
        type: "message",
        id: 1,
        role,
        content: { text: "Outcome" },
        text: "Outcome",
        bookmarkable: false,
        scoped_event_turn: event,
        pending_action: condition.pending_action as ChatMessageItem["pending_action"]
      } as ChatMessageItem
      const messages = condition.toolError
        ? [
            message,
            toolUse(2, { toolUseId: "bad", toolName: "read_job", scoped_event_turn: event }),
            toolResult(3, { toolUseId: "bad", isError: true, scoped_event_turn: event })
          ]
        : [message]

      expect(collapseDismissedScopedEventTurns(messages, renderChatMessages(messages)).some((item) => item.type === "scoped_event_audit")).toBe(false)
    }
  )

  it.each([
    ["agent question", toolUse(2, { toolUseId: "question", toolName: "ask_user_question", scoped_event_turn: dismissedEvent })],
    ["structured warning", toolResult(2, { toolUseId: "warning", content: { warning: "Operator review required" }, scoped_event_turn: dismissedEvent })],
    [
      "JSON-encoded warning",
      toolResult(2, { toolUseId: "json-warning", content: JSON.stringify({ warnings: ["Check this result"] }), scoped_event_turn: dismissedEvent })
    ],
    ["attention flag", toolResult(2, { toolUseId: "attention", content: { needs_attention: true }, scoped_event_turn: dismissedEvent })]
  ])("keeps dismissed scoped-event work expanded for a %s", (_label, attentionMessage) => {
    const prompt = {
      type: "message",
      id: 1,
      role: "system",
      content: { text: "Outcome" },
      text: "Outcome",
      bookmarkable: false,
      scoped_event_turn: dismissedEvent
    } satisfies ChatMessageItem
    const messages = [prompt, attentionMessage]

    expect(collapseDismissedScopedEventTurns(messages, renderChatMessages(messages)).some((item) => item.type === "scoped_event_audit")).toBe(false)
  })

  describe("dismissed event turn with progress commentary", () => {
    const trigger = {
      type: "message",
      id: 1,
      role: "system",
      content: { text: "Merged" },
      text: "Merged",
      bookmarkable: false,
      scoped_event_turn: dismissedEvent
    } as ChatMessageItem
    const baseTurn = (): ChatMessageItem[] => [
      trigger,
      {
        type: "message",
        id: 20,
        role: "system",
        content: { text: "[mcp_tools_init] tools ready" },
        text: "[mcp_tools_init] tools ready",
        bookmarkable: false,
        scoped_event_turn: dismissedEvent
      },
      {
        type: "message",
        id: 23,
        role: "system",
        content: { text: "[mcp_servers] connected" },
        text: "[mcp_servers] connected",
        bookmarkable: false,
        scoped_event_turn: dismissedEvent
      },
      {
        type: "message",
        id: 2,
        role: "assistant",
        content: { text: "I'm verifying this merge notification" },
        text: "I'm verifying this merge notification",
        bookmarkable: false,
        scoped_event_turn: dismissedEvent
      },
      toolUse(3, { toolUseId: "tu_read", toolName: "read_job", scoped_event_turn: dismissedEvent }),
      toolResult(4, { toolUseId: "tu_read", content: "merged", scoped_event_turn: dismissedEvent }),
      {
        type: "message",
        id: 21,
        role: "system",
        content: { text: "[codex result] completed" },
        text: "[codex result] completed",
        bookmarkable: false,
        scoped_event_turn: dismissedEvent
      },
      toolUse(5, { toolUseId: "tu_dismiss", toolName: "dismiss_chat_event", scoped_event_turn: dismissedEvent }),
      toolResult(6, { toolUseId: "tu_dismiss", content: "dismissed", scoped_event_turn: dismissedEvent }),
      {
        type: "message",
        id: 22,
        role: "system",
        content: { text: "[result] turn complete" },
        text: "[result] turn complete",
        bookmarkable: false,
        scoped_event_turn: dismissedEvent
      }
    ]

    it("stays expanded while the event is active, then collapses once dismissed, and survives a fresh payload", () => {
      const active = baseTurn().map((m) => ({ ...m, scoped_event_turn: { ...dismissedEvent, disposition: "active" as never } }))
      expect(collapseDismissedScopedEventTurns(active, renderChatMessages(active)).some((i) => i.type === "scoped_event_audit")).toBe(false)

      const messages = baseTurn()
      for (const payload of [messages, JSON.parse(JSON.stringify(messages)) as ChatMessageItem[]]) {
        const items = collapseDismissedScopedEventTurns(payload, renderChatMessages(payload))
        expect(items).toHaveLength(1)
        const audit = items[0]
        if (audit.type !== "scoped_event_audit") throw new Error("expected audit")
        expect(audit.event.dismissal_reason).toBe("No operator-facing change.")
        expect(audit.items.map((i) => i.type)).toEqual(["message", "message", "message", "message", "tool_group", "message", "tool_group", "message"])
        expect(audit.items[3]).toMatchObject({ role: "assistant", id: 2 })
        const tools = audit.items.filter((i) => i.type === "tool_group") as ChatToolGroupItem[]
        expect(tools.flatMap((t) => t.calls.map((c) => c.tool_name))).toEqual(["read_job", "dismiss_chat_event"])
        expect(tools.every((t) => t.calls.every((c) => c.result_settled))).toBe(true)
      }
    })

    it.each([
      ["active question", toolUse(7, { toolUseId: "q", toolName: "ask_user_question", scoped_event_turn: dismissedEvent })],
      [
        "pending confirmation",
        toolUse(7, {
          toolUseId: "p",
          toolName: "reopen_job",
          scoped_event_turn: dismissedEvent,
          pending_action: { id: 9 } as ChatMessageItem["pending_action"]
        })
      ],
      ["tool error", toolResult(7, { toolUseId: "e", isError: true, scoped_event_turn: dismissedEvent })],
      [
        "warning system message",
        {
          type: "message",
          id: 7,
          role: "system",
          content: { text: "w", system_tone: "warning" },
          text: "w",
          bookmarkable: false,
          scoped_event_turn: dismissedEvent
        } as ChatMessageItem
      ],
      [
        "error system message",
        {
          type: "message",
          id: 7,
          role: "system",
          content: { text: "e", system_tone: "error" },
          text: "e",
          bookmarkable: false,
          scoped_event_turn: dismissedEvent
        } as ChatMessageItem
      ],
      ["needs_attention", toolResult(7, { toolUseId: "n", content: { needs_attention: true }, scoped_event_turn: dismissedEvent })],
      ["requires_attention", toolResult(7, { toolUseId: "r", content: { requires_attention: true }, scoped_event_turn: dismissedEvent })],
      ["operator_action_required", toolResult(7, { toolUseId: "o", content: { operator_action_required: true }, scoped_event_turn: dismissedEvent })]
    ])("stays expanded with commentary plus %s", (_label, artifact) => {
      const messages = [...baseTurn(), artifact]
      expect(collapseDismissedScopedEventTurns(messages, renderChatMessages(messages)).some((i) => i.type === "scoped_event_audit")).toBe(false)
    })

    it("stays expanded when the event has an active operator question", () => {
      const messages = baseTurn()
      expect(
        collapseDismissedScopedEventTurns(messages, renderChatMessages(messages), new Set([dismissedEvent.id])).some((i) => i.type === "scoped_event_audit")
      ).toBe(false)
    })
  })

  it("anchors temporal markers to a collapsed audit turn", () => {
    const messages = [
      { type: "message", id: 1, role: "system", content: { text: "Outcome" }, text: "Outcome", bookmarkable: false, scoped_event_turn: dismissedEvent }
    ] satisfies ChatMessageItem[]
    const collapsed = collapseDismissedScopedEventTurns(messages, renderChatMessages(messages))

    expect(injectTemporalMarkers(collapsed, "UTC").map((item) => item.type)).toEqual(["day_divider", "timestamp", "scoped_event_audit"])
  })

  it("keeps only the dismissed turn with an active attributed agent question expanded", () => {
    const adjacentEvent = { ...dismissedEvent, id: 42 }
    const messages = [
      { type: "message", id: 1, role: "system", content: { text: "First" }, text: "First", bookmarkable: false, scoped_event_turn: dismissedEvent },
      { type: "message", id: 2, role: "system", content: { text: "Second" }, text: "Second", bookmarkable: false, scoped_event_turn: adjacentEvent }
    ] satisfies ChatMessageItem[]

    const items = collapseDismissedScopedEventTurns(messages, renderChatMessages(messages), new Set([dismissedEvent.id]))

    expect(items[0]).toMatchObject({ type: "message", id: 1 })
    expect(items[1]).toMatchObject({ type: "scoped_event_audit", event: { id: 42 } })
  })
  it("removes a retired pending action's anchored tool call and paired result", () => {
    const messages = [
      toolUse(1, {
        toolUseId: "tu_reopen",
        toolName: "reopen_job",
        input: { job_id: 262 },
        pending_action: null,
        pending_action_retired: true,
        pending_action_retirement_hides_message: true
      }),
      toolResult(2, { toolUseId: "tu_reopen", content: { pending_action_id: 501, state: "pending" } }),
      toolUse(3, { toolUseId: "tu_read", toolName: "read_file", input: { path: "README.md" } }),
      toolResult(4, { toolUseId: "tu_read", content: "contents" })
    ]

    const items = renderChatMessages(messages)

    expect(items).toHaveLength(1)
    expect(group(items[0]).calls).toHaveLength(1)
    expect(group(items[0]).calls[0]).toMatchObject({ message_id: 3, tool_name: "read_file", result_body: "contents" })
  })

  it("removes a retired pending action's unpaired tool-use row", () => {
    expect(
      renderChatMessages([
        toolUse(1, {
          toolUseId: "tu_reopen",
          toolName: "reopen_job",
          input: { job_id: 262 },
          pending_action: null,
          pending_action_retired: true,
          pending_action_retirement_hides_message: true
        })
      ])
    ).toEqual([])
  })

  it.each(["user", "assistant", "system"] as const)("preserves meaningful %s text when an attached action retires", (role) => {
    const message = {
      type: "message",
      id: 1,
      role,
      content: { text: "Creating an account fixed it." },
      text: "Creating an account fixed it.",
      bookmarkable: role !== "system",
      pending_action: null,
      pending_action_retired: true,
      pending_action_retirement_hides_message: false
    } satisfies ChatMessageItem

    expect(renderChatMessages([message])).toMatchObject([{ id: 1, role, text: "Creating an account fixed it." }])
  })

  it("keeps cached and full renders aligned when an action retires from a human message", () => {
    const cache = createChatRenderCache()
    const active = {
      type: "message",
      id: 1,
      entity_revision: 1,
      role: "user",
      content: { text: "Creating an account fixed it." },
      text: "Creating an account fixed it.",
      bookmarkable: true,
      pending_action: {
        id: 501,
        action: "write_memory",
        state: "pending",
        label: "Remember",
        detail: null,
        app_confirm_path: "/api/v1/app/chats/1/pending_actions/501/confirm",
        app_reject_path: "/api/v1/app/chats/1/pending_actions/501/reject"
      },
      pending_action_retired: false
    } satisfies ChatMessageItem
    renderChatMessages([active], cache)
    const retired = {
      ...active,
      entity_revision: 2,
      pending_action: null,
      pending_action_retired: true,
      pending_action_retirement_hides_message: false
    }

    expect(renderChatMessages([retired], cache)).toEqual(renderChatMessages([retired]))
  })

  it("reuses an unchanged multi-megabyte result and its render row across tail updates", () => {
    const cache = createChatRenderCache()
    const largeResult = JSON.stringify({ body: "x".repeat(2_100_000) })
    const messages = [
      toolUse(1, { toolUseId: "tu_large", toolName: "read_artifact", entity_revision: 1 }),
      toolResult(2, { toolUseId: "tu_large", content: largeResult, entity_revision: 1 })
    ]
    const first = renderChatMessages(messages, cache)
    const firstGroup = group(first[0])
    const firstParsed = firstGroup.calls[0].result_json

    const second = renderChatMessages(
      [
        ...messages.map((message) => ({ ...message })),
        { type: "message", id: 3, entity_revision: 1, role: "assistant", content: {}, text: "tail", bookmarkable: false } as ChatMessageItem
      ],
      cache
    )

    expect(second[0]).toBe(firstGroup)
    expect(group(second[0]).calls[0].result_json).toBe(firstParsed)
    expect(second[1]).toMatchObject({ id: 3, text: "tail" })
  })

  it("records sampled derivation cost with bounded numeric transcript metadata", () => {
    const bootstrap = document.createElement("script")
    bootstrap.id = "syrus-bootstrap-data"
    bootstrap.type = "application/json"
    bootstrap.textContent = JSON.stringify({ feature_flags: { performance_logging: true } })
    document.body.append(bootstrap)
    const events: { name: string; metadata: Record<string, unknown> }[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
      if (url === "/api/v1/app/performance_events") events.push(...JSON.parse(String(init?.body)).performance_events)
      return Response.json({})
    })
    const result = "x".repeat(2_100_000)
    const messages = [toolUse(1, { toolUseId: "tu_marker", toolName: "read_artifact" }), toolResult(2, { toolUseId: "tu_marker", content: result })]
    let clock = 0
    let elapsed = 7
    vi.spyOn(performance, "now").mockImplementation(() => (clock += elapsed))
    const sample = vi.spyOn(Math, "random").mockReturnValue(0)
    const derivations = () => events.filter(({ name }) => name === "chat.transcript.derive")
    try {
      // Fast renders and samples outside the 20% window should produce no event.
      renderChatMessages([])
      elapsed = 8
      sample.mockReturnValue(0.2)
      renderChatMessages([])
      flushPerformanceMarkerQueue()
      expect(derivations()).toHaveLength(0)

      sample.mockReturnValue(0.199)
      renderChatMessages(messages)
      flushPerformanceMarkerQueue()
      const [event] = derivations()
      expect(event).toBeDefined()
      expect(event.metadata).toMatchObject({
        full_rebuild: true,
        loaded_message_count: messages.length,
        rebuilt_message_count: messages.length,
        reused_prefix_message_count: 0,
        total_character_count: result.length,
        largest_message_size: 0,
        largest_result_size: result.length
      })
      for (const value of Object.values(event.metadata)) expect(["number", "boolean"]).toContain(typeof value)

      // The per-session cap bounds telemetry even when every render is sampled.
      const sessionCap = 20
      for (let i = 0; i < sessionCap; i++) renderChatMessages([])
      flushPerformanceMarkerQueue()
      expect(derivations()).toHaveLength(sessionCap)
    } finally {
      bootstrap.remove()
      resetPerformanceMarkersForTest()
    }
  })

  it("rebuilds only an appended ordinary message after a long unchanged prefix", () => {
    const cache = createChatRenderCache()
    const messages = Array.from(
      { length: 200 },
      (_, index) =>
        ({
          type: "message",
          id: index + 1,
          entity_revision: 1,
          role: index % 2 === 0 ? "user" : "assistant",
          text: `message ${index + 1}`,
          bookmarkable: false
        }) as ChatMessageItem
    )
    const first = renderChatMessages(messages, cache)
    const appended = { ...messages[messages.length - 1], id: messages.length + 1, role: "user" as const, text: "appended" }

    const second = renderChatMessages([...messages, appended], cache)

    first.forEach((item, index) => expect(second[index]).toBe(item))
    expect(second.slice(first.length)).toMatchObject([{ id: appended.id, text: appended.text }])
    expect(cache.lastDerivation).toMatchObject({ reusedMessageCount: messages.length, rebuiltMessageCount: 1, fullRebuild: false })
  })

  it("resumes before an unsettled tool call and retains the earlier prefix identity", () => {
    const cache = createChatRenderCache()
    const prefix = { type: "message", id: 1, entity_revision: 1, role: "assistant", text: "before", bookmarkable: false } as ChatMessageItem
    const call = toolUse(2, { toolUseId: "tu_settle", toolName: "read_file", entity_revision: 1 })
    const first = renderChatMessages([prefix, call], cache)

    const second = renderChatMessages([prefix, call, toolResult(3, { toolUseId: "tu_settle", content: "done", entity_revision: 1 })], cache)

    expect(second[0]).toBe(first[0])
    expect(group(second[1]).calls[0]).toMatchObject({ result_settled: true, result_body: "done" })
    expect(cache.lastDerivation).toMatchObject({ reusedMessageCount: 1, rebuiltMessageCount: 2, fullRebuild: false })
  })

  it("rebuilds an appended nested and interleaved tool suffix from a safe checkpoint", () => {
    const cache = createChatRenderCache()
    const prefix = { type: "message", id: 1, entity_revision: 1, role: "assistant", text: "before", bookmarkable: false } as ChatMessageItem
    renderChatMessages([prefix], cache)
    const nested = [
      toolUse(2, { toolUseId: "tu_parent", toolName: "Task", entity_revision: 1 }),
      toolUse(3, { toolUseId: "tu_child", toolName: "Read", parent_tool_use_id: "tu_parent", sidechain: true, entity_revision: 1 }),
      toolResult(4, { toolUseId: "tu_child", content: "nested", parent_tool_use_id: "tu_parent", sidechain: true, entity_revision: 1 }),
      toolResult(5, { toolUseId: "tu_parent", content: "parent", entity_revision: 1 })
    ]

    const items = renderChatMessages([prefix, ...nested], cache)

    expect(group(items[1]).calls[0].result_body).toBe("parent")
    expect(group(items[1]).calls[0].nested?.[0].calls[0].result_body).toBe("nested")
    expect(cache.lastDerivation).toMatchObject({ reusedMessageCount: 1, rebuiltMessageCount: 4, fullRebuild: false })
  })

  it("falls back to a full derivation when messages are inserted or reordered", () => {
    const cache = createChatRenderCache()
    const one = { type: "message", id: 1, entity_revision: 1, role: "user", text: "one", bookmarkable: false } as ChatMessageItem
    const two = { ...one, id: 2, text: "two" }
    const inserted = { ...one, id: 3, text: "inserted" }
    renderChatMessages([one, two], cache)

    renderChatMessages([one, inserted, two], cache)
    expect(cache.lastDerivation).toMatchObject({ reusedMessageCount: 0, rebuiltMessageCount: 3, fullRebuild: true })

    renderChatMessages([two, one, inserted], cache)
    expect(cache.lastDerivation).toMatchObject({ reusedMessageCount: 0, rebuiltMessageCount: 3, fullRebuild: true })
  })

  it("uses object identity revisions for legacy messages without entity revisions", () => {
    const cache = createChatRenderCache()
    const legacy = { type: "message", id: 1, role: "user", text: "legacy", bookmarkable: false } as ChatMessageItem
    renderChatMessages([legacy], cache)

    renderChatMessages([legacy, { ...legacy, id: 2 }], cache)
    expect(cache.lastDerivation).toMatchObject({ reusedMessageCount: 1, rebuiltMessageCount: 1, fullRebuild: false })

    renderChatMessages(
      [
        { ...legacy, text: "replacement" },
        { ...legacy, id: 2 }
      ],
      cache
    )
    expect(cache.lastDerivation).toMatchObject({ reusedMessageCount: 0, rebuiltMessageCount: 2, fullRebuild: true })
  })

  it("invalidates a same-id message row whenever its entity revision changes", () => {
    const cache = createChatRenderCache()
    const original: ChatMessageItem = {
      type: "message",
      id: 30,
      entity_revision: 1,
      role: "user",
      text: "same text",
      bookmarkable: false,
      pinnable: false,
      created_at: "2026-01-01T00:00:00Z"
    }
    const first = renderChatMessages([original], cache)[0]
    const changed: ChatMessageItem = {
      ...original,
      entity_revision: 2,
      bookmarkable: true,
      pinnable: true,
      created_at: "2026-01-02T00:00:00Z",
      video_walkthrough_id: 9,
      chat_shell_command: { id: 4, command: "pwd", output: "/tmp", outcome: "succeeded", exit_status: 0, started_at: null, finished_at: null },
      cross_chat_bridge: { thread_id: 5, direction: "inbound", counterpart_chat_session_id: 8, counterpart_chat_title: "Source" }
    }

    const second = renderChatMessages([changed], cache)[0]

    expect(second).not.toBe(first)
    expect(second).toMatchObject(changed)
  })

  it("invalidates association-backed state even when the message revision is unchanged", () => {
    const cache = createChatRenderCache()
    const original: ChatMessageItem = {
      type: "message",
      id: 31,
      entity_revision: 4,
      role: "assistant",
      text: "action",
      bookmarkable: true,
      pending_action: {
        id: 12,
        action: "cancel_job",
        state: "pending",
        label: "Cancel job",
        detail: null,
        app_confirm_path: "/confirm",
        app_reject_path: "/reject"
      }
    }
    const first = renderChatMessages([original], cache)[0]
    const changed: ChatMessageItem = {
      ...original,
      pending_action: { ...original.pending_action!, state: "confirmed" }
    }

    const second = renderChatMessages([changed], cache)[0]

    expect(second).not.toBe(first)
    expect(second).toMatchObject({ pending_action: { id: 12, state: "confirmed" } })
  })

  it("invalidates a same-id tool group when source or result state changes", () => {
    const cache = createChatRenderCache()
    const first = group(
      renderChatMessages(
        [
          toolUse(40, { toolUseId: "tu_changed", toolName: "read_file", input: { path: "old.rb" }, entity_revision: 1 }),
          toolResult(41, { toolUseId: "tu_changed", content: "same body", entity_revision: 1 })
        ],
        cache
      )[0]
    )

    const second = group(
      renderChatMessages(
        [
          toolUse(40, { toolUseId: "tu_changed", toolName: "read_file", input: { path: "new.rb" }, entity_revision: 2 }),
          toolResult(41, { toolUseId: "tu_changed", content: "same body", isError: true, entity_revision: 2 })
        ],
        cache
      )[0]
    )

    expect(second).not.toBe(first)
    expect(second.calls[0]).toMatchObject({ detail: "new.rb", result_error: true, result_settled: true })
    expect(second.outcome_label).toBe("Failed")
  })

  it("provides normalized list-tags context to later tool cards", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_tags", toolName: "mcp__syrus__list_tags" }),
      toolResult(2, {
        toolUseId: "tu_tags",
        content: JSON.stringify({ structured_content: { tags: [{ id: 10, name: "area:ui", color: "blue", job_ids: [] }] } })
      }),
      toolUse(3, { toolUseId: "tu_add", toolName: "syrus-chat-sidecar.add_job_tag", input: { job_id: 7, tag_id: 10 } }),
      toolResult(4, { toolUseId: "tu_add", content: JSON.stringify({ success: true }) })
    ])

    const addCall = items.flatMap((item) => (item.type === "tool_group" ? item.calls : [])).find((call) => call.tool_name === "add_job_tag")
    expect(addCall?.prior_results).toEqual({ list_tags: { tags: [{ id: 10, name: "area:ui", color: "blue", job_ids: [] }] } })
    expect(addCall?.result_summary).toBe("Added area:ui · JOB-7")
  })

  it("provides normalized repository-document context to a later read card", () => {
    const documents = [{ id: 12, title: "API Guide", kind: "file", status: "attached", content_type: "text/markdown", size_bytes: 2048 }]
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_list", toolName: "mcp__syrus__list_repo_documents" }),
      toolResult(2, { toolUseId: "tu_list", content: JSON.stringify({ structured_content: { documents } }) }),
      toolUse(3, { toolUseId: "tu_read", toolName: "syrus-chat-sidecar.read_repo_document", input: { id: 12 } }),
      toolResult(4, { toolUseId: "tu_read", content: [{ type: "text", text: "# API Guide" }] })
    ])

    const readCall = items.flatMap((item) => (item.type === "tool_group" ? item.calls : [])).find((call) => call.tool_name === "read_repo_document")
    expect(readCall?.prior_results).toEqual({ list_repo_documents: { documents } })
  })

  it("hides operator-cancelled dangling tool calls and keeps the terminal system message", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_bash_1", toolName: "bash", input: { command: "sleep 10" } }),
      toolResult(2, {
        toolUseId: "tu_bash_1",
        content: [{ type: "text", text: "Cancelled by operator before this tool returned." }],
        isError: true
      }),
      toolUse(3, { toolUseId: "tu_bash_2", toolName: "bash", input: { command: "sleep 20" } }),
      toolResult(4, {
        toolUseId: "tu_bash_2",
        content: [{ type: "text", text: "Cancelled by operator before this tool returned." }],
        isError: true
      }),
      {
        type: "message",
        id: 5,
        role: "system",
        tool_name: null,
        content: { text: "Cancelled by operator." },
        text: "Cancelled by operator.",
        bookmarkable: false
      } as ChatMessageItem
    ])

    expect(items).toHaveLength(1)
    expect(items[0]).toMatchObject({ type: "message", role: "system", text: "Cancelled by operator." })
  })

  it("hides completed-turn dangling tool cleanup rows after the assistant answer", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_bash_1", toolName: "bash", input: { command: "sleep 10" } }),
      toolUse(2, { toolUseId: "tu_bash_2", toolName: "bash", input: { command: "sleep 20" } }),
      {
        type: "message",
        id: 3,
        role: "assistant",
        tool_name: null,
        content: { text: "The answer is still useful." },
        text: "The answer is still useful.",
        bookmarkable: false
      } as ChatMessageItem,
      toolResult(4, {
        toolUseId: "tu_bash_1",
        content: [{ type: "text", text: "Agent turn ended before this tool returned." }],
        isError: true
      }),
      toolResult(5, {
        toolUseId: "tu_bash_2",
        content: [{ type: "text", text: "Agent turn ended before this tool returned." }],
        isError: true
      })
    ])

    expect(items).toHaveLength(1)
    expect(items[0]).toMatchObject({ type: "message", role: "assistant", text: "The answer is still useful." })
  })

  it("hides standalone completed-turn dangling tool results when their tool_use is outside the loaded page", () => {
    const items = renderChatMessages([
      toolResult(1, {
        toolUseId: "tu_missing_1",
        content: [{ type: "text", text: "Agent turn ended before this tool returned." }],
        isError: true,
        tool_name: "bash"
      }),
      toolResult(2, {
        toolUseId: "tu_missing_2",
        content: [{ type: "text", text: "Agent turn ended before this tool returned." }],
        isError: true,
        tool_name: "bash"
      })
    ])

    expect(items).toEqual([])
  })

  it("keeps failed-turn dangling tool cleanup rows visible", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_bash_1", toolName: "bash", input: { command: "sleep 10" } }),
      toolResult(2, {
        toolUseId: "tu_bash_1",
        content: [{ type: "text", text: "Agent turn failed before this tool returned." }],
        isError: true
      })
    ])

    const item = group(items[0])

    expect(items).toHaveLength(1)
    expect(item.outcome_label).toBe("Failed")
    expect(item.calls[0].result_body).toBe("Agent turn failed before this tool returned.")
  })

  it("removes only operator-cancelled calls from a mixed tool group", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_bash_1", toolName: "bash", input: { command: "echo done" } }),
      toolResult(2, { toolUseId: "tu_bash_1", content: "done" }),
      toolUse(3, { toolUseId: "tu_bash_2", toolName: "bash", input: { command: "sleep 20" } }),
      toolResult(4, {
        toolUseId: "tu_bash_2",
        content: [{ type: "text", text: "Cancelled by operator before this tool returned." }],
        isError: true
      })
    ])

    const item = group(items[0])

    expect(items).toHaveLength(1)
    expect(item.outcome_label).toBe("Done")
    expect(item.calls).toHaveLength(1)
    expect(item.calls[0].result_body).toBe("done")
  })

  it("hides standalone operator-cancelled tool results when their tool_use is outside the loaded page", () => {
    const items = renderChatMessages([
      toolResult(1, {
        toolUseId: "tu_missing",
        content: [{ type: "text", text: "Cancelled by operator before this tool returned." }],
        isError: true,
        tool_name: "bash"
      })
    ])

    expect(items).toEqual([])
  })

  it("uses Browser plugin collapsed summaries with the paired tool input", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_resize", toolName: "browser_resize", input: { width: 390, height: 844 } }),
      toolResult(2, { toolUseId: "tu_resize", content: "" })
    ])

    const item = group(items[0])

    expect(item.outcome_label).toBe("Done")
    expect(item.calls[0].result_summary).toBe("Resize 390x844 · success")
  })

  it("uses Browser plugin collapsed summaries for errored tool results", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_navigate", toolName: "browser_navigate", input: { url: "http://evil.example.com" } }),
      toolResult(2, {
        toolUseId: "tu_navigate",
        content: 'Error: Navigation to "http://evil.example.com" was blocked',
        isError: true
      })
    ])

    const item = group(items[0])

    expect(item.outcome_label).toBe("Failed")
    expect(item.calls[0].result_kind).toBe("error")
    expect(item.calls[0].result_summary).toBe("Navigate http://evil.example.com · failed")
  })

  it("keeps Browser screenshot image blocks available for plugin cards without dumping them into the result body", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_screenshot", toolName: "browser_screenshot", input: {} }),
      toolResult(2, {
        toolUseId: "tu_screenshot",
        content: [{ type: "image", data: "iVBORw0KGgo=", mimeType: "image/png" }]
      })
    ])

    const item = group(items[0])

    expect(item.calls[0].result_summary).toBe("Screenshot · Browser screenshot · success")
    expect(item.calls[0].result_body).toBe("")
    expect(item.calls[0].result_json).toEqual([{ type: "image", data: "iVBORw0KGgo=", mimeType: "image/png" }])
  })

  it("renders prefixed MCP tool calls with human labels and retained raw payloads", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_media", toolName: "syrus-chat-sidecar.list_chat_media", input: {} }),
      toolResult(2, {
        toolUseId: "tu_media",
        content: JSON.stringify({
          snapshots: [{ id: "snapshot:1" }],
          chat_images: [{ id: "chat_image:1" }]
        })
      })
    ])

    const toolGroup = group(items[0])
    expect(toolGroup.tool).toBe("List chat media")
    expect(toolGroup.tool).not.toContain("syrus-chat-sidecar")
    expect(toolGroup.calls[0]).toMatchObject({
      tool_name: "list_chat_media",
      raw_name: "syrus-chat-sidecar.list_chat_media",
      detail: "No arguments",
      raw_payload: {},
      // The list_chat_media tool card (routes/chat/tool_cards/)
      // supplies this summary now, taking priority over the generic
      // count-based heuristic — see toolResultPresentation.
      result_kind: "text",
      result_summary: "2 media items"
    })
  })

  it("renders structured object tool results as JSON instead of object coercion text", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_bash", toolName: "bash", input: { command: "bin/rails test" } }),
      toolResult(2, {
        toolUseId: "tu_bash",
        content: { exit_status: 1, stderr: "No such file or directory" },
        isError: true
      })
    ])

    const call = group(items[0]).calls[0]

    expect(call.result_body).toContain('"exit_status": 1')
    expect(call.result_body).toContain('"stderr": "No such file or directory"')
    expect(call.result_body).not.toContain("[object Object]")
  })

  it("renders standalone structured object tool results without object coercion text", () => {
    const items = renderChatMessages([
      toolResult(1, {
        toolUseId: "missing_tool_use",
        content: { exit_status: 1, stderr: "No such file or directory" },
        isError: true,
        tool_name: "bash"
      })
    ])

    const item = items[0]
    if (!item || item.type !== "message") throw new Error("expected a standalone tool result message")

    expect(item.tool?.result_summary).toContain("No such file or directory")
    expect(item.tool?.result_summary).not.toContain("[object Object]")
  })

  it("groups consecutive same-tool calls into one tool_group and pairs each result by adjacency", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_1", toolName: "Read", input: { file_path: "a.rb" } }),
      toolResult(2, { toolUseId: "tu_1", content: "class A" }),
      toolUse(3, { toolUseId: "tu_2", toolName: "Read", input: { file_path: "b.rb" } }),
      toolResult(4, { toolUseId: "tu_2", content: "class B" })
    ])

    expect(items).toHaveLength(1)
    const toolGroup = group(items[0])
    expect(toolGroup.tool).toBe("Inspection")
    expect(toolGroup.summary_label).toBe("Inspected 2 sources")
    expect(toolGroup.calls).toHaveLength(2)
    expect(toolGroup.calls[0].result_body).toBe("class A")
    expect(toolGroup.calls[1].result_body).toBe("class B")
  })

  it("parses a long single-line JSON tool result from its untruncated text, not the truncated display body ", () => {
    // A real design doc's markdown easily exceeds the 2,000-char per-line
    // display-preview cap (toolResultPreview/TOOL_RESULT_PREVIEW_LINE_CHARS)
    // once serialized into the tool result's single-line JSON. Truncating
    // that string before parsing corrupts the JSON mid-object, so both the
    // collapsed summary and the expanded card must parse from the complete
    // text (result_json), not the display-bounded result_body.
    const markdown = "word ".repeat(1000)
    const rawResult = JSON.stringify({ design_doc: { doc_ref: "DOC-99", title: "Big Design Doc", markdown } })

    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_1", toolName: "read_design_doc", input: { doc_ref: "DOC-99" } }),
      toolResult(2, { toolUseId: "tu_1", content: rawResult })
    ])

    const call = group(items[0]).calls[0]

    // Sanity-check the scenario is real: the display body really is cut
    // mid-object and is no longer valid JSON on its own.
    expect(call.result_body.length).toBeLessThan(rawResult.length)
    expect(() => JSON.parse(call.result_body)).toThrow()

    expect(call.result_json).toMatchObject({ design_doc: { doc_ref: "DOC-99", title: "Big Design Doc" } })
    expect(call.result_summary).toBe("DOC-99 — Big Design Doc")
  })

  it("includes tool input in custom collapsed result summaries", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_cancel", toolName: "cancel_job", input: { job_id: 44 } }),
      toolResult(2, {
        toolUseId: "tu_cancel",
        content: JSON.stringify({
          pending_action_id: 7,
          state: "pending",
          message: "Job cancellation requires operator confirmation."
        })
      })
    ])

    const call = group(items[0]).calls[0]

    expect(call.detail).toBe('{"job_id":44}')
    expect(call.result_summary).toBe("Cancel requested · JOB-44 · pending #7")
  })

  it("carries earlier draw results into a later delete card summary", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_draw", toolName: "draw_shape", input: { type: "diamond", label: "Decision" } }),
      toolResult(2, { toolUseId: "tu_draw", content: JSON.stringify({ id: "shape-1", label_id: "text-1", version: 1 }) }),
      toolUse(3, { toolUseId: "tu_delete", toolName: "delete_element", input: { id: "shape-1" } }),
      toolResult(4, { toolUseId: "tu_delete", content: JSON.stringify({ id: "shape-1", version: 2 }) })
    ])

    const deleteCall = group(items[1]).calls[0]
    expect(deleteCall.context_calls).toEqual([
      { tool_name: "draw_shape", input: { type: "diamond", label: "Decision" }, result: { id: "shape-1", label_id: "text-1", version: 1 } }
    ])
    expect(deleteCall.result_summary).toBe("Deleted element (diamond) · shape-1")
  })

  // ChatPendingAction::anchor_to_tool_call! always anchors onto the
  // tool_use message (and actively strips pending_action_id off every
  // other message, including the paired tool_result) -- so that's the
  // only message a live pending_action can come from in production.
  it("is already available on the call before the tool_result even arrives", () => {
    const live: ChatMessageItem["pending_action"] = {
      id: 501,
      action: "submit_chat_feedback",
      state: "pending",
      label: "Submit feedback",
      detail: null,
      app_confirm_path: "/api/v1/app/chats/122/pending_actions/501/confirm",
      app_reject_path: "/api/v1/app/chats/122/pending_actions/501/reject"
    }
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_feedback", toolName: "submit_chat_feedback", input: { job_id: 4048 }, pending_action: live })
    ])

    expect(group(items[0]).calls[0].pending_action).toEqual(live)
  })

  it("does not let a tool_result with no pending_action of its own clobber what the tool_use message already seeded", () => {
    const live: ChatMessageItem["pending_action"] = {
      id: 501,
      action: "submit_chat_feedback",
      state: "confirmed",
      label: "Submit feedback",
      detail: null,
      app_confirm_path: "/api/v1/app/chats/122/pending_actions/501/confirm",
      app_reject_path: "/api/v1/app/chats/122/pending_actions/501/reject"
    }
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_feedback", toolName: "submit_chat_feedback", input: { job_id: 4048 }, pending_action: live }),
      toolResult(2, {
        toolUseId: "tu_feedback",
        content: JSON.stringify({ pending_action_id: 501, state: "pending", message: "Chat feedback requires operator confirmation." })
      })
    ])

    expect(group(items[0]).calls[0].pending_action).toEqual(live)
  })

  it("sets the call's pending action to null when neither message ever got one", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_1", toolName: "Read", input: { file_path: "a.rb" } }),
      toolResult(2, { toolUseId: "tu_1", content: "class A" })
    ])

    expect(group(items[0]).calls[0].pending_action).toBeNull()
  })

  it("groups consecutive read-only calls under a compact inspection summary", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_1", toolName: "Read", input: { file_path: "a.rb" } }),
      toolResult(2, { toolUseId: "tu_1", content: "class A" }),
      toolUse(3, { toolUseId: "tu_2", toolName: "syrus-chat-sidecar.list_chat_media", input: {} }),
      toolResult(4, { toolUseId: "tu_2", content: JSON.stringify({ chat_media: [{ id: "img_1" }] }) })
    ])

    expect(items).toHaveLength(1)
    const toolGroup = group(items[0])
    expect(toolGroup.tool).toBe("Inspection")
    expect(toolGroup.summary_label).toBe("Inspected 2 sources")
    expect(toolGroup.outcome_label).toBe("Done")
    expect(toolGroup.prominent).toBe(false)
    expect(toolGroup.calls.map((call) => call.display_label)).toEqual(["Read", "List chat media"])
  })

  it("collapses settled read-only groups after the next assistant message", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_1", toolName: "Read", input: { file_path: "a.rb" } }),
      toolResult(2, { toolUseId: "tu_1", content: "class A" }),
      { type: "message", id: 3, role: "assistant", text: "Done.", bookmarkable: true }
    ])

    const toolGroup = group(items[0])
    expect(toolGroup.collapsed_by_default).toBe(true)
    expect(toolGroup.prominent).toBe(false)
    expect(items[1]).toMatchObject({ type: "message", role: "assistant" })
  })

  it("keeps failed read-only groups prominent while still collapsed after the assistant replies", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_1", toolName: "Read", input: { file_path: "missing.rb" } }),
      toolResult(2, { toolUseId: "tu_1", content: "No such file", isError: true }),
      { type: "message", id: 3, role: "assistant", text: "That failed.", bookmarkable: true }
    ])

    const toolGroup = group(items[0])
    expect(toolGroup.prominent).toBe(true)
    expect(toolGroup.collapsed_by_default).toBe(true)
    expect(toolGroup.outcome_label).toBe("Failed")
  })

  it("uses registered card summaries for errored goal tool results", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_1", toolName: "mark_goal_completed", input: { reason: "done" } }),
      toolResult(2, { toolUseId: "tu_1", content: "goal is not active", isError: true }),
      { type: "message", id: 3, role: "assistant", text: "That failed.", bookmarkable: true }
    ])

    const toolGroup = group(items[0])
    expect(toolGroup.summary_label).toBe("Mark goal completed")
    expect(toolGroup.outcome_label).toBe("Failed")
    expect(toolGroup.collapsed_by_default).toBe(true)
    expect(toolGroup.calls[0]).toMatchObject({
      result_error: true,
      result_kind: "error",
      result_summary: "Goal completion failed"
    })
  })

  it("summarizes ask_user_question arguments without raw JSON in the collapsed row", () => {
    const items = renderChatMessages([
      toolUse(1, {
        toolUseId: "tu_1",
        toolName: "ask_user_question",
        input: { questions: [{ question: "Which path?", options: ["Fast", "Careful"] }] }
      }),
      toolResult(2, { toolUseId: "tu_1", content: JSON.stringify({ question_id: 17, message: "Question(s) recorded." }) })
    ])

    const toolGroup = group(items[0])
    expect(toolGroup.calls[0]).toMatchObject({
      detail: "1 question",
      raw_payload: { questions: [{ question: "Which path?", options: ["Fast", "Careful"] }] },
      result_summary: "Question request #17 recorded"
    })
    expect(toolGroup.calls[0].detail).not.toContain("{")
  })

  it("does not merge side-effecting tools into read-only inspection groups", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_1", toolName: "Read", input: { file_path: "a.rb" } }),
      toolResult(2, { toolUseId: "tu_1", content: "class A" }),
      toolUse(3, { toolUseId: "tu_2", toolName: "Bash", input: { command: "bin/rspec" } })
    ])

    expect(items).toHaveLength(2)
    expect(group(items[0]).summary_label).toBe("Read")
    expect(group(items[1])).toMatchObject({
      tool: "Bash",
      summary_label: "Bash",
      outcome_label: "Running",
      prominent: true,
      collapsed_by_default: true
    })
  })

  it("nests a subagent's tool_use/tool_result pair that interleaves inside a still-open parent Agent call", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_agent", toolName: "Task", input: { prompt: "investigate" } }),
      toolUse(2, { toolUseId: "tu_read", toolName: "Read", input: { file_path: "app/models/job.rb" }, sidechain: true, parent_tool_use_id: "tu_agent" }),
      toolResult(3, { toolUseId: "tu_read", content: "class Job < ApplicationRecord", sidechain: true, parent_tool_use_id: "tu_agent" }),
      toolUse(4, {
        toolUseId: "tu_bash",
        toolName: "Bash",
        input: { command: "bin/rspec spec/models/job_spec.rb" },
        sidechain: true,
        parent_tool_use_id: "tu_agent"
      }),
      toolResult(5, { toolUseId: "tu_bash", content: "1 example, 0 failures", sidechain: true, parent_tool_use_id: "tu_agent" }),
      toolResult(6, { toolUseId: "tu_agent", content: "Job model looks correct" })
    ])

    // The outer Agent/Task call is not orphaned by the interleaved nested
    // calls -- it still renders as a single top-level tool_group with its
    // own result attached.
    expect(items).toHaveLength(1)
    const outer = group(items[0])
    expect(outer.tool).toBe("Task")
    expect(outer.calls).toHaveLength(1)
    expect(outer.calls[0].result_body).toBe("Job model looks correct")

    // The nested Read/Bash calls render as their own syntax-highlighted
    // groups nested under the parent call, not as raw unmatched fallbacks.
    const nested = outer.calls[0].nested || []
    expect(nested).toHaveLength(2)
    expect(nested[0].tool).toBe("Read")
    expect(nested[0].calls[0].result_body).toBe("class Job < ApplicationRecord")
    expect(nested[1].tool).toBe("Bash")
    expect(nested[1].calls[0].result_body).toBe("1 example, 0 failures")
  })

  it("supports multiple nesting levels (a subagent whose own tool call spawns another subagent)", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_outer", toolName: "Task", input: {} }),
      toolUse(2, { toolUseId: "tu_inner", toolName: "Task", input: {}, sidechain: true, parent_tool_use_id: "tu_outer" }),
      toolUse(3, { toolUseId: "tu_grep", toolName: "Grep", input: { pattern: "foo" }, sidechain: true, parent_tool_use_id: "tu_inner" }),
      toolResult(4, { toolUseId: "tu_grep", content: "app/models/foo.rb:1", sidechain: true, parent_tool_use_id: "tu_inner" }),
      toolResult(5, { toolUseId: "tu_inner", content: "inner done", sidechain: true, parent_tool_use_id: "tu_outer" }),
      toolResult(6, { toolUseId: "tu_outer", content: "outer done" })
    ])

    expect(items).toHaveLength(1)
    const outer = group(items[0])
    expect(outer.calls[0].result_body).toBe("outer done")

    const inner = outer.calls[0].nested?.[0]
    expect(inner?.tool).toBe("Task")
    expect(inner?.calls[0].result_body).toBe("inner done")

    const grep = inner?.calls[0].nested?.[0]
    expect(grep?.tool).toBe("Grep")
    expect(grep?.calls[0].result_body).toBe("app/models/foo.rb:1")
  })
})

// ChatDanglingToolCallCloser writes a synthetic tool_result when a tool call
// never returned, and stamps `benign_cleanup` to say whether that is ordinary
// bookkeeping or a failure the reader needs. Suppression reads that flag.
//
// It used to read the sentence instead, which is why these floods kept coming
// back: every new closing path needed the regex taught another phrase, and a
// reworded constant would have filled chat with failed-looking bash cards
// while both sides' tests passed, because they hardcoded the same literals.
describe("renderChatMessages benign cleanup suppression", () => {
  function cleanupResult(id: number, options: { toolUseId: string; text: string; benign?: boolean }): ChatMessageItem {
    const content: Record<string, unknown> = {
      type: "tool_result",
      tool_use_id: options.toolUseId,
      content: [{ type: "text", text: options.text }],
      is_error: true
    }
    if (options.benign !== undefined) content.benign_cleanup = options.benign

    return {
      type: "message",
      id,
      role: "tool_result",
      tool_name: "bash",
      content,
      text: "",
      bookmarkable: false
    } as unknown as ChatMessageItem
  }

  function toolGroups(items: ChatRenderItem[]) {
    return items.filter((item) => item.type === "tool_group")
  }

  // The point of the whole change: wording the frontend has never seen is
  // still suppressed, because the producer declared it benign.
  it("suppresses a benign cleanup whose wording it has never seen", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_1", toolName: "bash", input: { command: "sleep 10" } }),
      cleanupResult(2, { toolUseId: "tu_1", text: "Closed for a reason invented next year.", benign: true })
    ])

    expect(toolGroups(items)).toHaveLength(0)
  })

  it("resumes after a pruned cleanup without retaining items beyond the checkpoint", () => {
    const cache = createChatRenderCache()
    const cleanupUse = toolUse(1, { toolUseId: "tu_cleanup", toolName: "bash", input: { command: "sleep 10" } })
    const cleanup = cleanupResult(2, { toolUseId: "tu_cleanup", text: "Stopped normally.", benign: true })
    const checkpoint = { type: "message", id: 3, role: "assistant", text: "Continuing.", bookmarkable: false } as ChatMessageItem
    const pendingUse = toolUse(4, { toolUseId: "tu_pending", toolName: "read_file" })
    const first = renderChatMessages([cleanupUse, cleanup, checkpoint, pendingUse], cache)

    const second = renderChatMessages([cleanupUse, cleanup, checkpoint, pendingUse, toolResult(5, { toolUseId: "tu_pending", content: "done" })], cache)

    expect(first).toHaveLength(2)
    expect(second).toHaveLength(2)
    expect(second[0]).toBe(first[0])
    expect(toolGroups(second)).toHaveLength(1)
    expect(group(second[1]).calls).toHaveLength(1)
    expect(group(second[1]).calls[0]).toMatchObject({ message_id: 4, result_body: "done" })
    expect(cache.lastDerivation).toMatchObject({ reusedMessageCount: 3, rebuiltMessageCount: 2, fullRebuild: false })
  })

  it("keeps a cleanup the producer marked as a failure", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_1", toolName: "bash", input: { command: "sleep 10" } }),
      cleanupResult(2, { toolUseId: "tu_1", text: "Agent turn failed before this tool returned.", benign: false })
    ])

    expect(toolGroups(items)).toHaveLength(1)
  })

  // A cleanup row whose tool_use fell off an earlier page renders on its own
  // rather than inside a group, so assert the row itself is gone -- counting
  // groups here would pass whether or not it was suppressed.
  it("suppresses a standalone benign cleanup with no matching tool_use", () => {
    const items = renderChatMessages([cleanupResult(1, { toolUseId: "tu_missing", text: "Closed for a reason invented next year.", benign: true })])

    expect(items).toHaveLength(0)
  })

  // Every transcript already stored carries prose and no flag, so history has
  // to keep rendering clean without it.
  it.each(["Agent turn ended before this tool returned.", "Cancelled by operator before this tool returned."])(
    "suppresses the unflagged legacy row %s",
    (text) => {
      const items = renderChatMessages([
        toolUse(1, { toolUseId: "tu_1", toolName: "bash", input: { command: "sleep 10" } }),
        cleanupResult(2, { toolUseId: "tu_1", text })
      ])

      expect(toolGroups(items)).toHaveLength(0)
    }
  )

  it("keeps an unflagged legacy failure row visible", () => {
    const items = renderChatMessages([
      toolUse(1, { toolUseId: "tu_1", toolName: "bash", input: { command: "sleep 10" } }),
      cleanupResult(2, { toolUseId: "tu_1", text: "Agent turn failed before this tool returned." })
    ])

    expect(toolGroups(items)).toHaveLength(1)
  })
})
