import { QueryClient, QueryObserver } from "@tanstack/react-query"
import { afterEach, describe, expect, it, vi } from "vitest"
import type { ChatBookmark, ChatPayload, ChatsIndexPayload } from "../api/chats"
import {
  APP_EVENT_GAP_GRACE_MS,
  applyAppEvent,
  queryKeysFor,
  recoverAppEventContinuity,
  recoverChatResourceContinuity,
  resetAppEventSequenceTracking
} from "./appEvents"
import { recentChatsQueryKey } from "./chatCache"
import { readEntity, resetEntityStoreForTest, upsertEntity } from "./entityStore"
import { flushClientMetricsQueue, resetClientMetricsForTest } from "./clientMetrics"
import { jsonResponse } from "../testSupport"
import { effectiveStepStatus } from "../routes/jobDetail/stepModel"

const desktopUa = "Mozilla/5.0 (Macintosh) Chrome/130.0.0.0 Electron/39.8.10 SyrusDesktop/0.1.0 Safari/537.36"

class FakeNotification {
  static permission: NotificationPermission = "granted"
  static instances: FakeNotification[] = []

  title: string
  body?: string
  tag?: string

  constructor(title: string, options?: NotificationOptions) {
    this.title = title
    this.body = options?.body
    this.tag = options?.tag
    FakeNotification.instances.push(this)
  }

  close() {}
}

afterEach(() => {
  vi.useRealTimers()
  vi.unstubAllGlobals()
  vi.restoreAllMocks()
  FakeNotification.permission = "granted"
  FakeNotification.instances = []
  resetEntityStoreForTest()
  resetClientMetricsForTest()
})

describe("queryKeysFor", () => {
  it("maps resource events to the query keys they invalidate", () => {
    expect(queryKeysFor(event("user", null))).toEqual(expect.arrayContaining([["me"]]))
    expect(queryKeysFor(event("job", 42))).toEqual(expect.arrayContaining([["dashboard"], ["jobs"], ["jobs", "42"], ["jobs", "42", "detail"], ["job_run_artifacts", "42"]]))
    expect(queryKeysFor(event("workflow", 7))).toEqual(expect.arrayContaining([["dashboard"], ["workflows"], ["workflows", "7"]]))
    expect(queryKeysFor(event("epic", 5))).toEqual(expect.arrayContaining([["dashboard"], ["epics"], ["epics", "5"]]))
    expect(queryKeysFor(event("repository", 3))).toEqual(expect.arrayContaining([
      ["dashboard"],
      ["repositories"],
      ["repositories", "3", "detail"],
      ["repositories", "3", "jobs"],
      ["repositories", "3", "health_history"],
      ["repositories", "3", "delivery"],
      ["repositories", "3", "syrus_yml"]
    ]))
    expect(queryKeysFor(event("landing_lanes", 3))).toEqual(expect.arrayContaining([["landing_lanes"]]))
    expect(queryKeysFor(event("design_doc", 19))).toEqual(expect.arrayContaining([["design_docs"], ["design_docs", "detail", "19"]]))
    expect(queryKeysFor(event("operator_briefing", 2))).toEqual(expect.arrayContaining([["operator_briefing"]]))
    expect(queryKeysFor(event("chat", 5))).toEqual(expect.arrayContaining([["chats"], ["chats", "5"]]))
    expect(queryKeysFor({ ...event("chat", 5), changed: ["messages"] })).toEqual([["chats", "5"]])
    expect(queryKeysFor({ ...event("chat", 5), changed: ["media"] })).toEqual(expect.arrayContaining([["chats"], ["chats", "5"], ["chat_media", "5"], ["whiteboard_snapshots", "5"]]))
    expect(queryKeysFor(event("provider_availability", "codex"))).toEqual(expect.arrayContaining([["dashboard"], ["chats"]]))
    expect(queryKeysFor(event("admin_overview", null))).toEqual(expect.arrayContaining([
      ["admin", "overview"],
      ["admin", "stuck"]
    ]))
    expect(queryKeysFor(event("unknown", 1))).toEqual([])
  })

  it("does not refetch every plugin sidebar badge for job and workflow events", () => {
    // Sidebar badges have their own polling cadence. Invalidating their shared
    // prefix for every lifecycle event creates one request per plugin per event.
    expect(queryKeysFor(event("job", null))).not.toContainEqual(["sidebar_badge"])
    expect(queryKeysFor(event("job", 42))).not.toContainEqual(["sidebar_badge"])
    expect(queryKeysFor(event("workflow", null))).not.toContainEqual(["sidebar_badge"])
    expect(queryKeysFor(event("workflow", 7))).not.toContainEqual(["sidebar_badge"])
  })

  it("maps nested workflow progress job events to the workflows query prefix", () => {
    expect(
      queryKeysFor({
        ...event("job", 42),
        changed: ["run.updated", "state"]
      })
    ).toContainEqual(["jobs", "42", "workflows"])
  })

  it("targets heavyweight job sections by the changed fields", () => {
    const feedback = queryKeysFor({ ...event("job", 42), changed: ["feedback.updated"] })
    expect(feedback).toContainEqual(["jobs", "42", "pending_feedback"])
    expect(feedback).toContainEqual(["jobs", "42", "tab", "summary"])
    expect(feedback).not.toContainEqual(["jobs", "42", "tab", "review"])

    const artifact = queryKeysFor({ ...event("job", 42), changed: ["artifact.updated"] })
    expect(artifact).toContainEqual(["jobs", "42", "tab", "review"])
    expect(artifact).not.toContainEqual(["jobs", "42", "tab", "summary"])
  })
})

describe("applyAppEvent", () => {
  it("refreshes the small current-user query for user events", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["me"], {})
    queryClient.setQueryData(["bootstrap"], {})

    applyAppEvent(queryClient, event("user", 1))

    expect(queryClient.getQueryState(["me"])?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(["bootstrap"])?.isInvalidated).toBe(false)
  })

  it("invalidates dashboard and chats when provider availability changes", () => {
    vi.useFakeTimers()
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chats"], {})
    queryClient.setQueryData(["bootstrap"], {})
    queryClient.setQueryData(["jobs"], {})
    queryClient.setQueryData(["chats", "9"], {})

    queryClient.setQueryData(["dashboard", "rows"], {})
    applyAppEvent(queryClient, {
      type: "provider_availability.changed",
      resource: "provider_availability",
      id: "codex",
      changed: ["provider_availability"]
    })

    expect(queryClient.getQueryState(["chats"])?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(["bootstrap"])?.isInvalidated).toBe(false)
    expect(queryClient.getQueryState(["jobs"])?.isInvalidated).toBe(false)
    expect(queryClient.getQueryState(["chats", "9"])?.isInvalidated).toBe(false)
    vi.advanceTimersByTime(0)
    expect(queryClient.getQueryState(["dashboard", "rows"])?.isInvalidated).toBe(true)
  })

  it("invalidates the operator briefing query when a briefing block is submitted", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["operator_briefing"], {})
    queryClient.setQueryData(["operator_briefing", "history"], {})

    applyAppEvent(queryClient, {
      type: "operator_briefing.block_submitted",
      resource: "operator_briefing",
      id: 2,
      changed: ["blocks"],
      payload: {
        block: {
          key: "overview",
          title: "Overview"
        }
      }
    })

    expect(queryClient.getQueryState(["operator_briefing"])?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(["operator_briefing", "history"])?.isInvalidated).toBe(false)
  })

  it("updates and invalidates notification cache when a notification is created", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["notifications", "preferences"], {})
    queryClient.setQueryData(["bootstrap"], { unread_notifications_count: 0 })

    applyAppEvent(queryClient, { type: "notification_created", unread_count: 3 })

    expect(queryClient.getQueryData(["notifications"])).toMatchObject({
      notifications: [],
      unread_count: 3
    })
    expect(queryClient.getQueryData(["bootstrap"])).toMatchObject({ unread_notifications_count: 3 })
    expect(queryClient.getQueryState(["notifications"])?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(["notifications", "preferences"])?.isInvalidated).toBe(false)
  })

  it("dispatches a native browser notification when permission is granted", () => {
    vi.stubGlobal("Notification", FakeNotification)
    FakeNotification.permission = "granted"
    const queryClient = new QueryClient()

    applyAppEvent(queryClient, {
      type: "notification_created",
      unread_count: 1,
      payload: {
        notification: { id: 1, kind: "pr_merged", body: "PR #4 merged", job_id: 4, pr_url: null }
      }
    })

    expect(FakeNotification.instances).toHaveLength(1)
    expect(FakeNotification.instances[0].title).toBe("PR merged")
    expect(FakeNotification.instances[0].body).toBe("PR #4 merged")
    expect(FakeNotification.instances[0].tag).toBe("syrus-notification-1")
  })

  it("dispatches with no dedupe tag when the notification payload lacks an id", () => {
    vi.stubGlobal("Notification", FakeNotification)
    FakeNotification.permission = "granted"
    const queryClient = new QueryClient()

    applyAppEvent(queryClient, {
      type: "notification_created",
      unread_count: 1,
      payload: {
        notification: { kind: "pr_merged", body: "PR #4 merged", job_id: 4, pr_url: null }
      }
    })

    expect(FakeNotification.instances).toHaveLength(1)
    expect(FakeNotification.instances[0].tag).toBeUndefined()
  })

  it("does not dispatch a native browser notification when permission has not been granted", () => {
    vi.stubGlobal("Notification", FakeNotification)
    FakeNotification.permission = "default"
    const queryClient = new QueryClient()

    applyAppEvent(queryClient, {
      type: "notification_created",
      unread_count: 1,
      payload: {
        notification: { id: 1, kind: "pr_merged", body: "PR #4 merged", job_id: 4, pr_url: null }
      }
    })

    expect(FakeNotification.instances).toHaveLength(0)
  })

  it("dispatches a native browser notification inside the desktop shell too -- Electron main's own dispatch is fallback-only now", () => {
    vi.spyOn(navigator, "userAgent", "get").mockReturnValue(desktopUa)
    vi.stubGlobal("Notification", FakeNotification)
    FakeNotification.permission = "granted"
    const queryClient = new QueryClient()

    applyAppEvent(queryClient, {
      type: "notification_created",
      unread_count: 1,
      payload: {
        notification: { id: 1, kind: "pr_merged", body: "PR #4 merged", job_id: 4, pr_url: null }
      }
    })

    expect(FakeNotification.instances).toHaveLength(1)
  })

  it("marks one cached notification read when a notification read event arrives", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["notifications", "preferences"], {})
    queryClient.setQueryData(["notifications"], notificationsCache([notification(1), notification(2)], 2))

    applyAppEvent(queryClient, {
      type: "notification_read",
      unread_count: 1,
      payload: {
        notification_ids: [2],
        read_at: "2026-06-25T12:01:00Z"
      }
    })

    expect(queryClient.getQueryData<ReturnType<typeof notificationsCache>>(["notifications"])).toMatchObject({
      unread_count: 1,
      notifications: [
        { id: 1, read_at: null },
        { id: 2, read_at: "2026-06-25T12:01:00Z" }
      ]
    })
    expect(queryClient.getQueryState(["notifications"])?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(["notifications", "preferences"])?.isInvalidated).toBe(false)
  })

  it("marks all cached notifications read when a bulk read event arrives", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["notifications"], notificationsCache([notification(1), notification(2, "2026-06-25T11:00:00Z")], 1))

    applyAppEvent(queryClient, {
      type: "notification_read",
      unread_count: 0,
      payload: {
        all_read: true,
        read_at: "2026-06-25T12:01:00Z"
      }
    })

    expect(queryClient.getQueryData<ReturnType<typeof notificationsCache>>(["notifications"])).toMatchObject({
      unread_count: 0,
      notifications: [
        { id: 1, read_at: "2026-06-25T12:01:00Z" },
        { id: 2, read_at: "2026-06-25T11:00:00Z" }
      ]
    })
  })

  it("invalidates cheap job query keys immediately and coalesces job detail", () => {
    vi.useFakeTimers()
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    const detailQueryKey = ["jobs", "42", "detail", "?page=2"]
    queryClient.setQueryData(detailQueryKey, { job: { id: 42 } })

    applyAppEvent(queryClient, event("job", 42))

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["jobs"], exact: true }))
    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["jobs", "42"], exact: true }))
    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["job_run_artifacts", "42"] }))
    expect(invalidate).not.toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["jobs", "42", "detail"] }))
    expect(queryClient.getQueryState(detailQueryKey)?.isInvalidated).toBe(false)

    vi.advanceTimersByTime(0)

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["jobs", "42", "detail"] }))
    expect(queryClient.getQueryState(detailQueryKey)?.isInvalidated).toBe(true)
  })

  it("does not refresh recent chats for unrelated high-churn job progress", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chats", "recent"], { groups: [] })

    applyAppEvent(queryClient, {
      ...event("job", 42),
      changed: ["run.updated", "last_heartbeat_at"],
      payload: { fields: { state: "running" } }
    })

    expect(queryClient.getQueryState(["chats", "recent"])?.isInvalidated).toBe(false)
  })

  it("does not fan out a job event to source diff or review comment queries under the jobs prefix", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["jobs", "42"], {})
    queryClient.setQueryData(["jobs", "43"], {})
    queryClient.setQueryData(["jobs"], { jobs: [] })
    queryClient.setQueryData(["jobs", "42", "detail", ""], { job: { id: 42 } })
    queryClient.setQueryData(["jobs", "42", "source_diff", ""], { files: [] })
    queryClient.setQueryData(["jobs", "42", "diff_review_comments", "job_source_diff", ""], { comments: [] })

    applyAppEvent(queryClient, event("job", 42))

    expect(queryClient.getQueryState(["jobs"])?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(["jobs", "42"])?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(["jobs", "42", "source_diff", ""])?.isInvalidated).toBe(false)
    expect(queryClient.getQueryState(["jobs", "42", "diff_review_comments", "job_source_diff", ""])?.isInvalidated).toBe(false)
    expect(queryClient.getQueryState(["jobs", "43"])?.isInvalidated).toBe(false)
  })

  it("marks hidden-tab event invalidations stale without immediate REST catch-up, then refetches each stale target once on visibility", () => {
    vi.useFakeTimers()
    vi.spyOn(document, "visibilityState", "get").mockReturnValue("hidden")
    const queryClient = new QueryClient()
    const observe = (queryKey: string[]) => {
      const load = vi.fn(async () => ({}))
      queryClient.setQueryData(queryKey, {})
      const observer = new QueryObserver(queryClient, { queryKey, queryFn: load, staleTime: Infinity })
      return { queryKey, load, unsubscribe: observer.subscribe(() => {}) }
    }
    const targets = [observe(["jobs"]), observe(["jobs", "42"]), observe(["jobs", "42", "detail", "?page=2"])]
    const unrelated = observe(["jobs", "42", "source_diff", ""])
    const inactive = ["jobs", "42", "detail", "?page=3"]
    const inactiveLoad = vi.fn(async () => ({}))
    queryClient.setQueryDefaults(inactive, { queryFn: inactiveLoad })
    queryClient.setQueryData(inactive, {})

    try {
      applyAppEvent(queryClient, event("job", 42))
      applyAppEvent(queryClient, event("job", 42))
      vi.advanceTimersByTime(0)

      for (const { queryKey, load } of targets) {
        expect(queryClient.getQueryState(queryKey)?.isInvalidated, queryKey.join("/")).toBe(true)
        expect(load, queryKey.join("/")).not.toHaveBeenCalled()
      }
      expect(queryClient.getQueryState(unrelated.queryKey)?.isInvalidated).toBe(false)

      vi.spyOn(document, "visibilityState", "get").mockReturnValue("visible")
      document.dispatchEvent(new Event("visibilitychange"))

      for (const { queryKey, load } of targets) expect(load, queryKey.join("/")).toHaveBeenCalledOnce()
      expect(unrelated.load).not.toHaveBeenCalled()
      expect(inactiveLoad).not.toHaveBeenCalled()
    } finally {
      for (const { unsubscribe } of [...targets, unrelated]) unsubscribe()
    }
  })

  it("includes active chat-pins query variants in hidden-tab reconnect recovery", () => {
    vi.spyOn(document, "visibilityState", "get").mockReturnValue("hidden")
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chat-pins", "9", ""], { pins: [] })
    queryClient.setQueryData(["chat-pins", "9", "?q=needle"], { pins: [] })
    queryClient.setQueryData(["chat-pins", "10", ""], { pins: [] })
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    const pinsObserver = new QueryObserver(queryClient, {
      queryKey: ["chat-pins", "9", ""],
      queryFn: async () => ({ pins: [] }),
      staleTime: Infinity
    })
    const searchedPinsObserver = new QueryObserver(queryClient, {
      queryKey: ["chat-pins", "9", "?q=needle"],
      queryFn: async () => ({ pins: [] }),
      staleTime: Infinity
    })
    const unsubscribePins = pinsObserver.subscribe(() => {})
    const unsubscribeSearchedPins = searchedPinsObserver.subscribe(() => {})

    try {
      recoverAppEventContinuity(queryClient)

      expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chat-pins", "9", ""], exact: true, refetchType: "none" }))
      expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chat-pins", "9", "?q=needle"], exact: true, refetchType: "none" }))
      expect(queryClient.getQueryState(["chat-pins", "9", ""])?.isInvalidated).toBe(true)
      expect(queryClient.getQueryState(["chat-pins", "9", "?q=needle"])?.isInvalidated).toBe(true)
      expect(queryClient.getQueryState(["chat-pins", "10", ""])?.isInvalidated).toBe(false)
    } finally {
      unsubscribePins()
      unsubscribeSearchedPins()
    }
  })

  it("recovers chat-pins variants when a chat channel reconnects", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chat-pins", "9", ""], { pins: [] })
    queryClient.setQueryData(["chat-pins", "9", "?q=needle"], { pins: [] })
    queryClient.setQueryData(["chat-pins", "10", ""], { pins: [] })
    const detail = ["chats", "9", ""]
    queryClient.setQueryData(detail, {})

    recoverChatResourceContinuity(queryClient, 9)

    expect(queryClient.getQueryState(detail)?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(["chat-pins", "9", ""])?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(["chat-pins", "9", "?q=needle"])?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(["chat-pins", "10", ""])?.isInvalidated).toBe(false)
  })

  it("refetches cached bookmark variants when a chat channel reconnects", async () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chat-bookmarks", "9", ""], {
      bookmarks: [{ id: 1, label: "Stale", chat_message_id: 1 }]
    })
    queryClient.setQueryData(["chat-bookmarks", "10", ""], {
      bookmarks: [{ id: 2, label: "Other chat", chat_message_id: 2 }]
    })
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    const observer = new QueryObserver(queryClient, {
      queryKey: ["chat-bookmarks", "9", ""],
      queryFn: async () => ({ bookmarks: [{ id: 3, label: "Recovered", chat_message_id: 3 }] }),
      staleTime: Infinity
    })
    const unsubscribe = observer.subscribe(() => {})

    try {
      recoverChatResourceContinuity(queryClient, 9)

      expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chat-bookmarks", "9"] }))
      await vi.waitFor(() => {
        expect(queryClient.getQueryData(["chat-bookmarks", "9", ""])).toEqual({
          bookmarks: [{ id: 3, label: "Recovered", chat_message_id: 3 }]
        })
      })
      expect(queryClient.getQueryData(["chat-bookmarks", "10", ""])).toEqual({
        bookmarks: [{ id: 2, label: "Other chat", chat_message_id: 2 }]
      })
    } finally {
      unsubscribe()
    }
  })

  it("coalesces dashboard invalidations from event bursts", () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date("2026-05-30T12:00:00.000Z"))
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, event("job", 42))
    applyAppEvent(queryClient, event("workflow", 7))

    expect(invalidate).not.toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["dashboard"], exact: true }))

    vi.advanceTimersByTime(0)

    expect(dashboardInvalidationCount(invalidate)).toBe(1)

    applyAppEvent(queryClient, event("job", 42))
    applyAppEvent(queryClient, event("workflow", 7))
    vi.advanceTimersByTime(4_999)

    expect(dashboardInvalidationCount(invalidate)).toBe(1)

    vi.advanceTimersByTime(1)

    expect(dashboardInvalidationCount(invalidate)).toBe(2)
  })

  it("refreshes dashboard rows when only a step changes on a running Job", () => {
    vi.useFakeTimers()
    const client = new QueryClient()
    const rows = ["dashboard", "rows", "?subject=job"]
    client.setQueryData(rows, {})
    applyAppEvent(client, { ...event("job", 42), changed: ["step.updated", "state"], payload: { fields: { state: "running" } } })
    vi.advanceTimersByTime(0)
    expect(client.getQueryState(rows)?.isInvalidated).toBe(true)
  })

  it("targets mounted dashboard list queries instead of an unused exact root key", () => {
    vi.useFakeTimers()
    const queryClient = new QueryClient()
    const chrome = ["dashboard", "chrome", "?state=open"]
    const rows = ["dashboard", "rows", "?state=open"]
    const graph = ["dashboard", "graph", "jobs", "?state=open"]
    const diff = ["jobs", "42", "source_diff", ""]
    for (const key of [chrome, rows, graph, diff]) queryClient.setQueryData(key, {})

    applyAppEvent(queryClient, event("job", 42))
    vi.advanceTimersByTime(0)

    expect(queryClient.getQueryState(chrome)?.isInvalidated).toBe(false)
    expect(queryClient.getQueryState(rows)?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(graph)?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(diff)?.isInvalidated).toBe(false)
    vi.advanceTimersByTime(15_000)
    expect(queryClient.getQueryState(chrome)?.isInvalidated).toBe(true)
  })

  it("targets repository index list queries without invalidating repository detail or plugin tab queries", () => {
    const queryClient = new QueryClient()
    const lists = [["repositories"], ["repositories", ""], ["repositories", "?archived=true"]]
    const unrelated = [["repositories", "3"], ["repositories", "3", "tests", ""], ["repositories", "owners"]]
    for (const key of [...lists, ...unrelated]) queryClient.setQueryData(key, {})

    applyAppEvent(queryClient, event("repository", 3))

    for (const key of lists) expect(queryClient.getQueryState(key)?.isInvalidated, key.join("/")).toBe(true)
    for (const key of unrelated) expect(queryClient.getQueryState(key)?.isInvalidated, key.join("/")).toBe(false)
  })

  it("applies chat replace-tail payloads directly to cached chat data", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    queryClient.setQueryData(
      ["chats", "9", ""],
      chatPayload([
        message(1, "user", "old"),
        message(2, "tool_use", "read a", { tool_name: "Read", content: { input: { file_path: "a.rb" } } }),
        message(3, "tool_use", "read b", { tool_name: "Read", content: { input: { file_path: "b.rb" } } })
      ])
    )

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "replace_tail",
        replace_from_id: 3,
        turn_in_flight: false,
        agent_busy: true,
        stop_requested_at: "2026-05-30T12:00:00Z",
        last_message_at: "2026-05-30T12:01:00Z",
        messages: [
          message(3, "tool_use", "read b again", { tool_name: "Read", content: { input: { file_path: "b.rb" } } }),
          message(4, "tool_result", "b result", { tool_name: "Read", content: { result: [{ type: "text", text: "b" }] } }),
          message(5, "assistant", "done")
        ]
      }
    })

    expect(invalidate).not.toHaveBeenCalled()
    const updated = queryClient.getQueryData<ReturnType<typeof chatPayload>>(["chats", "9", ""])
    expect(updated?.chat.turn_in_flight).toBe(false)
    expect(updated?.chat.agent_busy).toBe(true)
    expect(updated?.chat.stop_requested_at).toBe("2026-05-30T12:00:00Z")
    expect(updated?.chat.last_message_at).toBe("2026-05-30T12:01:00Z")
    expect(updated?.messages).toEqual([
      message(1, "user", "old"),
      message(2, "tool_use", "read a", { tool_name: "Read", content: { input: { file_path: "a.rb" } } }),
      message(3, "tool_use", "read b again", { tool_name: "Read", content: { input: { file_path: "b.rb" } } }),
      message(4, "tool_result", "b result", { tool_name: "Read", content: { result: [{ type: "text", text: "b" }] } }),
      message(5, "assistant", "done")
    ])
  })

  it("invalidates chat queries when a typed chat event arrives before chat data is cached", () => {
    vi.useFakeTimers()
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "replace_tail",
        replace_from_id: 1,
        messages: [message(1, "assistant", "fast response")]
      }
    })

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats"], exact: true }))
    expect(invalidate).not.toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))

    vi.runOnlyPendingTimers()

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))
  })

  it("upserts changed chat messages without discarding adjacent cached messages", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chats", "9", ""], chatPayload([message(1, "user", "old"), message(2, "assistant", "partial")]))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: { action: "upsert_messages", messages: [message(2, "assistant", "complete"), message(3, "tool_use", "next")] }
    })

    const updated = queryClient.getQueryData<ReturnType<typeof chatPayload>>(["chats", "9", ""])
    expect(updated?.messages.map(({ id, text }) => [id, text])).toEqual([
      [1, "old"],
      [2, "complete"],
      [3, "next"]
    ])
  })

  it("invalidates chat details for oversized chat message payloads while updating turn state", () => {
    vi.useFakeTimers()
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    queryClient.setQueryData(["chats", "9", ""], chatPayload([message(1, "user", "old")]))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "invalidate_messages",
        turn_in_flight: false,
        agent_busy: true,
        stop_requested_at: "2026-05-30T12:00:00Z",
        queued_messages: []
      }
    })

    const updated = queryClient.getQueryData<ReturnType<typeof chatPayload>>(["chats", "9", ""])
    expect(updated?.chat.turn_in_flight).toBe(false)
    expect(updated?.chat.agent_busy).toBe(true)
    expect(updated?.chat.stop_requested_at).toBe("2026-05-30T12:00:00Z")
    expect(invalidate).not.toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))

    vi.runOnlyPendingTimers()

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))
  })

  it("invalidates chat queries instead of crashing when cached chat messages are malformed", () => {
    vi.useFakeTimers()
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    queryClient.setQueryData(["chats", "9", ""], {
      ...chatPayload([message(1, "user", "old")]),
      messages: undefined
    })

    expect(() =>
      applyAppEvent(queryClient, {
        ...event("chat", 9),
        payload: {
          action: "replace_tail",
          replace_from_id: 1,
          messages: [message(1, "assistant", "fresh response")]
        }
      })
    ).not.toThrow()

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats"], exact: true }))
    expect(invalidate).not.toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))

    vi.runOnlyPendingTimers()

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))
  })

  it("updates chat state without crashing when cached chat details are missing the nested chat record", () => {
    vi.useFakeTimers()
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    queryClient.setQueryData(["chats", "9", ""], {
      ...chatPayload([message(1, "user", "old")]),
      chat: undefined
    } as unknown as ChatPayload)

    expect(() =>
      applyAppEvent(queryClient, {
        ...event("chat", 9),
        payload: {
          action: "invalidate_messages",
          turn_in_flight: false,
          agent_busy: true,
          stop_requested_at: "2026-05-30T12:00:00Z",
          queued_messages: []
        }
      })
    ).not.toThrow()

    const updated = queryClient.getQueryData<ChatPayload>(["chats", "9", ""])
    expect(updated?.chat).toBeUndefined()

    vi.runOnlyPendingTimers()

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))
  })

  it("invalidates chat queries for queued pending action updates", () => {
    vi.useFakeTimers()
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      changed: ["pending_action_updated"],
      payload: {
        action: "pending_action_updated",
        pending_action_id: 12,
        state: "pending"
      }
    })

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats"], exact: true }))
    expect(invalidate).not.toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))

    vi.runOnlyPendingTimers()

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))
  })

  it("applies a lightweight turn-state payload to the recent-chats sidebar without touching the open chat detail query", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    const sidebarKey = recentChatsQueryKey({ chat_types: ["agent", "group"] })
    queryClient.setQueryData(["chats", "recent"], {
      groups: [
        {
          key: "general",
          label: "General",
          repository_id: null,
          chats: [
            { ...chatPayload([]).chat, turn_in_flight: false, agent_busy: false, current: false, last_message_at: "2026-05-30T11:00:00Z", unread: false }
          ],
          has_more: false
        }
      ],
      repositories: []
    })
    queryClient.setQueryData(sidebarKey, {
      groups: [
        {
          key: "general",
          label: "General",
          repository_id: null,
          chats: [
            { ...chatPayload([]).chat, turn_in_flight: false, agent_busy: false, current: false, last_message_at: "2026-05-30T11:00:00Z", unread: false }
          ],
          has_more: false
        }
      ],
      repositories: []
    })
    queryClient.setQueryData(["chats", "9", ""], chatPayload([message(1, "user", "old")]))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: { action: "update_turn_state", turn_in_flight: true, agent_busy: true }
    })

    expect(invalidate).not.toHaveBeenCalled()
    const recent = queryClient.getQueryData<{ groups: Array<{ chats: Array<{ id: number; turn_in_flight?: boolean; agent_busy?: boolean }> }> }>([
      "chats",
      "recent"
    ])
    expect(recent?.groups[0].chats[0].turn_in_flight).toBe(true)
    expect(recent?.groups[0].chats[0].agent_busy).toBe(true)
    const sidebarRecent = queryClient.getQueryData<{ groups: Array<{ chats: Array<{ id: number; turn_in_flight?: boolean; agent_busy?: boolean }> }> }>(
      sidebarKey
    )
    expect(sidebarRecent?.groups[0].chats[0].turn_in_flight).toBe(true)
    expect(sidebarRecent?.groups[0].chats[0].agent_busy).toBe(true)
    // Unlike update_controls/replace_tail, this lightweight payload (sent to
    // every tab over AppUserChannel, not just ChatChannel subscribers
    // actively viewing this chat) never carries message content or touches
    // the open chat-detail query -- that only comes from ChatChannel.
    const detail = queryClient.getQueryData<ReturnType<typeof chatPayload>>(["chats", "9", ""])
    expect(detail?.chat.turn_in_flight).toBe(true)
  })

  it("patches message activity and unread state while reordering recent chats without refetching", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    const first = { ...chatPayload([]).chat, id: 8, pinned: false, last_message_at: "2026-05-30T12:00:00Z", unread: false }
    const active = { ...chatPayload([]).chat, id: 9, pinned: false, last_message_at: "2026-05-30T11:00:00Z", unread: false }
    queryClient.setQueryData(["chats", "recent"], {
      groups: [{ key: "general", label: "General", repository_id: null, chats: [first, active], has_more: false }],
      repositories: []
    })

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      changed: ["sidebar_message_state"],
      payload: { action: "update_sidebar_message_state", turn_in_flight: true, agent_busy: true, last_message_at: "2026-05-30T13:00:00Z", unread: true }
    })

    expect(invalidate).not.toHaveBeenCalled()
    const recent = queryClient.getQueryData<ChatsIndexPayload>(["chats", "recent"])
    expect(recent?.groups[0].chats.map((chat) => chat.id)).toEqual([9, 8])
    expect(recent?.groups[0].chats[0]).toMatchObject({ last_message_at: "2026-05-30T13:00:00Z", unread: true, turn_in_flight: true, agent_busy: true })
  })

  it("scopes unrecognized message-tail events to chat detail without invalidating recent chats", () => {
    vi.useFakeTimers()
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, { ...event("chat", 9), changed: ["messages"], payload: { action: "future_message_tail_action" } })

    expect(invalidate).not.toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats"], exact: true }))
    vi.runOnlyPendingTimers()
    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))
  })

  it("applies chat controls payloads directly to cached chat data", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    queryClient.setQueryData(["chats", "recent"], {
      groups: [
        {
          key: "general",
          label: "General",
          repository_id: null,
          chats: [{ ...chatPayload([]).chat, turn_in_flight: true, agent_busy: true, current: false, last_message_at: "2026-05-30T11:00:00Z", unread: false }],
          has_more: false
        }
      ],
      repositories: []
    })
    queryClient.setQueryData(["chats", "9", ""], chatPayload([message(1, "user", "old")]))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_controls",
        turn_in_flight: false,
        agent_busy: false,
        stop_requested_at: "2026-05-30T12:00:00Z"
      }
    })

    expect(invalidate).not.toHaveBeenCalled()
    const updated = queryClient.getQueryData<ReturnType<typeof chatPayload>>(["chats", "9", ""])
    expect(updated?.chat.turn_in_flight).toBe(false)
    expect(updated?.chat.agent_busy).toBe(false)
    expect(updated?.chat.stop_requested_at).toBe("2026-05-30T12:00:00Z")
    const recent = queryClient.getQueryData<{ groups: Array<{ chats: Array<{ id: number; turn_in_flight?: boolean; agent_busy?: boolean }> }> }>([
      "chats",
      "recent"
    ])
    expect(recent?.groups[0].chats[0].turn_in_flight).toBe(false)
    expect(recent?.groups[0].chats[0].agent_busy).toBe(false)
  })

  it("updates and clears chat turn retry state from controls payloads", () => {
    const queryClient = new QueryClient()
    const state = {
      classification: "chat_turn_crashed",
      classification_label: "Chat turn crashed",
      retryable: true,
      next_auto_retry_at: "2026-09-18T12:05:00Z",
      retry_attempt_count: 1,
      retry_budget_remaining: 2,
      retry_budget: 3,
      auto_retry_exhausted: false,
      provider_circuit_open: false,
      retry_delayed_until: null,
      retry_delay_reason: null,
      state_label: "Retry scheduled"
    }
    queryClient.setQueryData(["chats", "9", ""], chatPayload([message(1, "user", "old")]))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_controls",
        turn_in_flight: true,
        agent_busy: false,
        turn_retry_state: state,
        stop_requested_at: null
      }
    })

    expect(queryClient.getQueryData<ReturnType<typeof chatPayload>>(["chats", "9", ""])?.chat.turn_retry_state).toEqual(state)

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_controls",
        turn_in_flight: true,
        agent_busy: true,
        turn_retry_state: null,
        stop_requested_at: null
      }
    })

    expect(queryClient.getQueryData<ReturnType<typeof chatPayload>>(["chats", "9", ""])?.chat.turn_retry_state).toBeNull()
  })

  it("updates scratchpad_items_count in recent chats when update_controls includes scratchpad_items", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chats", "recent"], {
      groups: [
        {
          key: "general",
          label: "General",
          repository_id: null,
          chats: [
            {
              ...chatPayload([]).chat,
              turn_in_flight: false,
              agent_busy: false,
              current: false,
              last_message_at: "2026-05-30T11:00:00Z",
              unread: false,
              scratchpad_items_count: 3
            }
          ],
          has_more: false
        }
      ],
      repositories: []
    })

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_controls",
        turn_in_flight: false,
        agent_busy: false,
        stop_requested_at: null,
        scratchpad_items: []
      }
    })

    const recent = queryClient.getQueryData<{ groups: Array<{ chats: Array<{ id: number; scratchpad_items_count: number }> }> }>(["chats", "recent"])
    expect(recent?.groups[0].chats[0].scratchpad_items_count).toBe(0)
  })

  it("leaves scratchpad_items_count unchanged in recent chats when update_controls omits scratchpad_items", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chats", "recent"], {
      groups: [
        {
          key: "general",
          label: "General",
          repository_id: null,
          chats: [
            {
              ...chatPayload([]).chat,
              turn_in_flight: false,
              agent_busy: false,
              current: false,
              last_message_at: "2026-05-30T11:00:00Z",
              unread: false,
              scratchpad_items_count: 2
            }
          ],
          has_more: false
        }
      ],
      repositories: []
    })

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_controls",
        turn_in_flight: false,
        agent_busy: false,
        stop_requested_at: null
      }
    })

    const recent = queryClient.getQueryData<{ groups: Array<{ chats: Array<{ id: number; scratchpad_items_count: number }> }> }>(["chats", "recent"])
    expect(recent?.groups[0].chats[0].scratchpad_items_count).toBe(2)
  })

  it("applies chat header payloads directly to cached chat data", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    queryClient.setQueryData(["chats", "9", ""], chatPayload([message(1, "user", "old")]))
    queryClient.setQueryData(["chats", "recent"], {
      groups: [
        {
          key: "general",
          label: "General",
          repository_id: null,
          has_more: false,
          chats: [
            {
              ...chatPayload([]).chat,
              id: 9,
              title: null,
              title_pending: true,
              last_message_at: "2026-05-30T12:00:00Z",
              unread: false
            }
          ]
        }
      ],
      repositories: []
    })

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_header",
        chat: {
          title: "Updated chat",
          title_pending: false,
          pinned_context: "Keep the rollout plan in scope.",
          chat_model: "claude-sonnet-4-6",
          repository: { id: 3, slug: "acme/widgets" },
          cumulative_input_tokens: 1500,
          cumulative_output_tokens: 250,
          cumulative_cost_usd: 0.125
        }
      }
    })

    expect(invalidate).not.toHaveBeenCalled()
    const updated = queryClient.getQueryData<ReturnType<typeof chatPayload>>(["chats", "9", ""])
    expect(updated?.chat.title).toBe("Updated chat")
    expect(updated?.chat.title_pending).toBe(false)
    expect(updated?.chat.pinned_context).toBe("Keep the rollout plan in scope.")
    expect(updated?.chat.chat_model).toBe("claude-sonnet-4-6")
    expect(updated?.chat.repository).toEqual({ id: 3, slug: "acme/widgets" })
    expect(updated?.chat.cumulative_input_tokens).toBe(1500)
    expect(updated?.chat.cumulative_output_tokens).toBe(250)
    expect(updated?.chat.cumulative_cost_usd).toBe(0.125)
    const recent = queryClient.getQueryData<{
      groups: Array<{ chats: Array<{ id: number; title: string | null; title_pending: boolean; repository: { id: number; slug: string } | null }> }>
    }>(["chats", "recent"])
    expect(recent?.groups[0].chats[0].title).toBe("Updated chat")
    expect(recent?.groups[0].chats[0].title_pending).toBe(false)
    expect(recent?.groups[0].chats[0].repository).toEqual({ id: 3, slug: "acme/widgets" })
  })

  it("keeps plugin-owned chats in their server-assigned group after header updates", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chats", "recent"], {
      groups: [
        {
          key: "coworkers",
          label: "Coworkers",
          repository_id: null,
          group_by: "plugin",
          group_value: "coworkers",
          has_more: false,
          chats: [
            {
              ...chatPayload([]).chat,
              id: 9,
              title: "Maya",
              repository: { id: 3, slug: "acme/coworker-workspace" },
              last_message_at: "2026-05-30T12:00:00Z",
              unread: false
            }
          ]
        }
      ],
      repositories: []
    })

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_header",
        chat: { title: "Maya updated" }
      }
    })

    const recent = queryClient.getQueryData<ChatsIndexPayload>(["chats", "recent"])
    expect(recent?.groups).toHaveLength(1)
    expect(recent?.groups[0]).toEqual(
      expect.objectContaining({
        key: "coworkers",
        group_by: "plugin",
        chats: [expect.objectContaining({ id: 9, title: "Maya updated" })]
      })
    )
  })

  it("applies chat header payloads when the cached recent chat list is missing", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    queryClient.setQueryData(["chats", "9", ""], {
      ...chatPayload([message(1, "user", "old")]),
      recent_chats: undefined
    })

    expect(() =>
      applyAppEvent(queryClient, {
        ...event("chat", 9),
        payload: {
          action: "update_header",
          chat: {
            title: "Updated chat",
            title_pending: false
          }
        }
      })
    ).not.toThrow()

    expect(invalidate).not.toHaveBeenCalled()
    const updated = queryClient.getQueryData<ReturnType<typeof chatPayload>>(["chats", "9", ""])
    expect(updated?.chat.title).toBe("Updated chat")
    expect(updated?.recent_chats).toEqual([])
  })

  it("applies chat bookmark payloads directly to the dedicated bookmark cache", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    queryClient.setQueryData(["chat-bookmarks", "9", ""], {
      bookmarks: [{ id: 4, label: "Opening", chat_message_id: 1, anchor_message_id: 1 }]
    })

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "upsert_bookmark",
        bookmark: { id: 5, label: "Fresh aqueduct", chat_message_id: 3, anchor_message_id: 6 }
      }
    })

    expect(invalidate).not.toHaveBeenCalled()
    const updated = queryClient.getQueryData<{ bookmarks: ChatBookmark[] }>(["chat-bookmarks", "9", ""])
    expect(updated?.bookmarks).toEqual([
      { id: 4, label: "Opening", chat_message_id: 1, anchor_message_id: 1 },
      { id: 5, label: "Fresh aqueduct", chat_message_id: 3, anchor_message_id: 6 }
    ])
  })

  it("replaces existing dedicated cached chat bookmarks by id", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chat-bookmarks", "9", ""], {
      bookmarks: [{ id: 4, label: "Opening", chat_message_id: 1, anchor_message_id: 1 }]
    })

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "upsert_bookmark",
        bookmark: { id: 4, label: "Opening revised", chat_message_id: 1, anchor_message_id: 1 }
      }
    })

    const updated = queryClient.getQueryData<{ bookmarks: ChatBookmark[] }>(["chat-bookmarks", "9", ""])
    expect(updated?.bookmarks).toEqual([{ id: 4, label: "Opening revised", chat_message_id: 1, anchor_message_id: 1 }])
  })

  it("applies chat bookmark payloads when the dedicated cached bookmark list is missing", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    queryClient.setQueryData(["chat-bookmarks", "9", ""], {
      bookmarks: undefined
    })

    expect(() =>
      applyAppEvent(queryClient, {
        ...event("chat", 9),
        payload: {
          action: "upsert_bookmark",
          bookmark: { id: 5, label: "Fresh aqueduct", chat_message_id: 3, anchor_message_id: 6 }
        }
      })
    ).not.toThrow()

    expect(invalidate).not.toHaveBeenCalled()
    const updated = queryClient.getQueryData<{ bookmarks: ChatBookmark[] }>(["chat-bookmarks", "9", ""])
    expect(updated?.bookmarks).toEqual([{ id: 5, label: "Fresh aqueduct", chat_message_id: 3, anchor_message_id: 6 }])
  })

  it("invalidates mounted chat-pins query variants on upsert_pin without touching the chat payload cache", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chats", "9", ""], chatPayload([message(1, "user", "old")]))
    queryClient.setQueryData(["chat-pins", "9", ""], { pins: [] })
    queryClient.setQueryData(["chat-pins", "9", "?q=needle"], { pins: [] })
    queryClient.setQueryData(["chat-pins", "10", ""], { pins: [] })
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      changed: ["pins"],
      payload: { action: "upsert_pin", pin: { id: 1, chat_message_id: 3 } }
    })

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chat-pins", "9"] }))
    expect(queryClient.getQueryState(["chat-pins", "9", ""])?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(["chat-pins", "9", "?q=needle"])?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(["chat-pins", "10", ""])?.isInvalidated).toBe(false)
    const untouched = queryClient.getQueryData<ReturnType<typeof chatPayload>>(["chats", "9", ""])
    expect(untouched?.bookmarks).toEqual([])
  })

  it("invalidates mounted chat-pins query variants on remove_pin", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chat-pins", "9", ""], { pins: [] })
    queryClient.setQueryData(["chat-pins", "9", "?q=needle"], { pins: [] })
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      changed: ["pins"],
      payload: { action: "remove_pin", pin: { id: 1, chat_message_id: 3 } }
    })

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chat-pins", "9"] }))
    expect(queryClient.getQueryState(["chat-pins", "9", ""])?.isInvalidated).toBe(true)
    expect(queryClient.getQueryState(["chat-pins", "9", "?q=needle"])?.isInvalidated).toBe(true)
  })

  it("applies chat agent question payloads directly to cached chat data", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    queryClient.setQueryData(["chats", "9", ""], chatPayload([message(1, "user", "old")]))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_agent_questions",
        agent_questions: [
          {
            id: 7,
            questions: [{ question: "Which path?", options: ["Fast", "Careful"], multiple: false }],
            asked_at: "2026-05-30T12:00:00Z",
            app_answer_path: "/api/v1/app/chats/9/agent_questions/7/answer"
          }
        ]
      }
    })

    expect(invalidate).not.toHaveBeenCalled()
    const updated = queryClient.getQueryData<ReturnType<typeof chatPayload>>(["chats", "9", ""])
    expect(updated?.agent_questions).toEqual([
      {
        id: 7,
        questions: [{ question: "Which path?", options: ["Fast", "Careful"], multiple: false }],
        asked_at: "2026-05-30T12:00:00Z",
        app_answer_path: "/api/v1/app/chats/9/agent_questions/7/answer"
      }
    ])
  })

  it("invalidates cached chat data for pending action updates", () => {
    vi.useFakeTimers()
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    queryClient.setQueryData(["chats", "9", ""], chatPayload([message(1, "assistant", "Confirm?")]))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "pending_action_updated",
        pending_action_id: 7,
        chat_message_id: 1
      }
    })

    expect(invalidate).not.toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))

    vi.runOnlyPendingTimers()

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))
  })

  it("invalidates cached chat data for orphaned pending action updates", () => {
    vi.useFakeTimers()
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "pending_action_updated",
        pending_action_id: 7,
        chat_message_id: null
      }
    })

    expect(invalidate).not.toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))

    vi.runOnlyPendingTimers()

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))
  })

  it("falls back to invalidating recent chats and chat detail when update_proposal has no serialized proposal", () => {
    vi.useFakeTimers()
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_proposal",
        proposal_id: 42
      }
    })

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "recent"] }))
    expect(invalidate).not.toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))
    expect(invalidate).not.toHaveBeenCalledWith({ queryKey: ["chats"] })

    vi.runOnlyPendingTimers()

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))
  })

  it("patches the cached proposal in place and dispatches syrus:proposal-updated when update_proposal carries the serialized proposal", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    const dispatched: CustomEvent[] = []
    window.addEventListener("syrus:proposal-updated", (e) => dispatched.push(e as CustomEvent))

    const proposedProposal = chatProposal(42, { state: "proposed", proposed: true })
    queryClient.setQueryData(["chats", "9", ""], chatPayload([message(5, "assistant", "Proposal", { proposal: proposedProposal })]))

    const confirmedProposal = chatProposal(42, { state: "confirmed", proposed: false, resolved: true })
    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_proposal",
        proposal_id: 42,
        proposal: confirmedProposal,
        pending_proposal_count: 3
      }
    })

    const patched = queryClient.getQueryData<{ messages: Array<{ proposal?: { state: string } }>; pending_proposal_count: number }>(["chats", "9", ""])
    expect(patched?.messages[0].proposal?.state).toBe("confirmed")
    expect(patched?.pending_proposal_count).toBe(3)

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "recent"] }))
    expect(invalidate).not.toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9"] }))

    expect(dispatched).toHaveLength(1)
    expect(dispatched[0].detail).toEqual({ chatSessionId: "9", proposal: confirmedProposal })
  })

  it("adds a chat Jobs-tab pending-proposal card immediately when a new Job proposal broadcasts as proposed", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chats", "9", "job_status"], chatJobStatusPayload([]))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_proposal",
        proposal_id: 42,
        job_status_proposal: chatJobStatusPendingProposal(42, { kind: "job", state: "proposed" })
      }
    })

    const patched = queryClient.getQueryData<{ pending_proposals: Array<{ id: number; kind: string }> }>(["chats", "9", "job_status"])
    expect(patched?.pending_proposals?.map((entry) => entry.id)).toEqual([42])
    expect(patched?.pending_proposals?.[0].kind).toBe("job")
  })

  it("adds a chat Jobs-tab pending-proposal card immediately when a new Epic proposal broadcasts as proposed", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chats", "9", "job_status"], chatJobStatusPayload([]))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_proposal",
        proposal_id: 43,
        job_status_proposal: chatJobStatusPendingProposal(43, { kind: "epic", state: "proposed", active_children_count: 2 })
      }
    })

    const patched = queryClient.getQueryData<{ pending_proposals: Array<{ id: number; kind: string }> }>(["chats", "9", "job_status"])
    expect(patched?.pending_proposals?.map((entry) => entry.id)).toEqual([43])
    expect(patched?.pending_proposals?.[0].kind).toBe("epic")
  })

  it("removes a chat Jobs-tab pending-proposal card immediately when it is confirmed, rejected, or withdrawn", () => {
    for (const state of ["confirmed", "rejected", "withdrawn"]) {
      const queryClient = new QueryClient()
      queryClient.setQueryData(["chats", "9", "job_status"], chatJobStatusPayload([chatJobStatusPendingProposal(42, { state: "proposed" })]))

      applyAppEvent(queryClient, {
        ...event("chat", 9),
        payload: {
          action: "update_proposal",
          proposal_id: 42,
          job_status_proposal: chatJobStatusPendingProposal(42, { state })
        }
      })

      const patched = queryClient.getQueryData<{ pending_proposals: Array<{ id: number }> }>(["chats", "9", "job_status"])
      expect(patched?.pending_proposals).toEqual([])
    }
  })

  it("does not patch a different chat's job_status pending-proposal cache", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chats", "9", "job_status"], chatJobStatusPayload([]))
    queryClient.setQueryData(["chats", "10", "job_status"], chatJobStatusPayload([]))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_proposal",
        proposal_id: 42,
        job_status_proposal: chatJobStatusPendingProposal(42, { state: "proposed" })
      }
    })

    const untouched = queryClient.getQueryData<{ pending_proposals: Array<{ id: number }> }>(["chats", "10", "job_status"])
    expect(untouched?.pending_proposals).toEqual([])
  })

  it("does not corrupt job_status cache when update_controls arrives", () => {
    const queryClient = new QueryClient()
    const jobStatusData = [
      {
        kind: "job",
        job_id: 1,
        slug: "JOB-1",
        title: "Test",
        state: "open",
        workflow_step: null,
        active_workflow: null,
        pr_number: null,
        pr_url: null,
        blocker: null
      }
    ]
    queryClient.setQueryData(["chats", "9", ""], chatPayload([message(1, "user", "hello")]))
    queryClient.setQueryData(["chats", "9", "job_status"], jobStatusData)

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_controls",
        turn_in_flight: false,
        agent_busy: false,
        stop_requested_at: null
      }
    })

    expect(queryClient.getQueryData(["chats", "9", "job_status"])).toEqual(jobStatusData)
  })

  it("does not corrupt job_status cache when update_header arrives", () => {
    const queryClient = new QueryClient()
    const jobStatusData = [
      {
        kind: "job",
        job_id: 1,
        slug: "JOB-1",
        title: "Test",
        state: "open",
        workflow_step: null,
        active_workflow: null,
        pr_number: null,
        pr_url: null,
        blocker: null
      }
    ]
    queryClient.setQueryData(["chats", "9", ""], chatPayload([message(1, "user", "hello")]))
    queryClient.setQueryData(["chats", "9", "job_status"], jobStatusData)

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "update_header",
        chat: { title: "New Title" }
      }
    })

    expect(queryClient.getQueryData(["chats", "9", "job_status"])).toEqual(jobStatusData)
  })

  it("dispatches a syrus:job-status-changed DOM event for job_status_changed payloads", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    const dispatched: CustomEvent[] = []
    window.addEventListener("syrus:job-status-changed", (e) => dispatched.push(e as CustomEvent))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "job_status_changed",
        job_id: 77
      }
    })

    expect(dispatched).toHaveLength(1)
    expect(dispatched[0].detail).toEqual({ job_id: 77, chat_session_id: 9 })
    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "recent"] }))
  })

  it("invalidates job status when a changed job is absent from the broadcast payload", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: { action: "job_status_changed", job_id: 77 }
    })

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9", "job_status"] }))
  })

  it("invalidates job status for a restricted Job without exposing its id", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: { action: "job_status_changed" }
    })

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["chats", "9", "job_status"] }))
  })

  it("dispatches a syrus:theme-preview DOM event for open_theme_preview payloads", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")
    const dispatched: CustomEvent[] = []
    window.addEventListener("syrus:theme-preview", (e) => dispatched.push(e as CustomEvent))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: {
        action: "open_theme_preview",
        theme_id: 42,
        path: "/design_system?theme_id=42"
      }
    })

    expect(dispatched).toHaveLength(1)
    expect(dispatched[0].detail).toEqual({ chat_session_id: 9, theme_id: 42, path: "/design_system?theme_id=42" })
    expect(invalidate).not.toHaveBeenCalled()
  })

  it("dispatches a generic live tool presentation without persisting replay state", () => {
    const queryClient = new QueryClient()
    const dispatched: CustomEvent[] = []
    window.addEventListener("syrus:tool-presentation", (e) => dispatched.push(e as CustomEvent))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: { action: "open_tool_presentation", presentation: "example", title_i18n_key: "example:title", path: "/example?q=kept" }
    })

    expect(dispatched).toHaveLength(1)
    expect(dispatched[0].detail).toEqual({
      chat_session_id: 9,
      action: "open_tool_presentation",
      presentation: "example",
      title_i18n_key: "example:title",
      path: "/example?q=kept"
    })
    expect(queryClient.getQueryData(["chats", "9"])).toBeUndefined()
  })
})

describe("applyAppEvent revisioned event patches", () => {
  it("patches the normalized entity store from a resource event's payload.fields", () => {
    const queryClient = new QueryClient()

    applyAppEvent(queryClient, {
      ...event("workflow", 100),
      sequence: 1,
      revision: 3,
      payload: { fields: { state: "running", started_at: "2026-09-23T00:00:00.000Z" } }
    })

    const workflow = readEntity("workflows", 100)
    expect(workflow?.fields.state).toBe("running")
    expect(workflow?.fields.started_at).toBe("2026-09-23T00:00:00.000Z")
    expect(workflow?.revision).toBe(3)
  })

  it("ignores a duplicate event outright, including its entity patch", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, { ...event("run", 5), sequence: 4, revision: 2, payload: { fields: { state: "succeeded" } } })
    invalidate.mockClear()

    applyAppEvent(queryClient, { ...event("run", 5), sequence: 4, revision: 2, payload: { fields: { state: "queued" } } })

    expect(readEntity("runs", 5)?.fields.state).toBe("succeeded")
    expect(invalidate).not.toHaveBeenCalled()
  })

  // Sequences are allocated and then published by whichever process
  // broadcasts, so two processes can publish 11 before 10. A lower sequence
  // that was never seen is a late delivery, not a duplicate: dropping it lost
  // the only event about its resource (formal/SyrusModel/EventSequence.lean).
  it("applies a late, never-seen lower sequence instead of dropping it as a duplicate", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, { ...event("job", 1), sequence: 9 })
    applyAppEvent(queryClient, { ...event("job", 1), sequence: 11 })
    invalidate.mockClear()

    applyAppEvent(queryClient, { ...event("workflow", 7), sequence: 10, revision: 1, payload: { fields: { state: "running" } } })

    expect(readEntity("workflows", 7)?.fields.state).toBe("running")
    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["workflows", "7"] }))
  })

  // A sequence that never arrives carries an unknown resource, so the targeted
  // refresh of the event after the gap cannot cover it. After a short grace
  // period for late delivery (F67), any sequence still missing triggers the
  // same continuity sweep a reconnect does (NY19,
  // formal/SyrusModel/GapRecovery.lean).
  describe("genuinely lost events", () => {
    afterEach(() => {
      vi.useRealTimers()
    })

    // The continuity sweep is the one refetch over every active query that
    // matches a predicate rather than naming a query key.
    function sweeps(refetch: { mock: { calls: unknown[][] } }) {
      return refetch.mock.calls.filter(([filters]: unknown[]) => {
        const value = filters as { type?: string; predicate?: unknown; queryKey?: unknown } | undefined
        return value?.type === "active" && typeof value.predicate === "function" && value.queryKey === undefined
      }).length
    }

    it("sweeps active continuity queries once the grace period passes with a sequence still missing", () => {
      vi.useFakeTimers()
      const queryClient = new QueryClient()
      const refetch = vi.spyOn(queryClient, "refetchQueries")

      applyAppEvent(queryClient, { ...event("job", 1), sequence: 10 })
      applyAppEvent(queryClient, { ...event("job", 1), sequence: 12 })
      vi.advanceTimersByTime(APP_EVENT_GAP_GRACE_MS - 1)
      expect(sweeps(refetch)).toBe(0)

      vi.advanceTimersByTime(1)
      expect(sweeps(refetch)).toBe(1)
    })

    it("does not sweep when the missing sequence arrives late within the grace period", () => {
      vi.useFakeTimers()
      const queryClient = new QueryClient()
      const refetch = vi.spyOn(queryClient, "refetchQueries")

      applyAppEvent(queryClient, { ...event("job", 1), sequence: 10 })
      applyAppEvent(queryClient, { ...event("job", 1), sequence: 12 })
      applyAppEvent(queryClient, { ...event("workflow", 7), sequence: 11 })
      vi.advanceTimersByTime(APP_EVENT_GAP_GRACE_MS * 2)

      expect(sweeps(refetch)).toBe(0)
    })

    it("forgets missing sequences on reconnect, whose own recovery already sweeps", () => {
      vi.useFakeTimers()
      const queryClient = new QueryClient()
      const refetch = vi.spyOn(queryClient, "refetchQueries")

      applyAppEvent(queryClient, { ...event("job", 1), sequence: 10 })
      applyAppEvent(queryClient, { ...event("job", 1), sequence: 12 })
      resetAppEventSequenceTracking(queryClient)
      vi.advanceTimersByTime(APP_EVENT_GAP_GRACE_MS * 2)

      expect(sweeps(refetch)).toBe(0)
    })
  })

  it("still lets the entity store's revision guard reject a late event's older fields", () => {
    const queryClient = new QueryClient()

    applyAppEvent(queryClient, { ...event("run", 5), sequence: 4, revision: 2, payload: { fields: { state: "succeeded" } } })
    applyAppEvent(queryClient, { ...event("run", 5), sequence: 3, revision: 1, payload: { fields: { state: "cancelled" } } })

    expect(readEntity("runs", 5)?.fields.state).toBe("succeeded")
  })

  it("ignores a late sequence a second time once it has been applied", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, { ...event("job", 1), sequence: 9 })
    applyAppEvent(queryClient, { ...event("job", 1), sequence: 11 })
    applyAppEvent(queryClient, { ...event("workflow", 7), sequence: 10 })
    invalidate.mockClear()

    applyAppEvent(queryClient, { ...event("workflow", 7), sequence: 10 })

    expect(invalidate).not.toHaveBeenCalled()
  })

  it("applies an unsequenced event (no sequence field) without disturbing gap tracking", () => {
    const queryClient = new QueryClient()

    applyAppEvent(queryClient, { ...event("job", 1), sequence: 1 })
    applyAppEvent(queryClient, { ...event("epic", 2) }) // no sequence -- e.g. a bypass broadcaster
    applyAppEvent(queryClient, { ...event("job", 1), sequence: 2, revision: 5, payload: { fields: { state: "running" } } })

    expect(readEntity("jobs", 1)?.revision).toBe(5)
  })

  it("does not advance an entity revision from a fields-less resource event", () => {
    const queryClient = new QueryClient()
    upsertEntity({ kind: "jobs", id: 42, fields: { state: "queued" }, revision: 3, source: "job_detail" })

    applyAppEvent(queryClient, { ...event("job", 42), revision: 4 })

    expect(readEntity("jobs", 42)?.revision).toBe(3)
    expect(readEntity("jobs", 42)?.fields.state).toBe("queued")
  })

  it("recovers with one bounded, targeted refresh scoped to the resource a detected gap arrived on", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, { ...event("workflow", 7), sequence: 1 })
    invalidate.mockClear()

    // Sequence jumps from 1 to 5: at least three broadcasts for this user
    // were dropped somewhere in between.
    applyAppEvent(queryClient, { ...event("workflow", 7), sequence: 5 })

    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["dashboard"] }))
    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["workflows"] }))
    expect(invalidate).toHaveBeenCalledWith(expect.objectContaining({ queryKey: ["workflows", "7"] }))
  })

  it("does not treat a merely in-order event as a gap", () => {
    // A routine (non-gap) event already invalidates queryKeysFor's keys on
    // every delivery -- gap detection must not add an extra recovery pass
    // on top of that, so the in-order second call should invalidate no
    // more than the same first call already did.
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, { ...event("workflow", 7), sequence: 1 })
    const routineCallCount = invalidate.mock.calls.length
    invalidate.mockClear()

    applyAppEvent(queryClient, { ...event("workflow", 7), sequence: 2 })

    expect(invalidate).toHaveBeenCalledTimes(routineCallCount)
  })

  it("resumes normal in-order tracking after resetAppEventSequenceTracking (e.g. on reconnect)", () => {
    const queryClient = new QueryClient()
    const invalidate = vi.spyOn(queryClient, "invalidateQueries")

    applyAppEvent(queryClient, { ...event("workflow", 7), sequence: 1 })
    const routineCallCount = invalidate.mock.calls.length
    resetAppEventSequenceTracking(queryClient)
    invalidate.mockClear()

    applyAppEvent(queryClient, { ...event("workflow", 7), sequence: 40 })

    expect(invalidate).toHaveBeenCalledTimes(routineCallCount)
  })

  it("makes a snapshot race deterministic regardless of arrival order", () => {
    // Event arrives first (e.g. while a REST snapshot fetch for the same
    // Job is still in flight): applied immediately, not buffered/lost.
    upsertEntity({ kind: "jobs", id: 42, fields: { state: "running" }, revision: 5, source: "app_event" })
    // The in-flight snapshot resolves after, but is older than what the
    // event already established -- it must not move state backward.
    upsertEntity({ kind: "jobs", id: 42, fields: { state: "queued" }, revision: 3, source: "job_detail" })
    expect(readEntity("jobs", 42)?.fields.state).toBe("running")

    // Reverse order: an older event lands after a newer snapshot already
    // resolved -- the stale event must not overwrite it either.
    upsertEntity({ kind: "jobs", id: 43, fields: { state: "running" }, revision: 5, source: "job_detail" })
    upsertEntity({ kind: "jobs", id: 43, fields: { state: "queued" }, revision: 3, source: "app_event" })
    expect(readEntity("jobs", 43)?.fields.state).toBe("running")
  })

  it("patches active job workflow query payloads from scoped resource events", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["jobs", "42", "detail", ""], jobWorkflowPayload())
    queryClient.setQueryData(["jobs", "42", "workflows", ""], jobWorkflowPayload())

    applyAppEvent(queryClient, {
      ...event("run", 300),
      job_id: 42,
      revision: 8,
      payload: { fields: { state: "succeeded", finished_at: "2026-09-23T00:01:00.000Z" } }
    })

    const detail = queryClient.getQueryData<ReturnType<typeof jobWorkflowPayload>>(["jobs", "42", "detail", ""])
    const workflows = queryClient.getQueryData<ReturnType<typeof jobWorkflowPayload>>(["jobs", "42", "workflows", ""])
    expect(detail?.workflows[0].steps[0].runs[0]).toMatchObject({
      state: "succeeded",
      finished_at: "2026-09-23T00:01:00.000Z",
      entity_revision: 8
    })
    expect(workflows?.workflows[0].steps[0].runs[0]).toMatchObject({
      state: "succeeded",
      finished_at: "2026-09-23T00:01:00.000Z",
      entity_revision: 8
    })
  })

  it("ignores run patches for collapsed workflow summaries and patches expanded workflow detail", () => {
    const queryClient = new QueryClient()
    const collapsed = jobWorkflowPayload()
    delete (collapsed.workflows[0].steps[0] as Partial<(typeof collapsed.workflows)[number]["steps"][number]>).runs
    queryClient.setQueryData(["jobs", "42", "workflows", ""], collapsed)
    queryClient.setQueryData(["jobs", "42", "workflow_detail", "100"], jobWorkflowPayload().workflows[0])

    expect(() =>
      applyAppEvent(queryClient, {
        ...event("run", 300),
        job_id: 42,
        revision: 8,
        payload: { fields: { state: "succeeded", finished_at: "2026-09-23T00:01:00.000Z" } }
      })
    ).not.toThrow()

    const summary = queryClient.getQueryData<ReturnType<typeof jobWorkflowPayload>>(["jobs", "42", "workflows", ""])
    const detail = queryClient.getQueryData<ReturnType<typeof jobWorkflowPayload>["workflows"][number]>(["jobs", "42", "workflow_detail", "100"])
    expect(summary?.workflows[0].steps[0]).not.toHaveProperty("runs")
    expect(detail?.steps[0].runs[0]).toMatchObject({
      state: "succeeded",
      finished_at: "2026-09-23T00:01:00.000Z",
      entity_revision: 8
    })
  })

  it("does not let stale scoped resource events move active job workflow query payloads backward", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["jobs", "42", "detail", ""], jobWorkflowPayload())

    applyAppEvent(queryClient, {
      ...event("run", 300),
      job_id: 42,
      revision: 8,
      payload: { fields: { state: "succeeded", finished_at: "2026-09-23T00:01:00.000Z" } }
    })
    applyAppEvent(queryClient, {
      ...event("run", 300),
      job_id: 42,
      revision: 7,
      payload: { fields: { state: "running", finished_at: null } }
    })

    const detail = queryClient.getQueryData<ReturnType<typeof jobWorkflowPayload>>(["jobs", "42", "detail", ""])
    expect(detail?.workflows[0].steps[0].runs[0]).toMatchObject({
      state: "succeeded",
      finished_at: "2026-09-23T00:01:00.000Z",
      entity_revision: 8
    })
  })

  it("keeps terminal workflow and materialized step status synchronized through live events", () => {
    const queryClient = new QueryClient()
    const payload = jobWorkflowPayload()
    Object.assign(payload.workflows[0].steps[0], { display_status: "running" })
    queryClient.setQueryData(["jobs", "42", "detail", ""], payload)

    applyAppEvent(queryClient, {
      ...event("step", 200),
      job_id: 42,
      revision: 5,
      payload: { fields: { state: "succeeded", finished_at: "2026-09-23T00:01:00.000Z" } }
    })
    applyAppEvent(queryClient, {
      ...event("run", 300),
      job_id: 42,
      revision: 8,
      payload: { fields: { state: "succeeded", finished_at: "2026-09-23T00:01:00.000Z" } }
    })
    applyAppEvent(queryClient, {
      ...event("workflow", 100),
      job_id: 42,
      revision: 6,
      payload: { fields: { state: "succeeded", finished_at: "2026-09-23T00:01:01.000Z" } }
    })

    // Duplicate and stale deliveries must not move the visible projection back.
    applyAppEvent(queryClient, {
      ...event("step", 200),
      job_id: 42,
      revision: 4,
      payload: { fields: { state: "running", finished_at: null } }
    })
    applyAppEvent(queryClient, {
      ...event("run", 300),
      job_id: 42,
      revision: 7,
      payload: { fields: { state: "running", finished_at: null } }
    })

    const detail = queryClient.getQueryData<ReturnType<typeof jobWorkflowPayload>>(["jobs", "42", "detail", ""])
    expect(detail?.workflows[0].state).toBe("succeeded")
    expect(effectiveStepStatus(detail!.workflows[0].steps[0] as never)).toBe("succeeded")
  })

  it("patches nested work-unit workflow payloads from scoped resource events", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["jobs", "42", "detail", ""], {
      ...jobWorkflowPayload(),
      workflows: [],
      work_units: [{ id: 1, workflow: jobWorkflowPayload().workflows[0] }]
    })

    applyAppEvent(queryClient, {
      ...event("step", 200),
      job_id: 42,
      revision: 5,
      payload: { fields: { state: "succeeded", finished_at: "2026-09-23T00:02:00.000Z" } }
    })

    const detail = queryClient.getQueryData<{ work_units: Array<{ workflow: ReturnType<typeof jobWorkflowPayload>["workflows"][number] }> }>([
      "jobs",
      "42",
      "detail",
      ""
    ])
    expect(detail?.work_units[0].workflow.steps[0]).toMatchObject({
      state: "succeeded",
      finished_at: "2026-09-23T00:02:00.000Z",
      entity_revision: 5
    })
  })

  it("folds chat message tail patches into the common entity-store mechanism", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chats", "9", ""], chatPayload([message(1, "user", "old")]))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      sequence: 1,
      payload: {
        action: "replace_tail",
        replace_from_id: 2,
        messages: [{ ...message(2, "assistant", "hi there"), entity_revision: 6 }]
      }
    })

    const stored = readEntity("chat_messages", 2)
    expect(stored?.fields.text).toBe("hi there")
    expect(stored?.revision).toBe(6)
  })

  it("does not let an older duplicate chat-tail delivery move a message backward through the entity store", () => {
    const queryClient = new QueryClient()
    queryClient.setQueryData(["chats", "9", ""], chatPayload([message(1, "user", "old")]))

    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: { action: "replace_tail", replace_from_id: 2, messages: [{ ...message(2, "assistant", "final text"), entity_revision: 6 }] }
    })
    applyAppEvent(queryClient, {
      ...event("chat", 9),
      payload: { action: "replace_tail", replace_from_id: 2, messages: [{ ...message(2, "assistant", "stale replay"), entity_revision: 4 }] }
    })

    expect(readEntity("chat_messages", 2)?.fields.text).toBe("final text")
  })
})

describe("applyAppEvent client-reported amplification metrics", () => {
  function sentClientMetrics(fetchSpy: ReturnType<typeof vi.spyOn>): Array<{ name: string; resource: string; by: number }> {
    flushClientMetricsQueue()
    return fetchSpy.mock.calls.flatMap((call: unknown[]) => {
      const init = call[1] as RequestInit
      return JSON.parse(String(init.body)).client_metrics
    })
  }

  it("reports a real entity-store patch, but not a discarded duplicate/stale one", () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({}))
    const queryClient = new QueryClient()

    applyAppEvent(queryClient, { ...event("run", 5), sequence: 1, revision: 2, payload: { fields: { state: "succeeded" } } })
    // Stale replay of the same revision -- upsertEntity discards it outright.
    applyAppEvent(queryClient, { ...event("run", 5), sequence: 2, revision: 1, payload: { fields: { state: "cancelled" } } })

    expect(sentClientMetrics(fetchSpy)).toEqual([{ name: "entity_patch_applications", resource: "run", visibility_state: "visible", by: 1 }])
  })

  it("reports a revision-gap recovery tagged with the resource the gap arrived on", () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({}))
    const queryClient = new QueryClient()

    applyAppEvent(queryClient, { ...event("workflow", 7), sequence: 1 })
    applyAppEvent(queryClient, { ...event("workflow", 7), sequence: 5 })

    expect(sentClientMetrics(fetchSpy)).toEqual(expect.arrayContaining([{ name: "revision_gap_recoveries", resource: "workflow", by: 1 }]))
  })

  it("reports a hidden-tab suppressed fetch tagged by the invalidated query's resource", () => {
    vi.spyOn(document, "visibilityState", "get").mockReturnValue("hidden")
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({}))
    const queryClient = new QueryClient()

    applyAppEvent(queryClient, event("job", 42))

    expect(sentClientMetrics(fetchSpy)).toEqual(expect.arrayContaining([expect.objectContaining({ name: "hidden_tab_suppressed_fetches", resource: "job" })]))
  })
})

function event(resource: string, id: number | string | null) {
  return {
    type: `${resource}.updated`,
    resource,
    id,
    changed: [],
    occurred_at: "2026-05-30T12:00:00.000Z"
  }
}

function dashboardInvalidationCount(invalidate: { mock: { calls: unknown[][] } }) {
  return invalidate.mock.calls.filter((call) => {
    const args = call[0] as { queryKey?: unknown } | undefined
    return args != null && Array.isArray(args.queryKey) && args.queryKey.length === 1 && args.queryKey[0] === "dashboard"
  }).length
}

function notificationsCache(notifications: Array<ReturnType<typeof notification>>, unreadCount: number) {
  return {
    notifications,
    unread_count: unreadCount,
    pagination: {
      page: 1,
      per_page: 20,
      total: notifications.length,
      total_pages: notifications.length > 0 ? 1 : 0
    }
  }
}

function notification(id: number, readAt: string | null = null) {
  return {
    id,
    kind: "job_failed",
    body: `Notification ${id}`,
    read_at: readAt,
    pr_url: null,
    job_id: null,
    job_title: null,
    created_at: "2026-06-25T12:00:00Z"
  }
}

function chatProposal(id: number, overrides: Record<string, unknown> = {}) {
  return {
    id,
    kind: "syrus_issue",
    kind_label: "Syrus issue",
    state: "proposed",
    state_label: "Proposed",
    title: "Add greeting helper",
    slug: "add-greeting-helper",
    body: "Do it.",
    proposed: true,
    resolved: false,
    epic_bundle: false,
    scoped_repository_slug: "tkadauke/syrus",
    dependencies: [],
    has_dependencies: false,
    target_epic_id: null,
    target_epic_label: null,
    app_update_path: "/api/v1/app/chats/9/proposals/42",
    app_confirm_path: "/api/v1/app/chats/9/proposals/42/confirm",
    app_reject_path: "/api/v1/app/chats/9/proposals/42/reject",
    materialized_label: null,
    materialized_path: null,
    ...overrides
  }
}

function chatJobStatusPendingProposal(id: number, overrides: Record<string, unknown> = {}) {
  return {
    id,
    kind: "job",
    title: "Add greeting helper",
    state: "proposed",
    anchor_message_id: 5,
    dependency_ids: [],
    active_children_count: null,
    created_at: "2026-05-30T12:00:00.000Z",
    ...overrides
  }
}

function chatJobStatusPayload(pendingProposals: Array<ReturnType<typeof chatJobStatusPendingProposal>>) {
  return { pending_proposals: pendingProposals, items: [] }
}

function message(id: number, role: "user" | "assistant" | "tool_use" | "tool_result" | "system", text: string, overrides: Record<string, unknown> = {}) {
  return {
    type: "message" as const,
    id,
    role,
    tool_name: null,
    content: { text },
    text,
    bookmarkable: true,
    ...overrides
  }
}

function jobWorkflowPayload() {
  return {
    job_id: 42,
    workflows: [
      {
        id: 100,
        entity_revision: 1,
        state: "running",
        steps: [
          {
            id: 200,
            entity_revision: 1,
            state: "running",
            finished_at: null,
            runs: [
              {
                id: 300,
                entity_revision: 1,
                state: "running",
                finished_at: null
              }
            ]
          }
        ]
      }
    ],
    workflows_pagination: { page: 1, per_page: 10, total_workflows: 1, total_pages: 1, first_item: 1, last_item: 1, previous_path: null, next_path: null },
    actions: {},
    paths: {}
  }
}

function chatPayload(messages: Array<ReturnType<typeof message>>): ChatPayload {
  return {
    message: null,
    chat: {
      id: 9,
      title: "Chat",
      title_pending: true,
      pinned: false,
      pinned_context: null,
      chat_model: null,
      chat_path: "/chats/9",
      repository: null,
      stop_requested_at: null,
      cumulative_input_tokens: 0,
      cumulative_output_tokens: 0,
      cumulative_cost_usd: 0,
      turn_in_flight: true,
      agent_busy: false,
      turn_retry_state: null
    },
    chat_available: true,
    switching_provider: false,
    has_more_older: false,
    messages,
    bookmarks: [],
    recent_chats: [],
    pending_actions: [],
    agent_questions: [],
    queued_messages: [],
    scratchpad_items: [],
    preview_panels: [],
    workspace_tabs: [],
    documents_in_scope: [],
    whiteboard: { version: 0, elements: [], appState: {}, files: {} },
    coding_mode_enabled: false,
    local_mode_enabled: false,
    local_tunnel_connected: false,
    paths: {
      credentials_path: "/credentials",
      repositories_path: "/repositories",
      app_messages_path: "/api/v1/app/chats/9/messages",
      app_message_path: "/api/v1/app/chats/9/message",
      app_rename_path: "/api/v1/app/chats/9/rename",
      app_clear_path: "/api/v1/app/chats/9/messages",
      app_branch_path: "/api/v1/app/chats/9/branch",
      app_share_path: "/api/v1/app/chats/9/share",
      app_enqueue_message_path: "/api/v1/app/chats/9/queued_messages",
      app_scheduled_messages_path: "/api/v1/app/chats/9/scheduled_messages",
      app_stop_path: "/api/v1/app/chats/9/stop",
      app_daemon_connection_path: "/api/v1/app/chats/9/daemon_connection",
      app_switch_provider_path: "/api/v1/app/chats/9/switch_provider",
      app_bookmarks_path: "/api/v1/app/chats/9/bookmarks",
      app_whiteboard_path: "/api/v1/app/chats/9/whiteboard",
      app_scratchpad_reorder_path: "/api/v1/app/chats/9/scratchpad_items/reorder"
    }
  }
}
