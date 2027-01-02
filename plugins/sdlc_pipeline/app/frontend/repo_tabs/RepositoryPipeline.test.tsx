import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { RepositoryPipelineRoute } from "./RepositoryPipeline"

describe("RepositoryPipelineRoute", () => {
  afterEach(() => vi.restoreAllMocks())

  function renderGroupedBoard(search: string) {
    const epic = { id: 2, slug: "EPIC-2", title: "Release reliability" }
    const at = "2026-10-31T10:00:00Z"
    const item = {
      id: 9,
      slug: "JOB-9",
      title: "Ship widgets",
      state: "closed",
      age_seconds: 60,
      epic,
      evidence: { type: "job_state" },
      paths: {
        job: "/jobs/JOB-9",
        workflow: "/jobs/JOB-9?tab=workflows#workflow-3",
        delivery: "/jobs/JOB-9?tab=delivery",
        release: "/releases/4"
      }
    }
    vi.spyOn(globalThis, "fetch").mockImplementation(async () =>
      jsonResponse({
        repository: { id: 1, slug: "acme/widgets" },
        generated_at: at,
        evidence: { status: "complete", incomplete_count: 0 },
        groups: [{ key: "epic:2", label: epic.title, epic, total: 1, stage_totals: { released: 1 } }],
        stages: [{ key: "released", label: "Released", kind: "deployment", total: 1, release_tail: true, highlighted_items: [item] }],
        drill_down: { items: [item], total: 1, limit: 25 },
        history: {
          from: "2026-10-30T12:00:00Z",
          to: at,
          checkpoint: { at, placements: [{ job_id: item.id, stage: "released", item }] },
          deltas: [],
          ticks: [at],
          traces: [],
          accuracy: { status: "reconstructed", truncated: false, message: "" }
        }
      })
    )
    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={[`/repositories/1/plugin/sdlc-pipeline?q=chat-filter${search}`]}>
          <RepositoryPipelineRoute repositoryId="1" prefix="" />
        </MemoryRouter>
      </QueryClientProvider>
    )
    return item.paths
  }

  it.each([true, false])("opens live details in a new tab only when embedded (embedded=%s)", async (embedded) => {
    const paths = renderGroupedBoard(embedded ? "&syrus_presentation=embedded" : "")
    function checkLink(link: HTMLElement, href: string) {
      expect(link).toHaveAttribute("href", href)
      if (embedded) {
        expect(link).toHaveAttribute("target", "_blank")
        expect(link).toHaveAttribute("rel", expect.stringContaining("noopener"))
      } else {
        expect(link).not.toHaveAttribute("target")
      }
    }
    async function checkCard(container: HTMLElement) {
      const card = within(container)
      checkLink(await card.findByRole("link", { name: "Job" }), paths.job)
      checkLink(card.getByRole("link", { name: "Workflow" }), paths.workflow)
      checkLink(card.getByRole("link", { name: "Deployment" }), paths.delivery)
      checkLink(card.getByRole("link", { name: "Release" }), paths.release)
    }
    const board = await screen.findByRole("region", { name: "Pipeline stages" })
    checkLink(within(board).getByRole("link", { name: /Release reliability/ }), "/epics/EPIC-2")
    await checkCard(board)
    fireEvent.click(within(board).getByRole("button", { name: /^Released/ }))
    await checkCard(await screen.findByRole("dialog", { name: "Released stage details" }))
  })

  it("keeps embedded historical Epic and Job traces as board controls", async () => {
    renderGroupedBoard("&syrus_presentation=embedded&at=2026-10-31T10%3A00%3A00Z")
    expect(await screen.findByRole("button", { name: /Release reliability.*View Epic trace/ })).toBeVisible()
    expect(screen.getByRole("button", { name: "View trace" })).toBeVisible()
    expect(screen.getByRole("link", { name: "Job" })).toHaveAttribute("target", "_blank")
  })

  it.each([1280, 390])("keeps the %ipx embedded view focused on filters, canvas, and history", async (width) => {
    Object.defineProperty(window, "innerWidth", { configurable: true, value: width })
    vi.spyOn(globalThis, "fetch").mockResolvedValue(
      jsonResponse({
        repository: { id: 1, slug: "acme/widgets" },
        generated_at: "2026-10-31T12:00:00Z",
        evidence: { status: "partial", incomplete_count: 2 },
        groups: [],
        stages: [
          {
            key: "review",
            label: "Review",
            kind: "lifecycle",
            total: 0,
            attention_count: 0,
            aging_count: 0,
            oldest_age_seconds: null,
            highlighted_items: []
          }
        ],
        filter: { and: [{ field: "associated_chat_id", op: "is", value: 8 }] },
        filter_schema: [{ field: "associated_chat_id", label: "Chat", bucket: "number", operators: ["is"] }],
        active_smart_folder_id: 7,
        smart_folders: [{ id: 7, name: "Saved cohort", active: true }],
        history: {
          from: "2026-10-30T12:00:00Z",
          to: "2026-10-31T12:00:00Z",
          checkpoint: { at: "2026-10-30T12:00:00Z", placements: [] },
          deltas: [],
          ticks: ["2026-10-31T10:00:00Z"],
          traces: [],
          accuracy: { status: "partial", truncated: true, message: "More history exists." }
        }
      })
    )

    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={["/repositories/1/plugin/sdlc-pipeline?q=chat-filter&syrus_presentation=embedded"]}>
          <RepositoryPipelineRoute repositoryId="1" prefix="" />
        </MemoryRouter>
      </QueryClientProvider>
    )

    await screen.findByRole("region", { name: "Pipeline stages" })
    const embedded = screen.getByTestId("embedded-pipeline-view")
    expect(within(embedded).getByRole("button", { name: "Chat is 8" })).toBeVisible()
    expect(within(embedded).getByRole("region", { name: "Pipeline stages" })).toBeVisible()
    expect(within(embedded).getByTestId("compact-pipeline-time-rail")).toBeVisible()
    expect(within(embedded).queryByText("Saved cohort")).not.toBeInTheDocument()
    expect(within(embedded).queryByLabelText("Pipeline summary")).not.toBeInTheDocument()
    expect(within(embedded).getByText("Incomplete evidence")).toBeInTheDocument()
    expect(within(embedded).getByText(/Delivery evidence is partial/)).toBeInTheDocument()
    expect(within(embedded).queryByText("SDLC Pipeline")).not.toBeInTheDocument()
  })

  it("renders bounded stage summaries, evidence, and attention highlights", async () => {
    vi.spyOn(globalThis, "fetch").mockResolvedValue(
      jsonResponse({
        repository: { id: 1, slug: "acme/widgets" },
        generated_at: "2026-10-31T12:00:00Z",
        evidence: { status: "complete", incomplete_count: 0 },
        groups: [
          {
            key: "epic:2",
            label: "Release reliability",
            epic: { id: 2, slug: "EPIC-2", title: "Release reliability" },
            total: 10,
            stage_totals: { review: 10 }
          },
          { key: "ungrouped", label: "Ungrouped", total: 2, stage_totals: { review: 2 } }
        ],
        stages: [
          {
            key: "review",
            label: "Review",
            kind: "lifecycle",
            total: 12,
            attention_count: 2,
            aging_count: 4,
            oldest_age_seconds: 100,
            highlighted_items: [
              {
                id: 9,
                slug: "JOB-9",
                title: "Explain placement",
                state: "implemented",
                needs_attention: true,
                age_seconds: 50,
                paths: { job: "/jobs/JOB-9", workflow: "/jobs/JOB-9?tab=workflows#workflow-3" },
                evidence: { type: "job_state", state: "implemented" }
              }
            ]
          }
        ]
      })
    )

    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter>
          <RepositoryPipelineRoute repositoryId="1" prefix="" />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByText("acme/widgets")).toBeInTheDocument()
    expect(screen.getByText("2 attention")).toBeInTheDocument()
    expect(screen.getByText("4 aging")).toBeInTheDocument()
    expect(screen.getByText("Explain placement")).toBeInTheDocument()
    expect(screen.getByText("JOB-9")).toBeInTheDocument()
    expect(screen.getByText("Job state")).toBeInTheDocument()
    expect(screen.getByText("Release reliability")).toBeInTheDocument()
    expect(screen.queryByText("12 items represented")).not.toBeInTheDocument()
    expect(screen.getByTestId("compact-pipeline-time-rail")).toBeVisible()
    expect(screen.getByTestId("pipeline-with-time-rail")).toContainElement(screen.getByRole("region", { name: "Pipeline stages" }))
    expect(screen.getByText(/No deployment stages are configured/)).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Workflow" })).toHaveAttribute("href", "/jobs/JOB-9?tab=workflows#workflow-3")
  })

  it("separates Job motion, failure and attention from pipeline evidence", async () => {
    const items = ["queued", "running", "landing", "failed", "closed", "closed"].map((state, id) => ({
      id,
      state,
      slug: `JOB-${id}`,
      title: `Item ${id}`,
      closure_reason: id === 4 ? "cancelled" : null,
      needs_attention: state === "running",
      attention_reason: "Check dependencies",
      age_seconds: 60,
      paths: { job: `/jobs/${id}` },
      evidence: { type: "job_state", state: "failed" }
    }))
    vi.spyOn(globalThis, "fetch").mockImplementation(async () =>
      jsonResponse({
        repository: { id: 1, slug: "acme/widgets" },
        generated_at: "2026-10-31T12:00:00Z",
        evidence: { status: "complete", incomplete_count: 0 },
        groups: [],
        stages: [{ key: "review", label: "Review", kind: "lifecycle", total: items.length, attention_count: 1, highlighted_items: items }]
      })
    )
    render(
      <QueryClientProvider client={new QueryClient()}>
        <MemoryRouter>
          <RepositoryPipelineRoute repositoryId="1" prefix="" />
        </MemoryRouter>
      </QueryClientProvider>
    )

    const lane = await screen.findByRole("region", { name: "Review, 6 items" })
    expect(within(lane).getByText("Queued").querySelector("circle")).toBeInTheDocument()
    expect(lane.querySelectorAll('[data-work-motion="spin"]')).toHaveLength(1)
    expect(lane.querySelectorAll('span[style*="background-color: var(--color-info)"]')).toHaveLength(3)
    expect(lane.querySelectorAll('span[style*="background-color: var(--color-danger)"]')).toHaveLength(1)
    expect(within(lane).getByText("Running").closest("[data-work-tone]")).toHaveAttribute("data-work-tone", "info")
    expect(within(lane).getByText("Check dependencies").closest(".bg-warning-surface")).toHaveTextContent("Attention")
    expect(lane.querySelectorAll('[data-work-motion="fade"]')).toHaveLength(1)
    expect(within(lane).getByText("Landing").querySelector('[data-work-motion="still"]')).toBeInTheDocument()
    expect(lane.querySelector('[data-work-motion="dock"]')).toBeNull()
    expect(within(lane).getByText("Failed").closest("[data-work-tone]")).toHaveAttribute("data-work-tone", "danger")
    expect(lane.querySelectorAll('[data-work-tone="neutral"]')).toHaveLength(2)
    expect(within(lane).queryByText("Merged")).toBeNull()
  })

  it("shows effective landing and dependency failure on live cards while retaining their lane and links", async () => {
    const items = [
      { state: "approved", effective_state: "landing", active_work: "landing" },
      { state: "queued", effective_state: "dependency_failed", blocker: "dependency_failed" }
    ].map((work_status, id) => ({
      id,
      slug: `JOB-${id}`,
      title: `Item ${id}`,
      state: work_status.state,
      work_status,
      needs_attention: false,
      age_seconds: 60,
      paths: { job: `/jobs/${id}`, workflow: `/jobs/${id}?tab=workflows` },
      evidence: { type: "job_state", state: work_status.state }
    }))
    vi.spyOn(globalThis, "fetch").mockImplementation(async () =>
      jsonResponse({
        repository: { id: 1, slug: "acme/widgets" },
        generated_at: "2026-10-31T12:00:00Z",
        evidence: { status: "complete", incomplete_count: 0 },
        groups: [],
        stages: ["Landing", "Ready"].map((label, i) => ({
          key: label.toLowerCase(),
          label,
          kind: "lifecycle",
          total: 1,
          attention_count: 0,
          highlighted_items: [items[i]]
        }))
      })
    )
    render(
      <QueryClientProvider client={new QueryClient()}>
        <MemoryRouter>
          <RepositoryPipelineRoute repositoryId="1" prefix="" />
        </MemoryRouter>
      </QueryClientProvider>
    )

    const landing = await screen.findByRole("region", { name: "Landing, 1 items" })
    expect(landing.querySelector('[data-work-tone="info"]')).toHaveTextContent("Landing")
    expect(landing.querySelectorAll('[data-work-motion="fade"]')).toHaveLength(1)
    expect(within(landing).getByRole("link", { name: "Workflow" })).toHaveAttribute("href", "/jobs/0?tab=workflows")
    const ready = screen.getByRole("region", { name: "Ready, 1 items" })
    expect(ready.querySelector('[data-work-tone="danger"]')).toHaveTextContent("Dependency failed")
    expect(within(ready).queryByText("Queued")).toBeNull()
  })

  it("opens an accessible drill-down and restores focus when Escape closes it", async () => {
    const overview = {
      repository: { id: 1, slug: "acme/widgets" },
      generated_at: "2026-10-31T12:00:00Z",
      evidence: { status: "partial", incomplete_count: 1 },
      groups: [],
      stages: [
        {
          key: "deployment:production",
          label: "Production",
          kind: "deployment",
          release_tail: true,
          total: 1,
          attention_count: 0,
          aging_count: 0,
          oldest_age_seconds: 60,
          highlighted_items: [
            {
              id: 9,
              slug: "JOB-9",
              title: "Ship it",
              pinned: true,
              closure_reason: "pr_merged",
              state: "closed",
              needs_attention: false,
              age_seconds: 2592000,
              paths: { job: "/jobs/JOB-9", delivery: "/jobs/JOB-9", release: "/jobs/JOB-9" },
              evidence: { type: "deployment_stage", stage_name: "production" }
            }
          ]
        }
      ]
    }
    vi.spyOn(globalThis, "fetch").mockImplementation(async (input) => {
      const url = String(input)
      if (url.includes("?stage="))
        return jsonResponse({
          ...overview,
          drill_down: { stage: "deployment:production", page: 1, limit: 25, total: 1, next_page: null, items: overview.stages[0].highlighted_items }
        })
      return jsonResponse(overview)
    })

    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter>
          <RepositoryPipelineRoute repositoryId="1" prefix="" />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByText(/Delivery evidence is partial/)).toBeInTheDocument()
    const opener = within(screen.getByRole("region", { name: "Production, 1 items" })).getByRole("button", { name: /Production/ })
    const merged = screen.getByText("Merged").closest("[data-work-tone]")!
    expect(merged).toHaveAttribute("data-work-tone", "success")
    expect(merged.closest("[style*=opacity]")).toBeNull()
    expect(screen.getByText("Ship it")).toHaveStyle({ opacity: "0.68" })
    expect(screen.getByText("Pinned")).toBeVisible()
    expect(screen.getByText("30d")).toBeVisible()
    opener.focus()
    fireEvent.click(opener)
    const dialog = await screen.findByRole("dialog", { name: "Production stage details" })
    const closeButton = screen.getByRole("button", { name: "Close details" })
    await waitFor(() => expect(closeButton).toHaveFocus())
    expect(closeButton.querySelector("svg")).toBeInTheDocument()
    expect(within(dialog).getByText("Merged")).toBeVisible()
    expect(within(dialog).getByRole("link", { name: "Release" })).toHaveAttribute("href", "/jobs/JOB-9")
    fireEvent.keyDown(document, { key: "Escape" })
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument())
    expect(opener).toHaveFocus()
  })

  it("round-trips the canonical filter query through overview requests", async () => {
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse({
          repository: { id: 1, slug: "acme/widgets" },
          generated_at: "2026-10-31T12:00:00Z",
          evidence: { status: "complete", incomplete_count: 0 },
          groups: [],
          stages: [],
          filter: { and: [{ field: "owner_user_id", op: "is", value: "me" }] },
          filter_schema: [{ field: "owner_user_id", label: "Owner", bucket: "enum", operators: ["is"], values: [{ value: "me", label: "Me" }] }],
          active_smart_folder_id: 7,
          smart_folders: [
            {
              id: 7,
              name: "Mine",
              position: 1,
              kind: "builtin",
              subject_type: "sdlc_pipeline",
              visibility: "always",
              count: 0,
              active: true,
              filter: { and: [{ field: "owner_user_id", op: "is", value: "me" }] },
              path: "/repositories/1/plugin/sdlc-pipeline?smart_folder_id=7"
            }
          ]
        })
      )
    )

    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter
          initialEntries={["/repositories/1/plugin/sdlc-pipeline?q=encoded-tree&at=2026-10-31T10%3A00%3A00Z&range_start=2026-10-01&range_end=2026-10-31"]}
        >
          <RepositoryPipelineRoute repositoryId="1" prefix="" />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByText("acme/widgets")).toBeInTheDocument()
    expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("/sdlc_pipeline?q=encoded-tree"), expect.anything())
    expect(screen.queryByRole("link", { name: /Mine/ })).not.toBeInTheDocument()
    expect(screen.getByTestId("pipeline-filter-row")).toBeInTheDocument()
    expect(screen.getAllByRole("button", { name: "+ Add filter" })).toHaveLength(1)
    expect(screen.queryByRole("textbox", { name: "Filter pipeline" })).not.toBeInTheDocument()
    expect(screen.queryByRole("navigation", { name: "Pipeline stage navigation" })).not.toBeInTheDocument()
    expect(screen.queryByRole("heading", { name: "SDLC Pipeline" })).not.toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Open presentation" })).toHaveAttribute(
      "href",
      "/repositories/1/plugin/sdlc-pipeline?q=encoded-tree&at=2026-10-31T10%3A00%3A00Z&range_start=2026-10-01&range_end=2026-10-31&syrus_presentation=embedded"
    )
  })

  it("reconstructs a historical tick without requesting the at presentation state", async () => {
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse({
          repository: { id: 1, slug: "acme/widgets" },
          generated_at: "2026-10-31T12:00:00Z",
          evidence: { status: "complete", incomplete_count: 0 },
          groups: [],
          stages: [
            { key: "review", label: "Review", kind: "lifecycle", total: 0, attention_count: 0, aging_count: 0, oldest_age_seconds: null, highlighted_items: [] }
          ],
          history: {
            from: "2026-10-30T12:00:00Z",
            to: "2026-10-31T12:00:00Z",
            checkpoint: {
              at: "2026-10-30T12:00:00Z",
              placements: [{ job_id: 9, stage: "implementing", item: { id: 9, slug: "JOB-9", state: "running" } }]
            },
            deltas: [
              {
                at: "2026-10-31T10:00:00Z",
                job_id: 9,
                from_stage: "implementing",
                to_stage: "review",
                item: {
                  job_id: 9,
                  stage: "review",
                  item: {
                    id: 9,
                    slug: "JOB-9",
                    title: "Historical card",
                    state: "landing",
                    paths: { job: "/jobs/JOB-9" },
                    metadata_as_of: "2026-10-31T12:00:00Z"
                  }
                }
              },
              {
                at: "2026-10-31T11:00:00Z",
                job_id: 9,
                from_stage: "review",
                to_stage: "deployment:production"
              },
              {
                at: "2026-10-31T11:30:00Z",
                job_id: 9,
                from_stage: "deployment:production",
                to_stage: "blocked"
              }
            ],
            ticks: ["2026-10-31T10:00:00Z", "2026-10-31T11:00:00Z", "2026-10-31T11:30:00Z"],
            traces: [{ job_id: 9, segments: [{ stage: "review", entered_at: "2026-10-31T10:00:00Z", left_at: "2026-10-31T12:00:00Z", dwell_seconds: 7200 }] }],
            accuracy: { status: "reconstructed", truncated: false, message: "Stage placement is reconstructed. Card metadata is current." }
          }
        })
      )
    )

    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={["/repositories/1/plugin/sdlc-pipeline?q=associated-chat&at=2026-10-31T10%3A00%3A00Z"]}>
          <RepositoryPipelineRoute repositoryId="1" prefix="" />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByText("Historical card")).toBeInTheDocument()
    expect(screen.getByRole("region", { name: "Pipeline stages" })).toBeInTheDocument()
    expect(screen.getByTestId("compact-pipeline-time-rail")).toBeInTheDocument()
    expect(screen.getByLabelText(/Historical time/)).toBeInTheDocument()
    expect(screen.getByText("Reconstructed placement; current metadata")).toBeInTheDocument()
    expect(screen.getByText("Stage placement is reconstructed. Card metadata is current.")).toBeInTheDocument()
    expect(screen.getByText(/This view is read-only/)).toBeInTheDocument()
    const movementMark = screen.getByRole("button", { name: /View pipeline at/ })
    expect(movementMark).toBeInTheDocument()
    expect(movementMark).toHaveAttribute("aria-pressed", "true")
    expect(screen.getByRole("button", { name: /deployment/ })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: /failure or blocked work/ })).toHaveTextContent("!")
    expect(screen.getByTestId("compact-pipeline-time-rail")).toBeVisible()
    expect(screen.getByRole("button", { name: /Previous event/ })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: /Next event/ })).toBeInTheDocument()
    expect(screen.getByLabelText(/History window/)).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "View trace" }))
    expect(screen.getByText("Trace for JOB-9")).toBeInTheDocument()
    expect(screen.getAllByText("Landing")).toHaveLength(2)
    expect(screen.getByText("Trace for JOB-9").parentElement?.querySelector('[data-work-motion="dock"]')).toBeInTheDocument()
    expect(screen.getByText(/entered/)).toBeInTheDocument()
    fireEvent.change(screen.getByLabelText(/History window/), { target: { value: "30" } })
    const pipelineRequests = () =>
      fetchSpy.mock.calls.map(([url]) => new URL(String(url), window.location.origin)).filter((url) => url.pathname.endsWith("/sdlc_pipeline"))
    await waitFor(() => {
      const ranged = pipelineRequests().filter(
        ({ searchParams }) => searchParams.get("q") === "associated-chat" && searchParams.has("range_start") && searchParams.has("range_end")
      )
      expect(ranged.map(({ searchParams }) => searchParams.get("history"))).toEqual(expect.arrayContaining(["0", "1"]))
    })
    fireEvent.click(screen.getByRole("button", { name: /deployment/ }))
    await waitFor(() => expect(screen.queryByText("Historical card")).not.toBeInTheDocument())
    expect(screen.getByTestId("selected-history-time")).toHaveTextContent(/Oct 31/)
    fireEvent.click(movementMark)
    await waitFor(() => expect(screen.getByText("Historical card")).toBeInTheDocument())
    fireEvent.click(await screen.findByRole("button", { name: /Return to now/ }))
    await waitFor(() => expect(screen.queryByText(/This view is read-only/)).not.toBeInTheDocument())
    for (const request of pipelineRequests()) expect(request.searchParams.has("at")).toBe(false)
  })
  describe("history states", () => {
    const base = {
      repository: { id: 1, slug: "acme/widgets" },
      generated_at: "2026-10-31T12:00:00Z",
      evidence: { status: "complete", incomplete_count: 0 },
      groups: [],
      stages: [
        { key: "review", label: "Review", kind: "lifecycle", total: 0, attention_count: 0, aging_count: 0, oldest_age_seconds: null, highlighted_items: [] }
      ]
    }
    const historyBody = (ticks: string[], accuracyStatus: "reconstructed" | "incomplete" = "reconstructed") => ({
      ...base,
      history: {
        from: "2026-10-30T12:00:00Z",
        to: "2026-10-31T12:00:00Z",
        checkpoint: { at: "2026-10-30T12:00:00Z", placements: [] },
        deltas: [],
        ticks,
        traces: [],
        accuracy: { status: accuracyStatus, truncated: false, message: "" }
      }
    })
    function mockFetch(history: () => Promise<Response>) {
      vi.spyOn(globalThis, "fetch").mockImplementation((input) => (String(input).includes("history=1") ? history() : Promise.resolve(jsonResponse(base))))
    }
    function renderRoute(search = "") {
      render(
        <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
          <MemoryRouter initialEntries={[`/repositories/1/plugin/sdlc-pipeline${search}`]}>
            <RepositoryPipelineRoute repositoryId="1" prefix="" />
          </MemoryRouter>
        </QueryClientProvider>
      )
    }

    it("distinguishes failure and recovery in one lane from stage movement, even at the selected tick", async () => {
      const ticks = ["2026-10-31T10:00:00Z", "2026-10-31T11:00:00Z"]
      const { history } = historyBody(ticks)
      const deltas = ticks.map((at, index) => ({
        at,
        job_id: 9,
        from_stage: "implementing",
        to_stage: "implementing",
        item: { job_id: 9, stage: "implementing", item: { id: 9, state: index ? "running" : "failed" } }
      }))
      mockFetch(async () => jsonResponse({ ...base, history: { ...history, deltas } }))
      renderRoute()
      const failure = await screen.findByRole("button", { name: /failure or blocked work/ })
      expect(failure).toHaveTextContent("!")
      expect(screen.getByRole("button", { name: /Job status change/ })).toHaveAttribute("data-event-kind", "status")
      expect(screen.queryByRole("button", { name: /stage movement/ })).toBeNull()
      fireEvent.click(failure)
      expect(await screen.findByRole("button", { name: /View pipeline at.*failure or blocked work/ })).toHaveAttribute("aria-pressed", "true")
    })

    it("renders exactly one navigator and window selector full-page, with markers when ticks exist", async () => {
      mockFetch(() => Promise.resolve(jsonResponse(historyBody(["2026-10-31T10:00:00Z", "2026-10-31T11:00:00Z"]))))
      renderRoute()
      await screen.findByRole("region", { name: "Pipeline stages" })
      const rail = await screen.findByRole("group", { name: /^History/ })
      await waitFor(() => expect(within(rail).getAllByRole("button", { name: /changes|View pipeline at/ })).toHaveLength(2))
      expect(screen.queryByRole("heading", { name: "SDLC Pipeline" })).not.toBeInTheDocument()
      expect(screen.queryByLabelText("Pipeline summary")).not.toBeInTheDocument()
      expect(screen.getByTestId("pipeline-filter-row")).toBeInTheDocument()
      expect(screen.getAllByLabelText(/History window/)).toHaveLength(1)
      expect(screen.getAllByTestId("compact-pipeline-time-rail")).toHaveLength(1)
      expect(screen.queryByTestId("history-status")).not.toBeInTheDocument()
      await waitFor(() => {
        expect(screen.getByRole("button", { name: /Play/ })).toBeEnabled()
        expect(screen.getByRole("button", { name: /Previous event/ })).toBeEnabled()
      })
      fireEvent.click(screen.getByRole("button", { name: /Previous event/ }))
      await waitFor(() => expect(screen.getByTestId("selected-history-time")).toHaveTextContent(/Oct 31/))
    })

    it("shows a pending state while history loads and keeps the pipeline usable", async () => {
      mockFetch(() => new Promise<Response>(() => {}))
      renderRoute()
      await screen.findByRole("region", { name: "Pipeline stages" })
      expect(screen.getByTestId("history-status")).toHaveAttribute("data-history-status", "loading")
      expect(screen.getByText("Loading history…")).toBeInTheDocument()
      expect(screen.getByRole("button", { name: /Play/ })).toBeDisabled()
    })

    it("shows a failure with retry that recovers", async () => {
      let calls = 0
      mockFetch(() => {
        calls += 1
        return Promise.resolve(calls === 1 ? new Response("boom", { status: 500 }) : jsonResponse(historyBody(["2026-10-31T10:00:00Z"])))
      })
      renderRoute()
      await screen.findByRole("region", { name: "Pipeline stages" })
      const status = await screen.findByText(/History could not be loaded/)
      expect(status).toBeInTheDocument()
      expect(screen.getByTestId("history-status")).toHaveAttribute("data-history-status", "error")
      fireEvent.click(screen.getByRole("button", { name: "Retry history" }))
      await waitFor(() => expect(screen.queryByTestId("history-status")).not.toBeInTheDocument())
    })

    it("explains an empty history window", async () => {
      mockFetch(() => Promise.resolve(jsonResponse(historyBody([]))))
      renderRoute()
      await screen.findByRole("region", { name: "Pipeline stages" })
      await waitFor(() => expect(screen.getByTestId("history-status")).toHaveAttribute("data-history-status", "empty"))
      expect(screen.getByText(/No pipeline changes were recorded/)).toBeInTheDocument()
    })

    it("distinguishes incomplete evidence from a genuinely empty window", async () => {
      const body = historyBody([], "incomplete")
      mockFetch(() => Promise.resolve(jsonResponse(body)))
      renderRoute()
      await screen.findByRole("region", { name: "Pipeline stages" })
      await waitFor(() => expect(screen.getByTestId("history-status")).toHaveAttribute("data-history-status", "incomplete"))
      expect(screen.getByText(/cannot safely reconstruct/)).toBeInTheDocument()
      expect(screen.queryByText(/No pipeline changes were recorded/)).not.toBeInTheDocument()
      expect(screen.getByRole("button", { name: /Play/ })).toBeDisabled()
    })

    it("keeps a single compact navigator when embedded", async () => {
      mockFetch(() => Promise.resolve(jsonResponse(historyBody(["2026-10-31T10:00:00Z"]))))
      renderRoute("?syrus_presentation=embedded")
      await screen.findByRole("region", { name: "Pipeline stages" })
      expect(screen.getAllByTestId("compact-pipeline-time-rail")).toHaveLength(1)
      expect(screen.getAllByLabelText(/History window/)).toHaveLength(1)
    })

    it("fills the modal height and renders a scrollable, labelled, time-scaled rail when embedded", async () => {
      const body = historyBody(["2026-10-31T10:00:00Z", "2026-10-31T10:00:30Z", "2026-10-31T11:00:00Z"])
      body.history.from = "2026-10-24T12:00:00Z"
      body.history.deltas = [
        { at: "2026-10-31T10:00:00Z", job_id: 1, from_stage: "review", to_stage: "failed", item: null },
        { at: "2026-10-31T11:00:00Z", job_id: 2, from_stage: "review", to_stage: "deployment:prod", item: null }
      ] as never
      mockFetch(() => Promise.resolve(jsonResponse(body)))
      renderRoute("?syrus_presentation=embedded&at=2026-10-31T10:00:00Z")
      await screen.findByRole("region", { name: "Pipeline stages" })

      expect(screen.getByTestId("embedded-pipeline-view").className).toContain("h-[100dvh]")
      expect(screen.getByTestId("pipeline-with-time-rail").className).toContain("flex-1")
      expect(document.querySelector('[data-stage="review"]')?.className).toContain("h-full")
      expect(document.querySelector('[data-stage="review"]')?.className).not.toContain("h-[31rem]")

      const scroll = screen.getByTestId("history-rail-scroll")
      expect(scroll.className).toContain("overflow-y-auto")
      const content = screen.getByTestId("history-rail-content")
      expect(parseInt(content.style.height, 10)).toBeGreaterThan(1500)
      expect(screen.getAllByTestId("history-rail-label").length).toBeGreaterThan(6)

      const ticks = Array.from(scroll.querySelectorAll<HTMLElement>("button[data-event-kind]"))
      expect(ticks.map((tick) => tick.dataset.eventKind)).toEqual(["attention", "movement", "deployment"])
      const tops = ticks.map((tick) => parseFloat(tick.style.top))
      expect(tops[0] - tops[1]).toBeGreaterThanOrEqual(13) // 30s apart, still separated
      expect(ticks[0]).toHaveAttribute("aria-pressed", "true")
      expect(screen.getByTestId("history-rail-cursor")).toBeInTheDocument()
      expect(within(screen.getByTestId("compact-pipeline-time-rail")).getByTestId("selected-history-time")).toHaveTextContent(/Oct 31/)
      expect(screen.getAllByTestId("history-rail-label")[0].className).not.toContain("truncate")
      expect(screen.getByTestId("history-rail-cursor").className).not.toContain("right-")
      expect(screen.getByRole("slider", { name: /Historical time/ })).toBeInTheDocument()
    })
  })
})
