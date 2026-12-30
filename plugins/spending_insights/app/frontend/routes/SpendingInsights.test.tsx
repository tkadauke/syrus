import { jsonResponse } from "@app/testSupport"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { I18nextProvider } from "react-i18next"
import { afterEach, describe, expect, it, vi } from "vitest"
import { MemoryRouter } from "react-router-dom"
import i18n from "@app/i18n"
import { SpendingInsightsRoute } from "./SpendingInsights"

function basePayload(overrides: Record<string, unknown> = {}) {
  return {
    scope: { admin: true, user_id: 1, label: "All users" },
    filters: {
      start_date: "2026-04-29",
      end_date: "2026-07-28",
      default_window_days: 90,
      agent_provider: null,
      agent_providers: []
    },
    filter: { and: [{ field: "created_at", op: "between", value: ["2026-04-29", "2026-07-28"] }] },
    controls: {
      filter_schema: [
        {
          field: "created_at",
          label: "Datetime",
          bucket: "date",
          operators: ["before", "after", "between", "within_last", "more_than_ago"],
          values: [],
          date_precision: "date"
        },
        {
          field: "repository_id",
          label: "Repository",
          bucket: "fk",
          operators: ["is", "is_not", "is_one_of", "is_none_of", "is_set", "is_unset"],
          typeahead: true
        },
        {
          field: "user_id",
          label: "User",
          bucket: "fk",
          operators: ["is", "is_not", "is_one_of", "is_none_of", "is_set", "is_unset"],
          typeahead: true
        }
      ]
    },
    totals: {
      week_usd: 0,
      month_usd: 0,
      lifetime_usd: 0,
      workflow_lifetime_usd: 0,
      chat_lifetime_usd: 0,
      average_job_30d_usd: 0,
      average_merged_pr_30d_usd: 0
    },
    breakdowns: { epics: [], users: [], repositories: [], trigger_kinds: [] },
    top_runs: [],
    trend: [],
    ...overrides
  }
}

function renderSpending(payload = basePayload()) {
  vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <I18nextProvider i18n={i18n}>
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/insights/spending"]}>
          <SpendingInsightsRoute />
        </MemoryRouter>
      </QueryClientProvider>
    </I18nextProvider>
  )
}

describe("SpendingInsights scope label translation", () => {
  afterEach(async () => {
    await i18n.changeLanguage("en")
  })

  it("shows 'All users' in English for admins", async () => {
    renderSpending()
    expect(await screen.findByText(/All users/)).toBeInTheDocument()
  })

  it("renders the shared FilterBar with the default datetime range", async () => {
    renderSpending()

    expect(await screen.findByRole("button", { name: /Datetime between 2026-04-29 - 2026-07-28/ })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: /Add filter/ })).toBeInTheDocument()
  })

  it("shows 'Alle Benutzer' in German for admins", async () => {
    await i18n.changeLanguage("de")
    renderSpending()
    expect(await screen.findByText(/Alle Benutzer/)).toBeInTheDocument()
  })

  it("shows Latin translation for admins", async () => {
    await i18n.changeLanguage("la")
    renderSpending()
    expect(await screen.findByText(/Omnes utentes/)).toBeInTheDocument()
  })

  it("shows the backend-provided display name for non-admins", async () => {
    renderSpending(basePayload({ scope: { admin: false, user_id: 2, label: "jane@example.com" } }))
    expect(await screen.findByText(/jane@example\.com/)).toBeInTheDocument()
  })

  it("constrains long breakdown labels to the entity column", async () => {
    renderSpending(
      basePayload({
        breakdowns: {
          epics: [
            {
              id: 181,
              label: "Improved bug reports: routing, context, attachments, and transcript",
              path: "/epics/181",
              jobs_count: 3,
              total_usd: 42.12,
              average_job_usd: 14.04,
              display_number: "EPIC-181"
            }
          ],
          users: [],
          repositories: [],
          trigger_kinds: []
        }
      })
    )

    const epicLink = await screen.findByRole("link", { name: "EPIC-181 / Improved bug reports: routing, context, attachments, and transcript" })
    expect(epicLink).toHaveClass("block", "truncate")
    expect(epicLink).toHaveAttribute("title", "EPIC-181 / Improved bug reports: routing, context, attachments, and transcript")
    const table = within(screen.getByRole("region", { name: "By Epic" })).getByRole("table")
    expect(table).toHaveClass("table-fixed")
    expect(table.parentElement).toHaveAttribute("data-data-table-overflow-wrapper", "true")
  })

  it("renders aggregate tables with shared sortable and configurable table controls", async () => {
    renderSpending(
      basePayload({
        breakdowns: {
          epics: [
            { id: 1, label: "Weekly work", path: "/epics/1", jobs_count: 1, total_usd: 10, average_job_usd: 10, display_number: "EPIC-1" },
            { id: 2, label: "Daily work", path: "/epics/2", jobs_count: 2, total_usd: 20, average_job_usd: 10, display_number: "EPIC-2" }
          ],
          users: [],
          repositories: [],
          trigger_kinds: []
        }
      })
    )

    const byEpicPanel = await screen.findByRole("region", { name: "By Epic" })
    expect(within(byEpicPanel).getByRole("button", { name: "Columns" })).toBeInTheDocument()

    let rows = within(byEpicPanel).getAllByRole("row")
    expect(rows[1]).toHaveTextContent("EPIC-2 / Daily work")
    expect(rows[2]).toHaveTextContent("EPIC-1 / Weekly work")

    fireEvent.click(within(byEpicPanel).getByRole("button", { name: "Epic" }))

    await waitFor(() => {
      rows = within(byEpicPanel).getAllByRole("row")
      expect(rows[1]).toHaveTextContent("EPIC-1 / Weekly work")
      expect(rows[2]).toHaveTextContent("EPIC-2 / Daily work")
    })

    fireEvent.click(within(byEpicPanel).getByRole("button", { name: "Columns" }))
    expect(within(byEpicPanel).getByLabelText("Jobs")).toBeChecked()
    expect(within(byEpicPanel).getByRole("button", { name: "Move Jobs down" })).toBeInTheDocument()
  })

  it("formats spending amounts to cents", async () => {
    renderSpending(
      basePayload({
        totals: {
          week_usd: 0,
          month_usd: 7448.8414,
          lifetime_usd: 11200.4337,
          workflow_lifetime_usd: 10198.6794,
          chat_lifetime_usd: 1001.7542,
          average_job_30d_usd: 10.8268,
          average_merged_pr_30d_usd: 12.6657
        },
        breakdowns: {
          epics: [
            {
              id: 268,
              label: "Delivery Tracks",
              path: "/epics/268",
              jobs_count: 13,
              total_usd: 304.2014,
              average_job_usd: 23.4001,
              display_number: "EPIC-38"
            }
          ],
          users: [
            {
              id: 2,
              label: "operator@example.com",
              path: "/profiles/2",
              jobs_count: 1204,
              total_usd: 10034.0974,
              average_job_usd: 8.3339,
              last_30_days_usd: 7442.3273
            }
          ],
          repositories: [],
          trigger_kinds: [
            {
              trigger_kind: "initial",
              jobs_count: 3,
              runs_count: 4,
              total_usd: 99.999,
              average_usd: 24.994
            }
          ]
        },
        top_runs: [
          {
            id: 111,
            cost_usd: 3.4567,
            trigger_kind: "initial",
            agent_provider: "codex",
            created_at: "2026-07-28T12:00:00Z",
            job: { id: 3977, title: "Spending precision", path: "/jobs/3977" },
            repository: { id: 1, slug: "tkadauke/syrus", path: "/repositories/1" },
            epic: null
          }
        ],
        trend: [{ date: "2026-07-28", total_usd: 1.2345 }]
      })
    )

    expect(await screen.findByText("$7,448.84")).toBeInTheDocument()
    expect(screen.getByText("Runs $10,198.68 / chats $1,001.75")).toBeInTheDocument()
    expect(screen.getByText("$304.20")).toBeInTheDocument()
    expect(screen.getByText("$7,442.33")).toBeInTheDocument()
    expect(screen.getByText("$100.00")).toBeInTheDocument()
    expect(screen.getByText("$3.46")).toBeInTheDocument()
    expect(screen.queryByText(/\$[0-9,.]+\.[0-9]{4}/)).not.toBeInTheDocument()
  })
})
