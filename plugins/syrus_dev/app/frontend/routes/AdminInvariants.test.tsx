import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { render, screen, within } from "@testing-library/react"
import type { ReactNode } from "react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import type { AdminInvariantsPayload, InvariantViolationRow } from "../api/adminInvariants"
import { AdminInvariants, subjectLabel, subjectPath } from "./AdminInvariants"

describe("AdminInvariants", () => {
  afterEach(() => vi.restoreAllMocks())

  it("labels an old windowed sighting historical and repaired, and a recent one happening now", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        payload({
          open: [
            violation({ id: 1, title: "Proved-unreachable state seen", sighting: sighting("historical", "repaired") }),
            violation({ id: 2, title: "Fresh proved-unreachable state", sighting: sighting("happening_now", "unknown") })
          ]
        })
      )
    )

    renderRoute(<AdminInvariants />)

    expect(await screen.findByRole("heading", { name: "Invariant violations" })).toBeInTheDocument()
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/admin/invariant_violations", expect.anything())
    expect(await screen.findByText("2 open: 1 current, 1 historical.")).toBeInTheDocument()

    const historical = screen.getByRole("article", { name: "Proved-unreachable state seen" })
    expect(within(historical).getAllByText("Historical").length).toBeGreaterThan(0)
    expect(historical.querySelector("[data-sighting='historical']")).toHaveTextContent("repaired")
    expect(historical.querySelector("[data-sighting='historical']")).toHaveTextContent("24h window")

    const live = screen.getByRole("article", { name: "Fresh proved-unreachable state" })
    expect(live.querySelector("[data-sighting='happening_now']")).not.toBeNull()

    // Happening-now violations are listed before historical ones.
    const articles = screen.getAllByRole("article")
    expect(articles[0]).toBe(live)
  })

  it("shows sample reconciler events with job, workflow, and work unit links", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload({ open: [violation({ sighting: sighting("historical", "repaired") })] })))

    renderRoute(<AdminInvariants />)

    const events = await screen.findByRole("table", { name: "Sample reconciler events" })
    expect(within(events).getByRole("link", { name: "42" })).toHaveAttribute("href", "/jobs/42")
    expect(within(events).getByRole("link", { name: "7" })).toHaveAttribute("href", "/jobs/42?tab=workflows#workflow-7")
    expect(within(events).getByRole("link", { name: "9" })).toHaveAttribute("href", "/admin/work_units?job_id=42")
    expect(within(events).getByText("WorkUnit 9 revived after cancellation")).toBeInTheDocument()
  })

  it("labels state invariants as current state and lists recently resolved violations", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        payload({
          open: [
            violation({
              id: 3,
              invariant: "retry_storms",
              title: "Retry storm",
              subject_type: "Job",
              subject_id: 5,
              window_seconds: null,
              sighting: null,
              sample_events: []
            })
          ],
          resolved: [
            violation({ id: 4, invariant: "slot_holders", title: "Leaked slot", subject_type: "Epic", subject_id: 11, resolved_at: "2026-12-27T10:00:00Z" })
          ]
        })
      )
    )

    renderRoute(<AdminInvariants />)

    const open = await screen.findByRole("article", { name: "Retry storm" })
    expect(within(open).getByText("Current state")).toBeInTheDocument()
    expect(within(open).getByRole("link", { name: "Job 5" })).toHaveAttribute("href", "/jobs/5")

    const resolved = screen.getByRole("table", { name: "Recently resolved" })
    expect(within(resolved).getByText("Leaked slot")).toBeInTheDocument()
    expect(within(resolved).getByRole("link", { name: "Epic 11" })).toHaveAttribute("href", "/epics/11")
  })

  it("says so when nothing is open", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload({})))

    renderRoute(<AdminInvariants />)

    expect(await screen.findByText("No invariant violations are open.")).toBeInTheDocument()
    expect(screen.getByText("Nothing was resolved recently.")).toBeInTheDocument()
  })
})

describe("subjectLabel", () => {
  it("names a formal coverage item by the item id in its details, not the integer subject id", () => {
    expect(subjectLabel({ subject_type: "FormalCoverageItem", subject_id: 0, details: { item_id: "active-unit-without-workflow" } })).toBe(
      "FormalCoverageItem active-unit-without-workflow"
    )
    expect(subjectLabel({ subject_type: "Job", subject_id: 5, details: {} })).toBe("Job 5")
  })
})

describe("subjectPath", () => {
  it("links workflows and work units through their job and leaves unknown subjects unlinked", () => {
    expect(subjectPath({ subject_type: "Workflow", subject_id: 7, affected_ids: { job_ids: [42] } })).toBe("/jobs/42?tab=workflows#workflow-7")
    expect(subjectPath({ subject_type: "Workflow", subject_id: 7, affected_ids: {} })).toBeNull()
    expect(subjectPath({ subject_type: "WorkUnit", subject_id: 9, affected_ids: {} })).toBe("/admin/work_units")
    expect(subjectPath({ subject_type: "FormalCoverageItem", subject_id: "work_unit_revival", affected_ids: {} })).toBeNull()
  })
})

function renderRoute(children: ReactNode) {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={["/admin/invariants"]}>{children}</MemoryRouter>
    </QueryClientProvider>
  )
}

function payload(overrides: Partial<AdminInvariantsPayload>): AdminInvariantsPayload {
  return {
    generated_at: "2026-12-27T15:00:00Z",
    live_sighting_seconds: 1800,
    invariants: [{ key: "proved_unreachable", title: "Proved-unreachable state seen", window_seconds: 86400 }],
    open: [],
    resolved: [],
    ...overrides
  }
}

function sighting(freshness: "historical" | "happening_now", repair: "repaired" | "unknown"): InvariantViolationRow["sighting"] {
  return {
    freshness,
    last_seen_at: freshness === "historical" ? "2026-12-26T23:55:00Z" : "2026-12-27T14:55:00Z",
    age_seconds: freshness === "historical" ? 54000 : 300,
    count: 24,
    clears_at: "2026-12-27T23:55:00Z",
    repair
  }
}

function violation(overrides: Partial<InvariantViolationRow>): InvariantViolationRow {
  return {
    id: 1,
    invariant: "proved_unreachable",
    title: "Proved-unreachable state seen",
    fingerprint: "proved_unreachable:FormalCoverageItem:work_unit_revival:cancelled_work_unit_revived",
    severity: "critical",
    subject_type: "FormalCoverageItem",
    subject_id: "work_unit_revival",
    message: "cancelled_work_unit_revived was seen 24 times",
    since: "2026-12-26T23:55:00Z",
    first_detected_at: "2026-12-26T23:45:00Z",
    last_detected_at: "2026-12-27T14:45:00Z",
    resolved_at: null,
    detection_count: 60,
    affected_ids: {},
    details: { issue_kind: "cancelled_work_unit_revived", sample_event_ids: [100] },
    window_seconds: 86400,
    sighting: null,
    sample_events: [
      {
        id: 100,
        occurred_at: "2026-12-26T23:55:00Z",
        event_type: "repair_executed",
        severity: "info",
        source: "reconciler",
        issue_kind: "cancelled_work_unit_revived",
        repair_action: "cancel_work_unit",
        repair_status: "succeeded",
        message: "WorkUnit 9 revived after cancellation",
        job_id: 42,
        workflow_id: 7,
        step_id: null,
        run_id: null,
        work_unit_ids: [9],
        affected_ids: {}
      }
    ],
    ...overrides
  }
}
