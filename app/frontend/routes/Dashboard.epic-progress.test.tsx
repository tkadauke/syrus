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

  it("renders a progress bar for an in_progress epic with jobs", () => {
    render(<EpicProgressBar epic={epicItem({ jobs_count: 4, job_state_counts: { approved: 1, implemented: 1 } })} />)
    expect(screen.getByRole("progressbar")).toBeInTheDocument()
  })

  it("shows a title tooltip with counts for non-zero states", () => {
    render(<EpicProgressBar epic={epicItem({ jobs_count: 4, job_state_counts: { approved: 2, implemented: 1 } })} />)
    const bar = screen.getByRole("progressbar")
    expect(bar.title).toContain("2 Approved")
    expect(bar.title).toContain("1 Implemented")
    expect(bar.title).not.toContain("Blocked by epic")
  })

  it("renders one colored segment per non-zero state", () => {
    const counts = { approved: 1, implemented: 2, queued: 0 }
    const total = 4
    render(<EpicProgressBar epic={epicItem({ jobs_count: total, job_state_counts: counts })} />)
    const bar = screen.getByRole("progressbar")
    const widths = Array.from(bar.querySelectorAll<HTMLElement>("[style]"), (segment) => segment.style.width).filter(Boolean)
    const expected = Object.values(counts)
      .filter((count) => count > 0)
      .map((count) => `${(count / total) * 100}%`)
    expect(widths.sort()).toEqual(expected.sort())
  })

  it("sets segment widths proportional to jobs_count", () => {
    render(<EpicProgressBar epic={epicItem({ jobs_count: 4, job_state_counts: { implemented: 2 } })} />)
    const bar = screen.getByRole("progressbar")
    expect(bar.querySelector("[style]")).toHaveStyle({ width: "50%" })
  })
})

describe("EpicsTable apparent landing status", () => {
  it("uses the shared landing translation even under the dashboard namespace", () => {
    render(
      <I18nextProvider i18n={i18n} defaultNS="dashboard">
        <EpicStatePill epic={epicItem({ landing: true })} />
      </I18nextProvider>
    )
    expect(screen.getByText("landing")).toBeInTheDocument()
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
    expect(screen.getByText("in progress")).toHaveClass("bg-gray-100")
    expect(screen.queryByText("landing")).not.toBeInTheDocument()
  })

  it("shows landing as the apparent status when a child Job is landing", () => {
    stubDesktopMatchMedia()
    renderEpicsTable(epicItem({ landing: true }))
    expect(screen.getByText("landing").closest("[data-status-pill]")).toHaveClass("bg-info-surface")
    expect(screen.queryByText("in progress")).not.toBeInTheDocument()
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
    const progress = screen.getByRole("progressbar")
    expect(title.compareDocumentPosition(progress) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    expect(progress.parentElement).toHaveClass("col-span-2")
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
    const progress = screen.getByRole("progressbar")
    expect(badge.compareDocumentPosition(progress) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    expect(progress).toHaveClass("w-full")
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

function stubDesktopMatchMedia() {
  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    value: () => ({
      matches: true,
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
