import { render, screen } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { I18nextProvider } from "react-i18next"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it } from "vitest"
import type { DashboardEpicItem } from "../api/dashboard"
import i18n from "../i18n"
import { EpicProgressBar, EpicStatePill } from "./dashboard/components"
import { EpicsTable } from "./dashboard/EpicWorkflowTables"
import type { DashboardSortState } from "./dashboard/helpers"

const originalMatchMedia = Object.getOwnPropertyDescriptor(window, "matchMedia")

function epicItem(overrides: Partial<DashboardEpicItem> = {}): DashboardEpicItem {
  return {
    type: "epic",
    id: 1,
    number: 1,
    display_number: "EPIC-1",
    title: "Test Epic",
    description: "",
    state: "in_progress",
    landing: false,
    stuck: false,
    all_jobs_closed: false,
    owned_by_current_user: false,
    claimable: false,
    owner_badge: null,
    claimed_at: null,
    auto_approve_mode: "off",
    owner_user_id: null,
    owner_status: "unclaimed",
    jobs_count: 4,
    landed_jobs_count: 1,
    job_state_counts: {},
    execution_blocked_on: [],
    max_commits_behind_base: null,
    created_at: null,
    updated_at: null,
    done_at: null,
    archived_at: null,
    repository: {
      id: 1,
      slug: "owner/repo",
      repository_path: "/repositories/1",
      multiple_members: false
    },
    paths: {
      epic_path: "/epics/1",
      edit_epic_path: "/epics/1/edit",
      app_state_path: "/api/v1/app/epics/1/state",
      app_claim_path: "/api/v1/app/epics/1/claim",
      app_unclaim_path: "/api/v1/app/epics/1/unclaim"
    },
    ...overrides
  }
}

describe("EpicProgressBar", () => {
  it("renders nothing when the epic is not in_progress", () => {
    const { container } = render(<EpicProgressBar epic={epicItem({ state: "open", jobs_count: 4 })} />)
    expect(container).toBeEmptyDOMElement()
  })

  it("renders nothing when there are no jobs", () => {
    const { container } = render(<EpicProgressBar epic={epicItem({ jobs_count: 0 })} />)
    expect(container).toBeEmptyDOMElement()
  })

  it("exposes each stage and the unreported remainder with proportional widths", () => {
    render(<EpicProgressBar epic={epicItem({ jobs_count: 8, job_state_counts: { merged: 2, approved: 1, implemented: 1, closed: 1, failed: 1 } })} />)
    const summary = screen.getByLabelText("Merged · 2 of 8, Approved · 1 of 8, Awaiting review · 1 of 8, Closed · 1 of 8, Failed · 1 of 8, Pending · 2 of 8")
    const segments = Array.from(summary.querySelectorAll<HTMLElement>("[style]"), (segment) => segment.style.width).filter(Boolean)
    expect(segments).toEqual(["25%", "12.5%", "12.5%", "12.5%", "12.5%", "25%"])
  })

  it("renders one colored segment per non-zero state", () => {
    const counts = { approved: 1, implemented: 3, queued: 0 }
    const total = 4
    render(<EpicProgressBar epic={epicItem({ jobs_count: total, job_state_counts: counts })} />)
    const bar = screen.getByLabelText("Approved · 1 of 4, Awaiting review · 3 of 4")
    const widths = Array.from(bar.querySelectorAll<HTMLElement>("[style]"), (segment) => segment.style.width).filter(Boolean)
    const expected = Object.values(counts)
      .filter((count) => count > 0)
      .map((count) => `${(count / total) * 100}%`)
    expect(widths.sort()).toEqual(expected.sort())
  })
})

describe("EpicsTable apparent landing status", () => {
  it("uses the shared landing translation even under the dashboard namespace", () => {
    render(
      <I18nextProvider i18n={i18n} defaultNS="dashboard">
        <EpicStatePill epic={epicItem({ landing: true })} />
      </I18nextProvider>
    )
    expect(screen.getByText(i18n.t("common:work_status.landing"))).toBeInTheDocument()
  })

  afterEach(() => {
    if (originalMatchMedia) {
      Object.defineProperty(window, "matchMedia", originalMatchMedia)
    } else {
      Reflect.deleteProperty(window, "matchMedia")
    }
  })

  it("shows the epic's own in_progress state when no child Job is landing", () => {
    stubDesktopMatchMedia()
    renderEpicsTable(epicItem({ landing: false }))
    expect(screen.getByText("In progress").closest("[data-work-tone]")).toHaveClass("bg-info-surface")
    expect(screen.queryByText("Landing")).not.toBeInTheDocument()
  })

  it.each([true, false])("shows derived landing and all active counts on desktop=%s", (desktop) => {
    stubDesktopMatchMedia(desktop)
    renderEpicsTable(epicItem({ landing: true, job_state_counts: { landing: 1, running: 1, closed: 1, cancelled: 1 } }))
    expect(screen.getByLabelText("Landing · 1 of 4, Running · 1 of 4, Closed · 1 of 4, Cancelled · 1 of 4")).toBeInTheDocument()
    expect(screen.getByText("Landing").closest("[data-work-tone]")).toHaveClass("bg-info-surface")
    expect(screen.queryByText("In progress")).not.toBeInTheDocument()
  })
})

describe("EpicsTable progress placement", () => {
  afterEach(() => {
    if (originalMatchMedia) {
      Object.defineProperty(window, "matchMedia", originalMatchMedia)
    } else {
      Reflect.deleteProperty(window, "matchMedia")
    }
  })

  it("places the mobile progress bar after the epic content", () => {
    Object.defineProperty(window, "matchMedia", {
      configurable: true,
      value: () => ({
        matches: false,
        addEventListener: () => undefined,
        removeEventListener: () => undefined
      })
    })

    renderEpicsTable()

    const title = screen.getByRole("link", { name: "EPIC-1 Test Epic" })
    const progress = screen.getByLabelText("Awaiting review · 1 of 4, Pending · 3 of 4")
    expect(title.compareDocumentPosition(progress) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    expect(progress.closest(".col-span-2")).toBeInTheDocument()
  })

  it("places the desktop state-cell progress bar after the badges", () => {
    Object.defineProperty(window, "matchMedia", {
      configurable: true,
      value: () => ({
        matches: true,
        addEventListener: () => undefined,
        removeEventListener: () => undefined
      })
    })

    renderEpicsTable()

    const badge = screen.getByText("9 commits behind")
    const progress = screen.getByLabelText("Awaiting review · 1 of 4, Pending · 3 of 4")
    expect(badge.compareDocumentPosition(progress) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    expect(progress.closest(".w-full")).toBeInTheDocument()
  })
})

function renderEpicsTable(item: DashboardEpicItem = epicItem({ max_commits_behind_base: 9, job_state_counts: { implemented: 1 } })) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter>
        <EpicsTable columns={["checkbox", "state", "epic"]} items={[item]} prefix="" sortState={sortState()} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function stubDesktopMatchMedia(matches = true) {
  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    value: () => ({
      matches,
      addEventListener: () => undefined,
      removeEventListener: () => undefined
    })
  })
}

function sortState(): DashboardSortState {
  return {
    column: "updated_at",
    direction: "desc",
    onSort: () => undefined,
    pending: false,
    sortableColumns: []
  }
}
