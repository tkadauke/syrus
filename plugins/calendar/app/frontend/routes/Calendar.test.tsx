import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import CalendarRoute from "./Calendar"

describe("CalendarRoute", () => {
  afterEach(() => vi.restoreAllMocks())

  it("switches views and applies shared FilterBar category filters", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        events: [
          {
            source_id: "calendar:chat_wakeups",
            id: "one",
            kind: "chat_wakeup",
            title: "Release reminder",
            starts_at: new Date().toISOString(),
            destination_path: "/chats/1",
            state: "pending",
            metadata: {}
          },
          {
            source_id: "calendar:solid_queue",
            id: "two",
            kind: "recurring_maintenance",
            title: "Cleanup",
            starts_at: new Date().toISOString(),
            destination_path: "/admin/queues",
            state: "planned",
            cadence: { label: "every 5 minutes", band: true },
            actual_started_at: "2026-11-02T10:00:00Z",
            actual_finished_at: "2026-11-02T10:00:12Z",
            metadata: { duration_seconds: 12 }
          }
        ],
        failures: [{ source: "calendar:broken", code: "provider_failed" }]
      })
    )
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const filter = btoa(JSON.stringify({ and: [{ field: "category", op: "is", value: "chat_wakeup" }] }))
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={[`/calendar?q=${filter}`]}>
          <CalendarRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByText("Release reminder")).toBeInTheDocument()
    expect(screen.queryByText("Cleanup")).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Agenda" }))
    expect(screen.getByRole("button", { name: "Agenda" })).toHaveAttribute("aria-pressed", "true")
    expect(screen.getByText("Some event sources are temporarily unavailable.")).toBeInTheDocument()
  })

  it("summarizes cadence bands in one compact row and keeps details in a bounded dialog", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        events: [
          {
            source_id: "calendar:solid_queue",
            id: "band",
            kind: "recurring_maintenance",
            title: "Queue cleanup",
            starts_at: "2026-11-02T00:00:00Z",
            ends_at: "2026-11-09T00:00:00Z",
            destination_path: "/admin/queues",
            state: "healthy",
            cadence: { label: "every 5 minutes", band: true },
            actual_started_at: "2026-11-02T10:00:00Z",
            actual_finished_at: "2026-11-02T10:00:12Z",
            metadata: { duration_seconds: 12 }
          }
        ],
        failures: []
      })
    )
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/calendar"]}>
          <CalendarRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    const summary = await screen.findByRole("button", { name: /1 system cadence/ })
    const cadenceBands = screen.getByLabelText("High-frequency cadence bands")
    expect(cadenceBands).toContainElement(summary)
    expect(summary).toHaveClass("flex", "min-w-0")
    expect(screen.queryByRole("button", { name: "Queue cleanup" })).not.toBeInTheDocument()
    expect(screen.getByTestId("week-time-grid")).toBeInTheDocument()
    fireEvent.click(summary)

    const details = screen.getByRole("button", { name: "Queue cleanup" })
    expect(details).toHaveAttribute("aria-expanded", "false")
    fireEvent.click(details)
    expect(details).toHaveAttribute("aria-expanded", "true")
    expect(screen.getByText("Duration: 12.0 seconds")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Open owning feature" })).toHaveAttribute("href", "/admin/queues")
    expect(screen.getByText(/Times shown in/)).toBeInTheDocument()
  })

  it.each([
    [393, 852, "mobile"],
    [1440, 900, "desktop"]
  ])("keeps calendar content ahead of cadence details at a %sx%s %s viewport", async (width, height) => {
    Object.defineProperties(window, {
      innerWidth: { configurable: true, value: width },
      innerHeight: { configurable: true, value: height }
    })
    const startsAt = new Date()
    startsAt.setHours(12, 0, 0, 0)
    const bands = Array.from({ length: 24 }, (_, index) => ({
      source_id: "calendar:solid_queue",
      id: `band-${index}`,
      kind: "recurring_maintenance",
      title: `System poller ${index}`,
      starts_at: startsAt.toISOString(),
      destination_path: "/admin/queues",
      state: "healthy",
      cadence: { label: "every minute", band: true },
      metadata: {}
    }))
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        events: [
          ...bands,
          {
            source_id: "calendar:test",
            id: "meaningful-event",
            kind: "test",
            title: "Meaningful calendar event",
            starts_at: startsAt.toISOString(),
            destination_path: "/test",
            state: "planned",
            metadata: {}
          }
        ],
        failures: []
      })
    )
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/calendar"]}>
          <CalendarRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    const summary = await screen.findByRole("button", { name: /24 system cadences/ })
    const grid = screen.getByTestId("week-time-grid")
    expect(summary).toHaveClass("flex", "w-full", "min-w-0")
    expect(grid.compareDocumentPosition(summary) & Node.DOCUMENT_POSITION_PRECEDING).toBeTruthy()
    expect(screen.queryByRole("button", { name: "System poller 23" })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Meaningful calendar event" })).toBeInTheDocument()
  })

  it("paginates dense occurrence sets so the accessibility tree stays bounded", async () => {
    const startsAt = new Date()
    startsAt.setHours(12, 0, 0, 0)
    const events = Array.from({ length: 1_001 }, (_, index) => ({
      source_id: "calendar:test",
      id: `event-${index}`,
      kind: "test",
      title: `Occurrence ${index}`,
      starts_at: startsAt.toISOString(),
      destination_path: "/test",
      state: "planned",
      metadata: {}
    }))
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ events, failures: [] }))
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/calendar"]}>
          <CalendarRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByText("Showing 1–200 of 1001 events")).toBeInTheDocument()
    expect(document.querySelectorAll("[data-calendar-event]")).toHaveLength(200)
    expect(screen.queryByRole("button", { name: "Occurrence 200" })).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Next events" }))
    expect(screen.getByText("Showing 201–400 of 1001 events")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Occurrence 200" })).toBeInTheDocument()
    expect(document.querySelectorAll("[data-calendar-event]")).toHaveLength(200)
  })

  it("links a scheduled execution to both its Job and owning task", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        events: [
          {
            source_id: "scheduled_tasks:tasks",
            id: "task-1-slot",
            kind: "scheduled_task",
            title: "Repository sweep",
            starts_at: new Date().toISOString(),
            destination_path: "/jobs/7",
            state: "fired",
            metadata: { scheduled_task_path: "/scheduled_tasks/1", job_id: 7 }
          }
        ],
        failures: []
      })
    )
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/calendar"]}>
          <CalendarRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    fireEvent.click(await screen.findByRole("button", { name: "Repository sweep" }))
    expect(screen.getByRole("link", { name: "Open owning feature" })).toHaveAttribute("href", "/jobs/7")
    expect(screen.getByRole("link", { name: "Open scheduled task" })).toHaveAttribute("href", "/scheduled_tasks/1")
  })

  it("renders coworker identity, operational policy, and drill-through destinations", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        events: [
          {
            source_id: "coworkers:scheduled_work",
            id: "coworker-task-1-slot",
            kind: "coworker_scheduled_task",
            title: "Morning briefing",
            starts_at: new Date().toISOString(),
            destination_path: "/jobs/7",
            state: "delayed",
            metadata: {
              coworker_name: "Maya",
              coworker_handle: "maya",
              coworker_path: "/coworkers/2",
              coworker_avatar_url: null,
              coworker_accent_hex: "#b6492e",
              main_chat_path: "/chats/12",
              scheduled_task_path: "/coworkers/2?tab=schedules",
              after_run: "wake",
              system_key: "journaling",
              delayed_reason: "coworker_turn_in_flight"
            }
          }
        ],
        failures: []
      })
    )
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/calendar"]}>
          <CalendarRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    fireEvent.click(await screen.findByRole("button", { name: "Morning briefing" }))
    expect(screen.getByText("Maya @maya")).toBeInTheDocument()
    expect(screen.getByText("After run: wake")).toBeInTheDocument()
    expect(screen.getByText("System schedule: journaling")).toBeInTheDocument()
    expect(screen.getByText("Delayed: main chat turn in progress")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Open scheduled task" })).toHaveAttribute("href", "/coworkers/2?tab=schedules")
    expect(screen.getByRole("link", { name: "Open main chat" })).toHaveAttribute("href", "/chats/12")
    expect(screen.getByRole("link", { name: "Open coworker" })).toHaveAttribute("href", "/coworkers/2")
  })

  it("keeps the week spatial and places separated and overlapping events on the hour grid", async () => {
    const today = new Date()
    today.setHours(0, 0, 0, 0)
    today.setDate(today.getDate() - ((today.getDay() + 6) % 7))
    const at = (hours: number, minutes = 0) => {
      const value = new Date(today)
      value.setHours(hours, minutes)
      return value.toISOString()
    }
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        events: [
          {
            source_id: "calendar:test",
            id: "early",
            kind: "test",
            title: "Early",
            starts_at: at(2),
            ends_at: at(3),
            destination_path: "/test",
            state: "planned",
            metadata: {}
          },
          {
            source_id: "calendar:test",
            id: "noon",
            kind: "test",
            title: "Noon",
            starts_at: at(12),
            ends_at: at(13),
            destination_path: "/test",
            state: "planned",
            metadata: {}
          },
          {
            source_id: "calendar:test",
            id: "overlap",
            kind: "test",
            title: "Overlap",
            starts_at: at(12, 30),
            ends_at: at(13, 30),
            destination_path: "/test",
            state: "planned",
            metadata: {}
          },
          {
            source_id: "calendar:test",
            id: "short",
            kind: "test",
            title: "Short event",
            starts_at: at(15),
            actual_started_at: at(15),
            actual_finished_at: at(15, 5),
            destination_path: "/test/short",
            state: "succeeded",
            metadata: { duration_seconds: 300 }
          },
          { source_id: "calendar:test", id: "late", kind: "test", title: "Late", starts_at: at(20), destination_path: "/test", state: "planned", metadata: {} }
        ],
        failures: []
      })
    )
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/calendar"]}>
          <CalendarRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    await screen.findByText("Early")
    const grid = screen.getByTestId("week-time-grid")
    expect(grid).toHaveClass("overflow-auto")
    expect(grid.firstElementChild).toHaveClass("min-w-[76rem]")
    expect(grid.querySelector<HTMLElement>('[data-calendar-event="early"]')?.style.top).toBe("96px")
    expect(grid.querySelector<HTMLElement>('[data-calendar-event="late"]')?.style.top).toBe("960px")
    expect(grid.querySelector<HTMLElement>('[data-calendar-event="noon"]')?.style.width).toBe("50%")
    expect(grid.querySelector<HTMLElement>('[data-calendar-event="overlap"]')?.style.left).toBe("50%")
    expect(grid.querySelectorAll("[data-calendar-day]")).toHaveLength(7)

    const shortMarker = grid.querySelector<HTMLElement>('[data-calendar-event="short"]')
    expect(shortMarker?.style.height).toBe("12px")
    const shortButton = within(shortMarker!).getByRole("button", { name: "Short event" })
    expect(shortButton).toHaveClass("h-full", "px-0.5")
    expect(shortButton).toHaveAttribute("title", expect.stringContaining("Short event"))

    fireEvent.click(shortButton)
    const dialog = screen.getByRole("dialog", { name: "Short event" })
    expect(within(dialog).getByText("Displayed duration: 5 minutes (actual elapsed time)")).toBeInTheDocument()
    expect(within(dialog).getByRole("link", { name: "Open owning feature" })).toHaveAttribute("href", "/test/short")
    fireEvent.click(within(dialog).getByRole("button", { name: "Close details" }))
    expect(screen.queryByRole("dialog", { name: "Short event" })).not.toBeInTheDocument()
  })
})
