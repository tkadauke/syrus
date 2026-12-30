import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { MemoryRouter } from "react-router-dom"
import { stubVirtualizerMeasurements } from "../../test/virtualizerMeasurements"
import { flushPerformanceMarkerQueue, resetPerformanceMarkersForTest } from "../../lib/performanceMarkers"
import { resetBrowserPerformanceObserversForTest, type BrowserTracePayload } from "../../lib/performanceTrace"
import { ApiError } from "../../api/client"
import { jsonResponse } from "../../testSupport"
import { DEFAULT_REVIEW_DIFF_SETTINGS, fetchReviewDiffSettings } from "../../api/reviewDiffSettings"
import { ShortcutsHelpModal } from "../../components/ShortcutsHelpModal"
import { ShortcutsProvider } from "../../contexts/ShortcutsContext"
import type { DiffLineMetricProvider } from "../../components/diff/ReviewableDiff"
import { ReviewWorkspace, fetchProfiledSourceDiff } from "./ReviewWorkspace"

stubVirtualizerMeasurements()
import {
  fetchDiffReviewVersion,
  fetchDiffReviewVersions,
  fetchDiffReviewComments,
  fetchJobSourceFileContent,
  fetchJobSourceDiff,
  type DiffReviewComment,
  type DiffReviewCommentsPayload,
  type JobDetailPayload,
  type JobSourceDiffPayload
} from "../../api/jobs"

vi.mock("../../api/jobs", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../../api/jobs")>()
  return {
    ...actual,
    fetchDiffReviewComments: vi.fn(),
    fetchDiffReviewVersion: vi.fn(),
    fetchDiffReviewVersions: vi.fn(),
    fetchJobSourceFileContent: vi.fn(),
    fetchJobSourceDiff: vi.fn()
  }
})

vi.mock("../../api/reviewDiffSettings", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../../api/reviewDiffSettings")>()
  return {
    ...actual,
    fetchReviewDiffSettings: vi.fn()
  }
})

beforeEach(() => {
  window.localStorage.clear()
  vi.useRealTimers()
  vi.mocked(fetchDiffReviewComments).mockReset()
  vi.mocked(fetchDiffReviewVersion).mockReset()
  // Use the versions embedded in each diff unless the test supplies a separate version list.
  vi.mocked(fetchDiffReviewVersions).mockReset().mockRejectedValue(new TypeError("Version list unavailable"))
  vi.mocked(fetchJobSourceFileContent).mockReset()
  vi.mocked(fetchJobSourceDiff).mockReset()
  vi.mocked(fetchReviewDiffSettings).mockReset()
  vi.mocked(fetchReviewDiffSettings).mockResolvedValue({ review_diff_settings: DEFAULT_REVIEW_DIFF_SETTINGS })
  const original = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "scrollIntoView")
  Object.defineProperty(HTMLElement.prototype, "scrollIntoView", { configurable: true, writable: true, value: vi.fn() })
  return () => {
    if (original) Object.defineProperty(HTMLElement.prototype, "scrollIntoView", original)
    else Reflect.deleteProperty(HTMLElement.prototype, "scrollIntoView")
  }
})

afterEach(() => {
  vi.restoreAllMocks()
  vi.useRealTimers()
})

function renderWorkspace(
  payload = jobPayload(),
  options: {
    conversationPortalTarget?: Element | null
    diffLineMetricProviders?: DiffLineMetricProvider[]
    showConversation?: boolean
    showEmptyVisualEvidence?: boolean
    visualEvidenceNavigation?: { direction: -1 | 1; sequence: number }
  } = {}
) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
  const workspace = (currentPayload: JobDetailPayload) => (
    <MemoryRouter>
      <ShortcutsProvider>
        <QueryClientProvider client={client}>
          <ReviewWorkspace
            conversationPortalTarget={options.conversationPortalTarget}
            diffLineMetricProviders={options.diffLineMetricProviders}
            payload={currentPayload}
            showConversation={options.showConversation}
            showEmptyVisualEvidence={options.showEmptyVisualEvidence}
            visualEvidenceNavigation={options.visualEvidenceNavigation}
          />
        </QueryClientProvider>
      </ShortcutsProvider>
    </MemoryRouter>
  )
  const result = render(workspace(payload))
  return { client, ...result, rerenderWorkspace: (currentPayload: JobDetailPayload) => result.rerender(workspace(currentPayload)) }
}

const commentsPath = "/api/v1/app/jobs/42/diff_review_comments"

function commentCreation(fields: Partial<DiffReviewComment>) {
  return {
    path: commentsPath,
    method: "POST",
    body: expect.objectContaining({ diff_review_comment: expect.objectContaining(fields) })
  }
}

function feedbackSubmission(ids: number[]) {
  return {
    path: `${commentsPath}/submit`,
    method: "POST",
    body: expect.objectContaining({ comment_ids: ids, all_versions: true })
  }
}

function captureReviewWrites(response: unknown = {}, submitResponse?: unknown) {
  const requests: { path: string; method: string; body: unknown }[] = []
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const path = String(input)
    const method = init?.method ?? "GET"
    if (method === "GET") return jsonResponse({})
    requests.push({ path, method, body: init?.body ? JSON.parse(String(init.body)) : undefined })
    return jsonResponse(path === `${commentsPath}/submit` ? (submitResponse ?? response) : response)
  })
  return requests
}

// Serve ranges by their endpoints so a repeated read cannot consume the next selection.
async function stubSourceRanges(initial: JobSourceDiffPayload, ranges: Record<string, JobSourceDiffPayload | Promise<JobSourceDiffPayload> | Response>) {
  const jobs = await vi.importActual<typeof import("../../api/jobs")>("../../api/jobs")
  vi.mocked(fetchJobSourceDiff).mockImplementation(jobs.fetchJobSourceDiff)
  vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    const url = new URL(String(input), window.location.origin)
    if (url.pathname !== `/api/v1/app/jobs/${initial.job_id}/source_diff`) return jsonResponse({})
    const base = url.searchParams.get("base")
    const head = url.searchParams.get("head")
    if (!base && !head) return jsonResponse(initial)
    const range = await ranges[`${base}..${head}`]
    if (!range) return jsonResponse({}, 404)
    return range instanceof Response ? range.clone() : jsonResponse(range)
  })
}

describe("ReviewWorkspace", () => {
  it("can preserve canonical evidence without rendering its conversation sidebar", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace(jobPayload(), { showConversation: false })

    await screen.findByText("Implementation review")
    expect(screen.queryByTestId("review-comments-panel")).not.toBeInTheDocument()
    expect(screen.queryByText("Review conversation")).not.toBeInTheDocument()
    expect(screen.getByTestId("review-diff-natural-scroll-panel")).toBeInTheDocument()
  })

  it("can place the canonical review conversation in an external decision panel", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        review_annotations: {
          actions: [],
          annotations: {},
          counts: [{ id: "plugin.risk", label: "Plugin risks", value: 1 }],
          panels: [{ id: "plugin-risk", title: "Plugin-contributed risk", body: "Canonical finding details" }],
          ranges: {}
        }
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))
    const target = document.createElement("div")
    document.body.append(target)

    renderWorkspace(jobPayload(), { conversationPortalTarget: target, showConversation: false })

    expect(await within(target).findByText("Review conversation")).toBeInTheDocument()
    expect(within(target).getByText("Plugin-contributed risk")).toBeInTheDocument()
    expect(screen.queryByTestId("review-comments-panel")).not.toBeInTheDocument()
    target.remove()
  })

  it("creates anchored comments from continuous diff lines, composed inline in the diff rather than the sidebar", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))
    const writes = captureReviewWrites(commentsPayload([comment()]))

    renderWorkspace()

    fireEvent.click(await screen.findByRole("button", { name: "Comment on app/models/user.rb:new:1" }))

    const composer = screen.getByTestId("diff-review-composer")
    const sidebar = screen.getByTestId("review-comments-panel")
    expect(sidebar.contains(composer)).toBe(false)
    expect(within(composer).getByLabelText("Comment")).toBeInTheDocument()

    fireEvent.change(within(composer).getByLabelText("Comment"), { target: { value: "Please add a regression spec." } })
    fireEvent.click(within(composer).getByRole("button", { name: "Create comment" }))

    await waitFor(() => {
      expect(writes).toContainEqual(
        commentCreation({
          body: "Please add a regression spec.",
          diff_review_version_id: 100,
          base_ref: "base-sha",
          head_ref: "head-sha",
          path: "app/models/user.rb",
          side: "right",
          new_line: 1,
          surface: "job_review_workspace"
        })
      )
    })
  })

  it("creates an anchored comment with Cmd+Enter while plain Enter remains multiline", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))
    const writes = captureReviewWrites(commentsPayload([comment()]))

    renderWorkspace()

    fireEvent.click(await screen.findByRole("button", { name: "Comment on app/models/user.rb:new:1" }))

    const textarea = within(screen.getByTestId("diff-review-composer")).getByLabelText("Comment")
    fireEvent.change(textarea, { target: { value: "Please add a regression spec." } })
    expect(fireEvent.keyDown(textarea, { key: "Enter" })).toBe(true)
    expect(writes).not.toContainEqual(expect.objectContaining({ path: commentsPath, method: "POST" }))

    expect(fireEvent.keyDown(textarea, { key: "Enter", metaKey: true })).toBe(false)

    await waitFor(() => {
      expect(writes).toContainEqual(
        commentCreation({
          body: "Please add a regression spec.",
          path: "app/models/user.rb",
          side: "right",
          new_line: 1
        })
      )
    })
  })

  it("keeps an unsaved line-comment draft when whole-review feedback is submitted", async () => {
    const globalComment = comment({
      id: 2,
      anchor_kind: "review",
      path: null,
      side: null,
      old_line: null,
      new_line: null,
      anchor_key: "review",
      body: "Ship it after this note."
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))
    const writes = captureReviewWrites(commentsPayload([globalComment]), {
      message: "Diff comments submitted as chat feedback.",
      workflow: { id: 7, trigger_kind: "chat_feedback", state: "queued" },
      comments: [globalComment]
    })

    renderWorkspace()

    fireEvent.click(await screen.findByRole("button", { name: "Comment on app/models/user.rb:new:1" }))

    const composer = screen.getByTestId("diff-review-composer")
    fireEvent.change(within(composer).getByLabelText("Comment"), { target: { value: "Please keep this draft." } })
    fireEvent.change(screen.getByLabelText("Whole-review comment"), { target: { value: "Ship it after this note." } })
    fireEvent.click(screen.getByRole("button", { name: "Submit Feedback" }))

    await waitFor(() => {
      expect(writes).toContainEqual(
        commentCreation({
          anchor_kind: "review",
          body: "Ship it after this note.",
          diff_review_version_id: 100
        })
      )
      expect(writes).toContainEqual(feedbackSubmission([2]))
    })
    expect(within(screen.getByTestId("diff-review-composer")).getByLabelText("Comment")).toHaveValue("Please keep this draft.")
  })

  it("clears an unsaved line-comment draft when the displayed diff version changes", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        version: version({ id: 100, version_index: 1, label: "Initial implementation", run_id: 11 }),
        versions: [
          version({ id: 100, version_index: 1, label: "Initial implementation", run_id: 11 }),
          version({ id: 200, version_index: 2, label: "Repair", run_id: 22 })
        ]
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))
    vi.mocked(fetchDiffReviewVersion).mockResolvedValue({
      ...version({
        id: 200,
        version_index: 2,
        label: "Repair",
        run_id: 22
      }),
      job_id: 42,
      default_ref: "main",
      diff_error: null,
      files: sourceDiffPayload().files
    })

    renderWorkspace()

    fireEvent.click(await screen.findByRole("button", { name: "Comment on app/models/user.rb:new:1" }))
    fireEvent.change(within(screen.getByTestId("diff-review-composer")).getByLabelText("Comment"), { target: { value: "Wrong version if kept." } })

    fireEvent.click(screen.getByLabelText("Version"))
    const listbox = screen.getByRole("listbox", { name: "Version" })
    fireEvent.click(within(listbox).getByRole("button", { name: "v2 RUN-22" }))

    await waitFor(() => expect(screen.getByLabelText("Version")).toHaveTextContent("Repair"))
    expect(screen.queryByTestId("diff-review-composer")).not.toBeInTheDocument()
    fireEvent.click(await screen.findByRole("button", { name: "Comment on app/models/user.rb:new:1" }))
    expect(screen.getByLabelText("Comment")).toHaveValue("")
  })

  it("does not request one Job's selected diff version after switching Jobs in the same mounted workspace", async () => {
    const firstVersions = [
      version({ id: 100, job_id: 42, label: "Current Job 42", version_index: 1 }),
      version({ id: 200, job_id: 42, label: "Historical Job 42", version_index: 2, run_id: 22 })
    ]
    const secondVersion = version({ id: 300, job_id: 43, label: "Current Job 43", version_index: 1 })
    vi.mocked(fetchJobSourceDiff).mockImplementation(async (jobId) =>
      jobId === "42"
        ? sourceDiffPayload({ job_id: 42, version: firstVersions[0], versions: firstVersions })
        : sourceDiffPayload({ job_id: 43, version: secondVersion, versions: [secondVersion] })
    )
    vi.mocked(fetchDiffReviewVersions).mockImplementation(async (jobId) =>
      Number(jobId) === 42 ? { job_id: 42, versions: firstVersions, latest_version_id: 200 } : { job_id: 43, versions: [secondVersion], latest_version_id: 300 }
    )
    vi.mocked(fetchDiffReviewVersion).mockResolvedValue({
      ...firstVersions[1],
      job_id: 42,
      default_ref: "main",
      diff_error: null,
      files: sourceDiffPayload().files
    })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    const firstPayload = jobPayload()
    const secondPayload = { ...jobPayload(), job: { ...jobPayload().job, id: 43 } }
    const { rerenderWorkspace } = renderWorkspace(firstPayload)

    fireEvent.click(await screen.findByLabelText("Version"))
    fireEvent.click(within(screen.getByRole("listbox", { name: "Version" })).getByRole("button", { name: "v2 RUN-22" }))
    await waitFor(() => expect(fetchDiffReviewVersion).toHaveBeenCalledWith(42, 200))
    vi.mocked(fetchDiffReviewVersion).mockClear()

    rerenderWorkspace(secondPayload)

    await waitFor(() => expect(screen.getByLabelText("Version")).toHaveTextContent("Current Job 43"))
    expect(fetchDiffReviewVersion).not.toHaveBeenCalled()
  })

  it("falls back to the current canonical version when a selected historical version is missing", async () => {
    const currentVersion = version({ id: 100, label: "Current version", version_index: 1 })
    const missingVersion = version({ id: 200, label: "Missing version", version_index: 2, run_id: 22 })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload({ version: currentVersion, versions: [currentVersion, missingVersion] }))
    vi.mocked(fetchDiffReviewVersions).mockResolvedValue({
      job_id: 42,
      versions: [currentVersion, missingVersion],
      latest_version_id: 200
    })
    const missing = new ApiError("Missing historical snapshot", { status: 404, code: "not_found" })
    vi.mocked(fetchDiffReviewVersion).mockRejectedValue(missing)
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    fireEvent.click(await screen.findByLabelText("Version"))
    fireEvent.click(within(screen.getByRole("listbox", { name: "Version" })).getByRole("button", { name: "v2 RUN-22" }))

    await waitFor(() => expect(fetchDiffReviewVersion).toHaveBeenCalledWith(42, 200))
    await waitFor(() => expect(screen.getByLabelText("Version")).toHaveTextContent("Current version"))
    expect(screen.queryByText(missing.message)).not.toBeInTheDocument()
  })

  it("does not render plugin review-note chrome when no annotations exist", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Implementation review")

    expect(screen.queryByText("Review notes")).not.toBeInTheDocument()
  })

  it("renders plugin review-note counts, cards, actions, and line markers", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        review_annotations: {
          annotations: {
            "app/models/user.rb": {
              "1": [{ id: "note-1", title: "Inspect this branch", body: "The provider flagged this range." }]
            }
          },
          ranges: {},
          panels: [{ id: "panel-1", title: "Review note detail", body: "Provider supplied `note` **copy**." }],
          actions: [{ id: "ack", label: "Acknowledge", href: "/ack" }],
          counts: [{ id: "open", label: "Open", value: 1, tone: "warning" }]
        }
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    expect(await screen.findByText("Review conversation")).toBeInTheDocument()
    expect(screen.getByText("Open: 1")).toBeInTheDocument()
    expect(screen.getByText("Review note detail")).toBeInTheDocument()
    const sidebar = screen.getByTestId("review-comments-panel")
    expect(within(sidebar).getByText("note").tagName).toBe("CODE")
    expect(within(sidebar).getByText("copy").tagName).toBe("STRONG")
    expect(screen.getByRole("link", { name: "Acknowledge" })).toHaveAttribute("href", "/ack")
    expect(screen.getByTitle("Inspect this branch")).toHaveTextContent("1")
  })

  it("renders review note cards through the plugin extension point, highlights ranges from the sidebar, and acknowledges notes", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue({
      ok: true,
      headers: new Headers({ "content-type": "application/json" }),
      json: async () => ({
        job_id: 42,
        unresolved_count: 0,
        handled_count: 1,
        notes: [{ id: 7, state: "acknowledged", discussion_entries: [] }]
      })
    } as Response)
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        review_annotations: {
          annotations: {},
          ranges: {
            "app/models/user.rb": [
              {
                id: "cognitive_review_note:7",
                component: "cognitive_review/note_marker",
                marker_component: "cognitive_review/note_marker",
                inline_component: "cognitive_review/note_panel",
                path: "app/models/user.rb",
                side: "new",
                start_line: 1,
                end_line: 1,
                title: "Inspect this branch",
                body: "The provider flagged this range.",
                tone: "warning",
                props: {
                  note_id: 7,
                  job_id: 42,
                  path: "app/models/user.rb",
                  side: "new",
                  start_line: 1,
                  end_line: 1,
                  title: "Inspect this branch",
                  explanation: "The provider flagged `setQueryData` and **ordering** in this range.",
                  open_unhandled: true,
                  priority: "high",
                  confidence: 0.82,
                  reason_codes: ["state"]
                }
              }
            ]
          },
          panels: [
            {
              id: "cognitive_review.summary",
              component: "cognitive_review/note_panel",
              props: {
                total: 1,
                rollup: {
                  total_flagged_ranges: 1,
                  open_unhandled_count: 1,
                  acknowledged_count: 0,
                  discussed_count: 0,
                  user_commented_count: 0,
                  dismissed_count: 0,
                  handled_count: 0,
                  zero_note_state: false
                },
                notes: [
                  {
                    note_id: 7,
                    job_id: 42,
                    path: "app/models/user.rb",
                    side: "new",
                    start_line: 1,
                    end_line: 1,
                    title: "Inspect this branch",
                    explanation: "The provider flagged `setQueryData` and **ordering** in this range.",
                    priority: "high",
                    confidence: 0.82,
                    reason_codes: ["state"]
                  }
                ]
              }
            }
          ],
          actions: [],
          counts: [
            { id: "cognitive_review.total", label: "Flagged ranges", value: 1 },
            { id: "cognitive_review.open", label: "Open notes", value: 1, tone: "warning" },
            { id: "cognitive_review.handled", label: "Acknowledged", value: 0, tone: "success" },
            { id: "cognitive_review.dismissed", label: "Dismissed", value: 0 }
          ]
        }
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    expect((await screen.findAllByText("Review Notes")).length).toBeGreaterThan(0)
    await waitFor(() => {
      expect(screen.getAllByText("Agent note").length).toBeGreaterThanOrEqual(1)
    })
    const viewer = screen.getByTestId("agent-diff-viewer")
    expect(within(viewer).getByText("Inspect this branch")).toBeInTheDocument()
    expect(within(viewer).getByText(/The provider flagged/)).toBeInTheDocument()
    expect(within(viewer).queryByRole("button", { name: "app/models/user.rb new lines 1-1" })).not.toBeInTheDocument()
    const sidebar = screen.getByTestId("review-comments-panel")
    expect(await within(sidebar).findByText("Inspect this branch")).toBeInTheDocument()
    expect(within(sidebar).getByText("setQueryData").tagName).toBe("CODE")
    expect(within(sidebar).getByText("ordering").tagName).toBe("STRONG")
    expect(within(sidebar).queryByText(/`setQueryData`/)).not.toBeInTheDocument()
    expect(screen.getByText("Open notes: 1")).toBeInTheDocument()
    expect(screen.getByText("0 acknowledged")).toBeInTheDocument()
    expect(screen.queryByText("0 handled")).not.toBeInTheDocument()
    expect(screen.getByText("1 open, 0 acknowledged (0 acknowledged directly, 0 discussed, 0 user-commented), 0 dismissed.")).toBeInTheDocument()
    expect(screen.getByText("Flagged")).toBeInTheDocument()
    expect(screen.getByText("Acknowledged")).toBeInTheDocument()
    const highlightedRow = screen.getByRole("row", { name: /\bnew\b/ })
    expect(highlightedRow).toHaveClass("bg-warning-bg/35")
    const riskMetric = within(highlightedRow).getByTitle("1 open review-note obligation")
    expect(riskMetric).toHaveAttribute("data-diff-metric-id", "cognitive_review.risk")
    expect(riskMetric).toHaveClass("bg-danger")

    expect(screen.queryByRole("button", { name: "View range" })).not.toBeInTheDocument()
    const noteCard = within(sidebar).getByRole("article")
    const rangeButton = within(sidebar).getByText("app/models/user.rb new lines 1-1")
    expect(rangeButton).toHaveClass("max-w-full", "whitespace-normal", "break-all")
    const highlightedGutter = () => document.querySelector('[data-diff-review-annotation-ids~="cognitive_review_note:7"] td.ring-warning-border')

    fireEvent.mouseEnter(noteCard)
    await waitFor(() => {
      expect(highlightedGutter()).toBeInTheDocument()
    })
    fireEvent.focus(rangeButton)
    fireEvent.mouseLeave(noteCard)
    expect(highlightedGutter()).toBeInTheDocument()
    fireEvent.blur(rangeButton, { relatedTarget: null })
    await waitFor(() => {
      expect(highlightedGutter()).not.toBeInTheDocument()
    })

    fireEvent.focus(rangeButton)
    await waitFor(() => {
      expect(highlightedGutter()).toBeInTheDocument()
    })
    fireEvent.mouseEnter(noteCard)
    fireEvent.blur(rangeButton, { relatedTarget: null })
    expect(highlightedGutter()).toBeInTheDocument()
    fireEvent.mouseLeave(noteCard)
    await waitFor(() => {
      expect(highlightedGutter()).not.toBeInTheDocument()
    })

    const scroll = vi.mocked(HTMLElement.prototype.scrollIntoView)
    scroll.mockClear()
    fireEvent.click(rangeButton)
    await waitFor(() => expect(scroll.mock.contexts.some((target) => target instanceof HTMLElement && target.contains(highlightedRow))).toBe(true))

    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayloadWithReviewNotes({ state: "acknowledged" }))

    fireEvent.click(within(sidebar).getByRole("button", { name: "Acknowledge" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/42/review_notes/7/acknowledge", expect.objectContaining({ method: "POST" }))
    })
    expect(await screen.findByText("Open notes: 0")).toBeVisible()
    expect(within(sidebar).queryByRole("button", { name: "Acknowledge" })).not.toBeInTheDocument()
  })

  it("creates a normal diff review comment with Review Note provenance from a note feedback reply", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue({
      ok: true,
      headers: new Headers({ "content-type": "application/json" }),
      json: async () =>
        commentsPayload([
          comment({
            id: 11,
            diff_review_version_id: 100,
            new_line: 3,
            body: "Please address the lifecycle risk.",
            context: {
              source: "review_note",
              review_note_id: 7,
              review_note_title: "Inspect this branch"
            }
          })
        ])
    } as Response)
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        review_annotations: {
          annotations: {},
          ranges: {},
          panels: [
            {
              id: "cognitive_review.summary",
              component: "cognitive_review/note_panel",
              props: {
                total: 1,
                notes: [
                  {
                    note_id: 7,
                    job_id: 42,
                    diff_review_version_id: 100,
                    path: "app/models/user.rb",
                    side: "new",
                    start_line: 1,
                    end_line: 3,
                    title: "Inspect this branch",
                    summary: "Branch state risk",
                    explanation: "The provider flagged this range.",
                    priority: "high",
                    confidence: 0.82,
                    reason_codes: ["state"],
                    open_unhandled: true
                  }
                ]
              }
            }
          ],
          actions: [],
          counts: []
        }
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    const sidebar = await screen.findByTestId("review-comments-panel")
    fireEvent.click(await within(sidebar).findByRole("button", { name: "Reply" }))
    expect(
      within(sidebar).getByText("Adds a draft review comment for this note. Use Submit Feedback in the sidebar to send selected comments to the agent.")
    ).toBeInTheDocument()
    fireEvent.change(within(sidebar).getByLabelText("Reply"), { target: { value: "Please address the lifecycle risk." } })
    fireEvent.click(within(sidebar).getByRole("button", { name: "Add comment" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/42/diff_review_comments", expect.objectContaining({ method: "POST" }))
    })
    const createCall = fetchSpy.mock.calls.find(([url, init]) => url === "/api/v1/app/jobs/42/diff_review_comments" && init?.method === "POST")
    const posted = JSON.parse(String((createCall?.[1] as RequestInit).body))
    expect(posted.diff_review_comment).toMatchObject({
      surface: "job_review_workspace",
      diff_review_version_id: 100,
      anchor_kind: "line",
      path: "app/models/user.rb",
      side: "right",
      new_line: 3,
      body: "Please address the lifecycle risk.",
      context: {
        source: "review_note",
        review_note_id: 7,
        review_note_title: "Inspect this branch",
        review_note_summary: "Branch state risk",
        review_note_explanation: "The provider flagged this range.",
        review_note_reason_codes: ["state"],
        review_note_priority: "high",
        review_note_confidence: 0.82,
        review_note_range: {
          path: "app/models/user.rb",
          side: "new",
          start_line: 1,
          end_line: 3
        }
      }
    })
    expect(within(sidebar).getByRole("button", { name: "Discuss" })).toBeInTheDocument()
  })

  it("opens a prompt dialog for first review-note discussion and does not post until submitted", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockReturnValue(new Promise(() => {}))
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayloadWithReviewNotes())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findAllByText("Inspect this branch")
    const sidebar = screen.getByTestId("review-comments-panel")
    const noteCard = within(sidebar).getByRole("article")
    fireEvent.click(within(noteCard).getByRole("button", { name: "Discuss" }))

    expect(await screen.findByRole("dialog", { name: "Discuss review note" })).toBeInTheDocument()
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/jobs/42/diff_review_comments", expect.objectContaining({ method: "POST" }))
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/jobs/42/review_notes/7/start_discussion", expect.objectContaining({ method: "POST" }))

    fireEvent.change(screen.getByLabelText("Initial prompt"), { target: { value: "Please inspect the lifecycle edge." } })
    fireEvent.click(screen.getByRole("button", { name: "Start discussion" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/jobs/42/review_notes/7/start_discussion",
        expect.objectContaining({
          body: JSON.stringify({ message: "Please inspect the lifecycle edge." }),
          method: "POST"
        })
      )
    })
    for (const action of await within(noteCard).findAllByRole("button", { name: "Opening..." })) expect(action).toBeDisabled()
    expect(within(noteCard).queryByRole("button", { name: "Acknowledge" })).not.toBeInTheDocument()
  })

  it("does not start review-note discussion when the prompt dialog is cancelled", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({}))
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayloadWithReviewNotes())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findAllByText("Inspect this branch")
    const sidebar = screen.getByTestId("review-comments-panel")
    const noteCard = within(sidebar).getByRole("article")
    fireEvent.click(within(noteCard).getByRole("button", { name: "Discuss" }))
    fireEvent.change(await screen.findByLabelText("Initial prompt"), { target: { value: "Do not send this." } })
    fireEvent.click(screen.getByRole("button", { name: "Cancel" }))

    expect(screen.queryByRole("dialog", { name: "Discuss review note" })).not.toBeInTheDocument()
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/jobs/42/diff_review_comments", expect.objectContaining({ method: "POST" }))
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/jobs/42/review_notes/7/start_discussion", expect.objectContaining({ method: "POST" }))
  })

  it("hides acknowledge while first review-note discussion is pending and keeps the typed prompt on error", async () => {
    const fetchSpy = vi.spyOn(window, "fetch")
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        review_annotations: {
          annotations: {},
          ranges: {
            "app/models/user.rb": [
              {
                id: "cognitive_review_note:7",
                component: "cognitive_review/note_marker",
                marker_component: "cognitive_review/note_marker",
                inline_component: "cognitive_review/note_panel",
                path: "app/models/user.rb",
                side: "new",
                start_line: 1,
                end_line: 1,
                title: "Inspect this branch",
                body: "The provider flagged this range.",
                tone: "success",
                props: {
                  note_id: 7,
                  job_id: 42,
                  path: "app/models/user.rb",
                  side: "new",
                  start_line: 1,
                  end_line: 1,
                  title: "Inspect this branch",
                  explanation: "The provider flagged this range.",
                  handled: true,
                  open_unhandled: false,
                  state: "acknowledged"
                }
              },
              {
                id: "cognitive_review_note:8",
                component: "cognitive_review/note_marker",
                marker_component: "cognitive_review/note_marker",
                inline_component: "cognitive_review/note_panel",
                path: "app/models/user.rb",
                side: "new",
                start_line: 1,
                end_line: 1,
                title: "Second acknowledged branch",
                body: "Another acknowledged note shares this range.",
                tone: "success",
                props: {
                  note_id: 8,
                  job_id: 42,
                  path: "app/models/user.rb",
                  side: "new",
                  start_line: 1,
                  end_line: 1,
                  title: "Second acknowledged branch",
                  explanation: "Another acknowledged note shares this range.",
                  handled: true,
                  open_unhandled: false,
                  state: "discussed"
                }
              }
            ]
          },
          panels: [
            {
              id: "cognitive_review.summary",
              component: "cognitive_review/note_panel",
              props: {
                total: 1,
                rollup: {
                  total_flagged_ranges: 2,
                  open_unhandled_count: 0,
                  acknowledged_count: 1,
                  discussed_count: 1,
                  user_commented_count: 0,
                  dismissed_count: 0,
                  handled_count: 2,
                  zero_note_state: false
                },
                notes: [
                  {
                    note_id: 7,
                    job_id: 42,
                    path: "app/models/user.rb",
                    side: "new",
                    start_line: 1,
                    end_line: 1,
                    title: "Inspect this branch",
                    explanation: "The provider flagged this range.",
                    handled: true,
                    open_unhandled: false,
                    state: "acknowledged"
                  },
                  {
                    note_id: 8,
                    job_id: 42,
                    path: "app/models/user.rb",
                    side: "new",
                    start_line: 1,
                    end_line: 1,
                    title: "Second acknowledged branch",
                    explanation: "Another acknowledged note shares this range.",
                    handled: true,
                    open_unhandled: false,
                    state: "discussed"
                  }
                ]
              }
            }
          ],
          actions: [],
          counts: [
            { id: "cognitive_review.total", label: "Flagged ranges", value: 2 },
            { id: "cognitive_review.open", label: "Open notes", value: 0, tone: "success" },
            { id: "cognitive_review.handled", label: "Acknowledged", value: 2, tone: "success" },
            { id: "cognitive_review.dismissed", label: "Dismissed", value: 0 }
          ]
        }
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findAllByText("Inspect this branch")
    await waitFor(() => expect(document.querySelectorAll('[data-cognitive-review-note-state="handled"]').length).toBeGreaterThan(0))
    expect(screen.getAllByText("Acknowledged").length).toBeGreaterThan(0)
    expect(screen.getAllByText("1 acknowledged review note").length).toBeGreaterThan(0)
    expect(screen.queryByText("1 open review note")).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Acknowledge" })).not.toBeInTheDocument()
    const handledRow = document.querySelector('[data-diff-review-annotation-ids~="cognitive_review_note:7"]')
    expect(handledRow).toHaveClass("bg-success-bg/30")
    const groupedMarker = (handledRow as HTMLElement).querySelector('[data-diff-review-annotation-marker="true"]') as HTMLElement
    expect(groupedMarker).toHaveTextContent("2")
    expect(groupedMarker).toHaveClass("bg-success-bg", "text-success-text", "ring-success-border")
    expect(groupedMarker).not.toHaveClass("bg-warning-bg", "text-warning-text", "ring-warning-border")

    fetchSpy.mockResolvedValueOnce(jsonResponse({ error: { message: "boom" } }, 500))
    const sidebar = screen.getByTestId("review-comments-panel")
    const firstAcknowledgedCard = within(sidebar)
      .getAllByRole("article")
      .find((card) => within(card).queryByText("Inspect this branch"))!
    fireEvent.click(within(firstAcknowledgedCard).getByRole("button", { name: "Discuss" }))
    fireEvent.change(await screen.findByLabelText("Initial prompt"), { target: { value: "Keep this prompt." } })
    fireEvent.click(screen.getByRole("button", { name: "Start discussion" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/42/review_notes/7/start_discussion", expect.objectContaining({ method: "POST" }))
    })
    expect(within(sidebar).queryByRole("button", { name: "Acknowledge" })).not.toBeInTheDocument()
    expect(await screen.findByRole("alert")).toHaveTextContent("boom")
    expect(screen.getByLabelText("Initial prompt")).toHaveValue("Keep this prompt.")
  })

  it("reopens an already-discussed review note without prompting for another message", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockReturnValue(new Promise(() => {}))
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayloadWithReviewNotes({ state: "discussed" }))
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findAllByText("Inspect this branch")
    const sidebar = screen.getByTestId("review-comments-panel")
    const noteCard = within(sidebar).getByRole("article")
    fireEvent.click(within(noteCard).getByRole("button", { name: "Discuss" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/42/review_notes/7/start_discussion", expect.objectContaining({ body: undefined, method: "POST" }))
    })
    expect(screen.queryByRole("dialog", { name: "Discuss review note" })).not.toBeInTheDocument()
  })

  it("renders every changed file's diff without an internal max-height and navigates via the changed-files popup", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Implementation review")
    expect(screen.getByText("new")).toBeInTheDocument()
    expect(screen.getByText("added")).toBeInTheDocument()
    expect(screen.getByTestId("agent-diff-viewer").querySelector(".max-h-\\[32rem\\]")).not.toBeInTheDocument()

    fireEvent.click(screen.getAllByRole("button", { name: "Browse changed files" })[0])
    expect(screen.getByText("Changed files")).toBeInTheDocument()

    const target = document.querySelector('[data-diff-file="app/models/run.rb"]') as HTMLElement
    const scrollSpy = vi.fn()
    target.scrollIntoView = scrollSpy

    fireEvent.click(screen.getByTitle("app/models/run.rb (+1 -0)"))

    expect(scrollSpy).toHaveBeenCalled()
    expect(screen.queryByText("Changed files")).not.toBeInTheDocument()
  })

  it("applies global review diff settings in the main review workspace", async () => {
    vi.mocked(fetchReviewDiffSettings).mockResolvedValue({
      review_diff_settings: {
        ...DEFAULT_REVIEW_DIFF_SETTINGS,
        desktop_view: "split",
        file_list: false
      }
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Implementation review")
    expect(screen.queryByRole("button", { name: "Browse changed files" })).not.toBeInTheDocument()
    await waitFor(() => expect(document.querySelector('[data-diff-split-row="true"]')).toBeInTheDocument())
  })

  it("opens review settings from the main review workspace", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Implementation review")
    expect(screen.getByText("2 files")).toBeInTheDocument()
    expect(screen.queryByText("2 changed files")).not.toBeInTheDocument()
    const settingsButton = screen.getByRole("button", { name: "Review settings" })
    expect(settingsButton).toHaveClass("h-9", "w-9", "shrink-0")

    fireEvent.click(settingsButton)

    const dialog = screen.getByRole("dialog", { name: "Review settings" })
    expect(dialog).toBeInTheDocument()
    expect(dialog).toHaveClass("max-h-[calc(100dvh-2rem)]", "overflow-y-auto")
    expect(screen.getByLabelText("Line wrapping")).toBeInTheDocument()
  })

  it("does not show the metric gutter selector when no metric candidates exist", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Implementation review")
    expect(screen.queryByLabelText("Metric gutter")).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Review settings" }))
    expect(screen.queryByLabelText("Metric gutter")).not.toBeInTheDocument()
    expect(screen.queryByTestId("diff-metric-gutter-cell")).not.toBeInTheDocument()
  })

  it("shows the metric gutter selector in review settings when review metrics are available", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayloadWithCognitiveReviewRisk())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Implementation review")
    expect(screen.queryByLabelText("Metric gutter")).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Review settings" }))
    const selector = screen.getByLabelText("Metric gutter")

    expect(selector).toHaveValue("cognitive_review.risk")
    expect(within(selector).getByRole("option", { name: "Off" })).toBeInTheDocument()
    expect(within(selector).getByRole("option", { name: "Review-note risk" })).toBeInTheDocument()
    expect(within(screen.getByRole("row", { name: /\bnew\b/ })).getByTitle("1 open review-note obligation")).toHaveClass("bg-danger")
  })

  it("shows PR coverage in the metric gutter selector when coverage annotations are available", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue({
      ok: true,
      headers: new Headers({ "content-type": "application/json" }),
      json: async () => ({
        review_diff_settings: {
          ...DEFAULT_REVIEW_DIFF_SETTINGS,
          metric_gutter: "coverage.pr"
        }
      })
    } as Response)
    vi.mocked(fetchReviewDiffSettings).mockResolvedValue({ review_diff_settings: { ...DEFAULT_REVIEW_DIFF_SETTINGS, metric_gutter: "off" } })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayloadWithCoverageAnnotations())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Implementation review")
    fireEvent.click(screen.getByRole("button", { name: "Review settings" }))
    const selector = screen.getByLabelText("Metric gutter")
    const coveredRow = screen.getByRole("row", { name: /\bnew\b/ })
    const uncoveredRow = screen.getByRole("row", { name: /\badded\b/ })

    expect(selector).toHaveValue("off")
    expect(within(selector).getByRole("option", { name: "PR coverage" })).toBeInTheDocument()
    expect(screen.queryByTestId("diff-metric-gutter-cell")).not.toBeInTheDocument()

    fireEvent.change(selector, { target: { value: "coverage.pr" } })

    await waitFor(() => expect(within(coveredRow).getByTitle("Changed line covered by tests")).toHaveClass("bg-success"))
    expect(within(uncoveredRow).getByTitle("Changed line not covered by tests")).toHaveClass("bg-danger")
    expect(fetchSpy).toHaveBeenCalledWith(
      "/api/v1/app/review_diff_settings",
      expect.objectContaining({
        method: "PATCH",
        body: JSON.stringify({ review_diff_settings: { metric_gutter: "coverage.pr" } })
      })
    )
  })

  it("hides the metric gutter when disabled from the selector", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue({
      ok: true,
      headers: new Headers({ "content-type": "application/json" }),
      json: async () => ({
        review_diff_settings: {
          ...DEFAULT_REVIEW_DIFF_SETTINGS,
          metric_gutter: "off"
        }
      })
    } as Response)
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayloadWithCognitiveReviewRisk())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Implementation review")
    expect(screen.getAllByTestId("diff-metric-gutter-cell").length).toBeGreaterThan(0)

    fireEvent.click(screen.getByRole("button", { name: "Review settings" }))
    fireEvent.change(screen.getByLabelText("Metric gutter"), { target: { value: "off" } })

    await waitFor(() => expect(screen.queryByTestId("diff-metric-gutter-cell")).not.toBeInTheDocument())
    expect(fetchSpy).toHaveBeenCalledWith(
      "/api/v1/app/review_diff_settings",
      expect.objectContaining({
        method: "PATCH",
        body: JSON.stringify({ review_diff_settings: { metric_gutter: "off" } })
      })
    )
  })

  it("toggles the selected metric gutter with a keyboard shortcut and lists it in help", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async (_url, init) => {
      const parsed = JSON.parse(String((init as RequestInit).body))
      return {
        ok: true,
        headers: new Headers({ "content-type": "application/json" }),
        json: async () => ({
          review_diff_settings: {
            ...DEFAULT_REVIEW_DIFF_SETTINGS,
            ...parsed.review_diff_settings
          }
        })
      } as Response
    })
    vi.mocked(fetchReviewDiffSettings).mockResolvedValue({ review_diff_settings: { ...DEFAULT_REVIEW_DIFF_SETTINGS, metric_gutter: "coverage.pr" } })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayloadWithCoverageAnnotations())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    function Harness({ helpOpen }: { helpOpen: boolean }) {
      return (
        <ShortcutsProvider>
          <QueryClientProvider client={client}>
            <ReviewWorkspace payload={jobPayload()} />
            <ShortcutsHelpModal onClose={() => {}} open={helpOpen} />
          </QueryClientProvider>
        </ShortcutsProvider>
      )
    }

    const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
    const { rerender } = render(<Harness helpOpen={false} />)

    await screen.findByText("Implementation review")
    expect(within(screen.getByRole("row", { name: /\bnew\b/ })).getByTitle("Changed line covered by tests")).toBeInTheDocument()

    fireEvent.keyDown(window, { altKey: true, shiftKey: true, key: "G" })

    await waitFor(() => expect(screen.queryByTestId("diff-metric-gutter-cell")).not.toBeInTheDocument())

    fireEvent.keyDown(window, { altKey: true, shiftKey: true, key: "G" })

    await waitFor(() => expect(within(screen.getByRole("row", { name: /\bnew\b/ })).getByTitle("Changed line covered by tests")).toBeInTheDocument())

    rerender(<Harness helpOpen />)

    const dialog = screen.getByRole("dialog", { name: "Keyboard shortcuts" })
    expect(within(dialog).getByText("Toggle metric gutter")).toBeInTheDocument()
    expect(within(dialog).getByText("Alt + Shift + G")).toBeInTheDocument()
  })

  it("persists review diff shortcut changes and applies them to the visible diff immediately", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue({
      ok: true,
      headers: new Headers({ "content-type": "application/json" }),
      json: async () => ({
        review_diff_settings: {
          ...DEFAULT_REVIEW_DIFF_SETTINGS,
          line_wrapping: "wrap"
        }
      })
    } as Response)
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    const { client } = renderWorkspace()

    await screen.findByText("Implementation review")
    for (const file of screen.getAllByTestId("diff-file-scroll")) expect(file).toHaveClass("overflow-x-scroll")

    fireEvent.keyDown(window, { altKey: true, shiftKey: true, key: "W" })

    await waitFor(() => {
      for (const file of screen.getAllByTestId("diff-file-scroll")) expect(file).toHaveClass("overflow-x-hidden")
    })
    await waitFor(() =>
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/review_diff_settings",
        expect.objectContaining({
          method: "PATCH",
          body: JSON.stringify({ review_diff_settings: { line_wrapping: "wrap" } })
        })
      )
    )
    expect(client.getQueryData(["review_diff_settings"])).toMatchObject({
      review_diff_settings: expect.objectContaining({ line_wrapping: "wrap" })
    })
  })

  it("cycles split/unified view and exposes review shortcuts in the help modal", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue({
      ok: true,
      headers: new Headers({ "content-type": "application/json" }),
      json: async () => ({
        review_diff_settings: {
          ...DEFAULT_REVIEW_DIFF_SETTINGS,
          desktop_view: "split"
        }
      })
    } as Response)
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    function Harness({ helpOpen }: { helpOpen: boolean }) {
      return (
        <ShortcutsProvider>
          <QueryClientProvider client={client}>
            <ReviewWorkspace payload={jobPayload()} />
            <ShortcutsHelpModal onClose={() => {}} open={helpOpen} />
          </QueryClientProvider>
        </ShortcutsProvider>
      )
    }

    const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
    const { rerender } = render(<Harness helpOpen={false} />)

    await screen.findByText("Implementation review")
    fireEvent.keyDown(window, { altKey: true, shiftKey: true, key: "V" })

    await waitFor(() => expect(document.querySelector('[data-review-diff-view="split"]')).toBeInTheDocument())

    rerender(<Harness helpOpen />)

    const dialog = screen.getByRole("dialog", { name: "Keyboard shortcuts" })
    expect(within(dialog).getByText("Review diff")).toBeInTheDocument()
    expect(within(dialog).getByText("Toggle line wrapping")).toBeInTheDocument()
    expect(within(dialog).getByText("Cycle unified/split view")).toBeInTheDocument()
    expect(within(dialog).getByText("Toggle syntax highlighting")).toBeInTheDocument()
    expect(within(dialog).getByText("Cycle whitespace display")).toBeInTheDocument()
    expect(within(dialog).getByText("Alt + Shift + W")).toBeInTheDocument()
  })

  it("does not render a pending-feedback pill in the summary header", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    const heading = await screen.findByText("Implementation review")
    const header = heading.closest("section") as HTMLElement
    expect(within(header).queryByText(/pending/i)).not.toBeInTheDocument()
  })

  it("never wraps the diff viewer in an ancestor whose overflow captures vertical stickiness", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    const diffViewer = await screen.findByTestId("agent-diff-viewer")
    for (let ancestor = diffViewer.parentElement; ancestor && ancestor !== document.body; ancestor = ancestor.parentElement) {
      // Any non-visible overflow on either axis can make CSS compute the other
      // axis to auto. `clip` is the deliberate exception: unlike `hidden`, it
      // clips without establishing a scroll container.
      expect(ancestor.className).not.toMatch(/\boverflow-(?:hidden|auto|scroll|x-(?:hidden|auto|scroll)|y-(?:hidden|auto|scroll))\b/)
    }
  })

  it("renders before/after image thumbnails for a patch-less image file instead of the generic placeholder", async () => {
    const payload = sourceDiffPayload()
    vi.mocked(fetchJobSourceDiff).mockResolvedValue({
      ...payload,
      files: [...payload.files, { additions: 0, deletions: 0, is_image: true, patch: null, path: "app/assets/images/logo.png", status: "modified" }]
    })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Implementation review")
    expect(screen.getByRole("img", { name: "Before: app/assets/images/logo.png" })).toHaveAttribute(
      "src",
      "/api/v1/app/jobs/42/source_image?ref=base-sha&path=app%2Fassets%2Fimages%2Flogo.png"
    )
    expect(screen.getByRole("img", { name: "After: app/assets/images/logo.png" })).toHaveAttribute(
      "src",
      "/api/v1/app/jobs/42/source_image?ref=head-sha&path=app%2Fassets%2Fimages%2Flogo.png"
    )
  })

  it("starts review artifacts collapsed and expands them on demand", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Review artifacts")
    expect(screen.queryByText("Review the diff")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Show" }))
    expect(screen.getByText("Review the diff")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Hide" }))
    expect(screen.queryByText("Review the diff")).not.toBeInTheDocument()
  })

  it("includes skipped security review findings in review artifacts", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace({
      ...jobPayload(),
      workflows: [{ artifacts: { security_review_iterations: [{ iteration: 1, verdict: "skipped", critique: "No capable reviewer." }] } }]
    } as unknown as JobDetailPayload)

    await screen.findByText("Review artifacts")
    fireEvent.click(screen.getByRole("button", { name: "Show" }))
    expect(screen.getByText("Security review 1: skipped - No capable reviewer.")).toBeInTheDocument()
  })

  it("renders typed artifacts inline instead of a bare renderer_type label", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace({
      ...jobPayload(),
      typed_artifacts: [
        {
          type: "rails_migration_diff",
          title: "Migration: add_name_to_users",
          payload: { headers: ["Column", "Type"], rows: [["name", "string"]] },
          created_at: "2026-01-01T00:00:00Z",
          renderer_type: "data_table"
        }
      ]
    })

    await screen.findByText("Review artifacts")
    fireEvent.click(screen.getByRole("button", { name: "Show" }))

    expect(screen.getByText("Migration: add_name_to_users")).toBeInTheDocument()
    expect(screen.getByText("Column")).toBeInTheDocument()
    expect(screen.getByText("name")).toBeInTheDocument()
    expect(screen.queryByText("data_table")).not.toBeInTheDocument()
    expect(screen.queryByLabelText("Artifact")).not.toBeInTheDocument()
  })

  it("keeps submitted visual-review screenshots out of Review artifacts without hiding unrelated image artifacts", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace({
      ...jobPayload(),
      typed_artifacts: [
        {
          type: "visual_review_dashboard_run_5_1",
          title: "Submitted dashboard screenshot",
          payload: {
            image_url: "/api/v1/app/workflows/9/visual_artifact?type=visual_review_dashboard_run_5_1",
            run_id: 5,
            page: { path: "/dashboard", title: "Dashboard" }
          },
          created_at: "2026-01-01T00:00:00Z",
          renderer_type: "image_diff",
          run_id: 5
        },
        {
          type: "security_review_findings",
          title: "Security findings",
          payload: { headers: ["Finding"], rows: [["No findings"]] },
          created_at: "2026-01-02T00:00:00Z",
          renderer_type: "data_table"
        },
        {
          type: "visual_diff_baseline_screenshot_run_5_1",
          title: "Visual diff baseline",
          payload: { image_url: "/api/v1/app/workflows/9/visual_artifact?type=visual_diff_baseline_screenshot_run_5_1" },
          created_at: "2026-01-01T00:00:00Z",
          renderer_type: "image_diff"
        }
      ],
      visual_evidence: {
        captured_count: 1,
        submitted_count: 1,
        screenshots: [
          {
            id: "evidence-1",
            workflow_id: 9,
            run_id: 5,
            sequence: 1,
            status: "submitted",
            captured_at: "2026-01-01T00:00:00Z",
            page: { path: "/dashboard", title: "Dashboard" },
            viewport: { width: 1440, height: 900 },
            submission_failed: false,
            original_url: "/api/v1/app/jobs/42/visual_evidence/evidence-1",
            thumbnail_url: "/api/v1/app/jobs/42/visual_evidence/evidence-1/thumbnail"
          }
        ]
      }
    })

    await screen.findByText("Review artifacts")
    expect(screen.getByRole("img", { name: "Dashboard" })).toHaveAttribute("src", "/api/v1/app/jobs/42/visual_evidence/evidence-1/thumbnail")

    expect(screen.getByRole("img", { name: "Visual diff baseline" })).toHaveAttribute(
      "src",
      "/api/v1/app/workflows/9/visual_artifact?type=visual_diff_baseline_screenshot_run_5_1"
    )

    fireEvent.click(screen.getByRole("button", { name: "Show" }))
    expect(screen.getByText("Security findings")).toBeInTheDocument()
    expect(screen.queryByLabelText("Artifact")).not.toBeInTheDocument()
    expect(screen.queryByText("Submitted dashboard screenshot")).not.toBeInTheDocument()
    expect(screen.getAllByRole("img", { name: "Dashboard" })).toHaveLength(1)
  })

  it("omits Visual evidence entirely when there are no captures or visual artifacts", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace({
      ...jobPayload(),
      typed_artifacts: [
        { type: "notes", title: "Table", payload: { headers: ["A"], rows: [["b"]] }, created_at: "2026-01-01T00:00:00Z", renderer_type: "data_table" }
      ],
      visual_evidence: { captured_count: 0, submitted_count: 0, screenshots: [] }
    })

    await screen.findByText("Review artifacts")
    expect(screen.queryByText("Visual evidence")).not.toBeInTheDocument()
    expect(screen.queryByText("No screenshots captured.")).not.toBeInTheDocument()
  })

  it("renders an explicit empty visual-evidence state for a focused workspace", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace(
      { ...jobPayload(), typed_artifacts: [], visual_evidence: { captured_count: 0, submitted_count: 0, screenshots: [] } },
      { showEmptyVisualEvidence: true }
    )

    expect(await screen.findByText("No visual evidence was captured for this Job.")).toBeInTheDocument()
  })

  it("renders ordinary image_diff artifacts in Visual evidence and leaves Review artifacts without visual renderers", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace({
      ...jobPayload(),
      typed_artifacts: [
        {
          type: "repro_screenshot",
          title: "Repro screenshot",
          payload: { image_url: "/repro.png" },
          created_at: "2026-01-01T00:00:00Z",
          renderer_type: "image_diff"
        },
        { type: "notes", title: "Findings table", payload: { headers: ["A"], rows: [["b"]] }, created_at: "2026-01-02T00:00:00Z", renderer_type: "data_table" }
      ],
      visual_evidence: { captured_count: 0, submitted_count: 0, screenshots: [] }
    })

    await screen.findByText("Visual evidence")
    expect(screen.getByRole("img", { name: "Repro screenshot" })).toHaveAttribute("src", "/repro.png")
    expect(screen.queryByText("No screenshots captured.")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Show" }))
    expect(screen.getByText("Findings table")).toBeInTheDocument()
    expect(screen.getAllByText("Repro screenshot")).toHaveLength(1)
    expect(screen.queryByLabelText("Artifact")).not.toBeInTheDocument()
  })

  it("keeps curated and retained gallery captures behind the toggle", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))
    const shot = (id: string, status: "draft" | "submitted", title: string) => ({
      id,
      workflow_id: 9,
      run_id: 5,
      sequence: 1,
      status,
      captured_at: "2026-01-01T00:00:00Z",
      page: { path: `/${id}`, title },
      viewport: { width: 1440, height: 900 },
      submission_failed: false,
      original_url: `/api/v1/app/jobs/42/visual_evidence/${id}`,
      thumbnail_url: `/api/v1/app/jobs/42/visual_evidence/${id}/thumbnail`
    })

    renderWorkspace({
      ...jobPayload(),
      typed_artifacts: [],
      visual_evidence: { captured_count: 2, submitted_count: 1, screenshots: [shot("a", "submitted", "Curated"), shot("b", "draft", "Retained")] }
    })

    await screen.findByText("Visual evidence")
    expect(screen.getByRole("img", { name: "Curated" })).toBeInTheDocument()
    expect(screen.queryByRole("img", { name: "Retained" })).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Show all captured" }))
    expect(screen.getByRole("img", { name: "Retained" })).toBeInTheDocument()
  })

  it("opens canonical visual evidence in response to external navigation", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))
    const screenshot = (id: string, title: string) => ({
      id,
      workflow_id: 9,
      run_id: 5,
      sequence: 1,
      status: "submitted" as const,
      captured_at: "2026-01-01T00:00:00Z",
      page: { path: `/${id}`, title },
      viewport: { width: 1440, height: 900 },
      submission_failed: false,
      original_url: `/${id}.png`,
      thumbnail_url: `/${id}-thumbnail.png`
    })

    renderWorkspace(
      {
        ...jobPayload(),
        typed_artifacts: [],
        visual_evidence: {
          captured_count: 2,
          submitted_count: 2,
          screenshots: [screenshot("first", "First capture"), screenshot("second", "Second capture")]
        }
      },
      { visualEvidenceNavigation: { direction: 1, sequence: 1 } }
    )

    let dialog = await screen.findByRole("dialog", { name: "Preview of First capture" })
    fireEvent.click(within(dialog).getByRole("button", { name: "Next evidence" }))
    dialog = await screen.findByRole("dialog", { name: "Preview of Second capture" })
    fireEvent.click(within(dialog).getByRole("button", { name: "Previous evidence" }))
    expect(await screen.findByRole("dialog", { name: "Preview of First capture" })).toBeInTheDocument()
  })

  it("shows before/after comparisons in Visual evidence instead of Review artifacts", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace({
      ...jobPayload(),
      typed_artifacts: [
        {
          type: "visual_diff_comparison",
          title: "Before/after visual comparison",
          payload: {
            pairs: [
              {
                title: "Dashboard",
                before: { image_url: "/before.png", title: "Dashboard before" },
                after: { image_url: "/after.png", title: "Dashboard after" }
              }
            ]
          },
          created_at: "2026-01-01T00:00:00Z",
          renderer_type: "before_after_visual_diff"
        }
      ],
      visual_evidence: { captured_count: 0, submitted_count: 0, screenshots: [] }
    })

    await screen.findByText("Visual evidence")
    expect(screen.getByText("Before/after visual comparison")).toBeInTheDocument()
    expect(screen.getByRole("img", { name: "Before: Dashboard before" })).toHaveAttribute("src", "/before.png")
    expect(screen.getByRole("img", { name: "After: Dashboard after" })).toHaveAttribute("src", "/after.png")

    fireEvent.click(screen.getByRole("button", { name: "Show" }))
    expect(screen.getAllByText("Before/after visual comparison")).toHaveLength(1)
  })

  it("defaults multiple matching review artifacts to the latest artifact instead of expanding every body", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace({
      ...jobPayload(),
      typed_artifacts: [
        {
          type: "rails_migration_diff",
          title: "Older migration artifact",
          payload: { headers: ["Column"], rows: [["older-body"]] },
          created_at: "2026-01-01T00:00:00Z",
          renderer_type: "data_table",
          workflow_id: 10,
          run_id: 10,
          step_id: 10,
          head_sha: "head-sha",
          diff_review_version_id: 100
        },
        {
          type: "rails_migration_diff",
          title: "Latest migration artifact",
          payload: { headers: ["Column"], rows: [["latest-body"]] },
          created_at: "2026-01-02T00:00:00Z",
          renderer_type: "data_table",
          workflow_id: 11,
          run_id: 11,
          step_id: 11,
          head_sha: "head-sha",
          diff_review_version_id: 100
        }
      ]
    })

    await screen.findByText("Review artifacts")
    fireEvent.click(screen.getByRole("button", { name: "Show" }))

    expect(screen.getByLabelText("Artifact")).toBeInTheDocument()
    expect(screen.getByText("Latest migration artifact")).toBeInTheDocument()
    expect(screen.getByText("latest-body")).toBeInTheDocument()
    expect(screen.queryByText("older-body")).not.toBeInTheDocument()
  })

  it("lets reviewers choose an older artifact for the current diff selection", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace({
      ...jobPayload(),
      typed_artifacts: [
        {
          type: "rails_migration_diff",
          title: "Older migration artifact",
          payload: { headers: ["Column"], rows: [["older-body"]] },
          created_at: "2026-01-01T00:00:00Z",
          renderer_type: "data_table",
          workflow_id: 10,
          run_id: 10,
          step_id: 10,
          head_sha: "head-sha",
          diff_review_version_id: 100
        },
        {
          type: "rails_migration_diff",
          title: "Latest migration artifact",
          payload: { headers: ["Column"], rows: [["latest-body"]] },
          created_at: "2026-01-02T00:00:00Z",
          renderer_type: "data_table",
          workflow_id: 11,
          run_id: 11,
          step_id: 11,
          head_sha: "head-sha",
          diff_review_version_id: 100
        }
      ]
    })

    await screen.findByText("Review artifacts")
    fireEvent.click(screen.getByRole("button", { name: "Show" }))

    const selector = screen.getByLabelText("Artifact") as HTMLSelectElement
    const olderOption = within(selector).getByRole("option", { name: /Older migration artifact/ }) as HTMLOptionElement
    fireEvent.change(selector, { target: { value: olderOption.value } })

    expect(screen.getByText("Older migration artifact")).toBeInTheDocument()
    expect(screen.getByText("older-body")).toBeInTheDocument()
    expect(screen.queryByText("latest-body")).not.toBeInTheDocument()
  })

  it("labels a version-matched review artifact with version, workflow/run, trigger kind, iteration, and sha range", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace({
      ...jobPayload(),
      typed_artifacts: [
        {
          type: "structured_review_report_run_5_1",
          title: "Homepage after fix",
          payload: { headers: ["Finding"], rows: [["Rendering verified"]], iteration: 2 },
          created_at: "2026-01-01T00:00:00Z",
          renderer_type: "data_table",
          workflow_id: 12,
          run_id: 5,
          step_id: 55,
          trigger_kind: "chat_feedback",
          base_sha: "abcdef1234567",
          head_sha: "head-sha",
          diff_review_version_id: 100
        }
      ]
    })

    await screen.findByText("Review artifacts")
    fireEvent.click(screen.getByRole("button", { name: "Show" }))

    expect(screen.getByText("Homepage after fix")).toBeInTheDocument()
    const provenance = screen.getByText(/Workflow 12/)
    expect(provenance).toHaveTextContent("Version 1")
    expect(provenance).toHaveTextContent("Workflow 12")
    expect(provenance).toHaveTextContent("Run 5")
    expect(provenance).toHaveTextContent("chat_feedback")
    expect(provenance).toHaveTextContent("Iteration 2")
    expect(provenance).toHaveTextContent("abcdef1 → head-sh")
    expect(screen.queryByText("Unversioned")).not.toBeInTheDocument()
  })

  it("shows a provenance-less artifact as unversioned instead of hiding it", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace({
      ...jobPayload(),
      typed_artifacts: [
        {
          type: "rails_schema_erd",
          title: "Schema ERD",
          payload: { tables: [] },
          created_at: "2026-01-01T00:00:00Z",
          renderer_type: "erd_diagram"
        }
      ]
    })

    await screen.findByText("Review artifacts")
    fireEvent.click(screen.getByRole("button", { name: "Show" }))

    expect(screen.getByText("Schema ERD")).toBeInTheDocument()
    expect(screen.getByText("Unversioned")).toBeInTheDocument()
  })

  it("filters out artifacts tied to a different diff review version while keeping unversioned ones selectable", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        version: version({ id: 100 }),
        versions: [version({ id: 100 }), version({ id: 200, version_index: 2, label: "Chat feedback #1" })]
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace({
      ...jobPayload(),
      typed_artifacts: [
        {
          type: "structured_review_report_run_5_1",
          title: "Matches selected version",
          payload: { headers: ["Finding"], rows: [["Matched report body"]] },
          created_at: "2026-01-01T00:00:00Z",
          renderer_type: "data_table",
          run_id: 5,
          head_sha: "head-sha",
          diff_review_version_id: 100
        },
        {
          type: "structured_review_report_run_9_1",
          title: "From a later round",
          payload: { headers: ["Finding"], rows: [["Later report body"]] },
          created_at: "2026-01-02T00:00:00Z",
          renderer_type: "data_table",
          run_id: 9,
          head_sha: "other-head-sha",
          diff_review_version_id: 200
        },
        {
          type: "rails_schema_erd",
          title: "No provenance at all",
          payload: {},
          created_at: "2026-01-03T00:00:00Z",
          renderer_type: "erd_diagram"
        }
      ]
    })

    await screen.findByText("Review artifacts")
    fireEvent.click(screen.getByRole("button", { name: "Show" }))

    expect(screen.getByText("No provenance at all")).toBeInTheDocument()
    expect(screen.getByText("Unversioned")).toBeInTheDocument()
    expect(screen.queryByText("From a later round")).not.toBeInTheDocument()
    const selector = screen.getByLabelText("Artifact") as HTMLSelectElement
    const matchingOption = within(selector).getByRole("option", { name: /Matches selected version/ }) as HTMLOptionElement
    fireEvent.change(selector, { target: { value: matchingOption.value } })

    expect(screen.getByText("Matches selected version")).toBeInTheDocument()
  })

  it("shows artifacts from every workflow and head for All changes", async () => {
    const initialVersion = version({ id: 100, version_index: 1, label: "Initial implementation", head_sha: "first-head" })
    const repairVersion = version({
      id: 200,
      version_index: 2,
      base_sha: "first-head",
      head_sha: "all-changes-head",
      label: "Repair",
      run_id: 22
    })
    const allChangesVersion = version({
      id: 500,
      version_index: 3,
      base_sha: "base-sha",
      head_sha: "all-changes-head",
      label: "All changes",
      reason: "source_diff",
      metadata: { range_kind: "all_changes" }
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        head_sha: "all-changes-head",
        version: allChangesVersion,
        versions: [initialVersion, repairVersion, allChangesVersion]
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([], 500))

    renderWorkspace({
      ...jobPayload(),
      typed_artifacts: [
        {
          type: "rails_migration_diff",
          title: "Current head artifact",
          payload: { headers: ["Column"], rows: [["current-head-body"]] },
          created_at: "2026-01-04T00:00:00Z",
          renderer_type: "data_table",
          run_id: 33,
          head_sha: "all-changes-head",
          diff_review_version_id: 500
        },
        {
          type: "rails_migration_diff",
          title: "Repair artifact",
          payload: { headers: ["Column"], rows: [["repair-body"]] },
          created_at: "2026-01-03T00:00:00Z",
          renderer_type: "data_table",
          run_id: 22,
          head_sha: "all-changes-head",
          diff_review_version_id: 200
        },
        {
          type: "rails_migration_diff",
          title: "Initial implementation artifact",
          payload: { headers: ["Column"], rows: [["initial-body"]] },
          created_at: "2026-01-02T00:00:00Z",
          renderer_type: "data_table",
          run_id: 9,
          head_sha: "first-head",
          diff_review_version_id: 100
        },
        {
          type: "rails_schema_erd",
          title: "Unversioned artifact",
          payload: { tables: [] },
          created_at: "2026-01-05T00:00:00Z",
          renderer_type: "erd_diagram"
        }
      ]
    })

    await screen.findByText("Review artifacts")
    expect(screen.getByLabelText("Version")).toHaveTextContent("All changes")
    fireEvent.click(screen.getByRole("button", { name: "Show" }))

    expect(screen.getByText("Review the diff")).toBeInTheDocument()
    expect(screen.getByText("Unversioned")).toBeInTheDocument()

    const artifactSelector = screen.getByLabelText("Artifact") as HTMLSelectElement
    const artifactOptions = within(artifactSelector).getAllByRole("option")
    expect(artifactOptions.map((option) => option.textContent)).toEqual([
      expect.stringContaining("Unversioned artifact"),
      expect.stringContaining("Current head artifact"),
      expect.stringContaining("Repair artifact"),
      expect.stringContaining("Initial implementation artifact")
    ])
    expect(artifactSelector.selectedIndex).toBe(0)
    expect(screen.queryByText("No artifacts for the selected version.")).not.toBeInTheDocument()
  })

  it("resets artifact selection to the latest artifact when the diff version changes", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        version: version({ id: 100, version_index: 1, label: "Initial implementation", run_id: 11 }),
        versions: [
          version({ id: 100, version_index: 1, label: "Initial implementation", run_id: 11 }),
          version({ id: 200, version_index: 2, label: "Repair", run_id: 22, head_sha: "repair-head-sha" })
        ]
      })
    )
    vi.mocked(fetchDiffReviewVersion).mockResolvedValue({
      ...version({ id: 200, version_index: 2, label: "Repair", run_id: 22, head_sha: "repair-head-sha" }),
      job_id: 42,
      default_ref: "main",
      diff_error: null,
      files: sourceDiffPayload().files
    })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace({
      ...jobPayload(),
      typed_artifacts: [
        {
          type: "rails_migration_diff",
          title: "Older initial artifact",
          payload: { headers: ["Column"], rows: [["older-initial-body"]] },
          created_at: "2026-01-01T00:00:00Z",
          renderer_type: "data_table",
          run_id: 10,
          head_sha: "head-sha",
          diff_review_version_id: 100
        },
        {
          type: "rails_migration_diff",
          title: "Latest initial artifact",
          payload: { headers: ["Column"], rows: [["latest-initial-body"]] },
          created_at: "2026-01-02T00:00:00Z",
          renderer_type: "data_table",
          run_id: 11,
          head_sha: "head-sha",
          diff_review_version_id: 100
        },
        {
          type: "rails_migration_diff",
          title: "Older repair artifact",
          payload: { headers: ["Column"], rows: [["older-repair-body"]] },
          created_at: "2026-01-03T00:00:00Z",
          renderer_type: "data_table",
          run_id: 20,
          head_sha: "repair-head-sha",
          diff_review_version_id: 200
        },
        {
          type: "rails_migration_diff",
          title: "Latest repair artifact",
          payload: { headers: ["Column"], rows: [["latest-repair-body"]] },
          created_at: "2026-01-04T00:00:00Z",
          renderer_type: "data_table",
          run_id: 21,
          head_sha: "repair-head-sha",
          diff_review_version_id: 200
        }
      ]
    })

    await screen.findByText("Review artifacts")
    fireEvent.click(screen.getByRole("button", { name: "Show" }))

    const artifactSelector = screen.getByLabelText("Artifact") as HTMLSelectElement
    const olderInitial = within(artifactSelector).getByRole("option", { name: /Older initial artifact/ }) as HTMLOptionElement
    fireEvent.change(artifactSelector, { target: { value: olderInitial.value } })
    expect(screen.getByText("older-initial-body")).toBeInTheDocument()

    fireEvent.click(screen.getByLabelText("Version"))
    fireEvent.click(within(screen.getByRole("listbox", { name: "Version" })).getByRole("button", { name: "v2 RUN-22" }))
    fireEvent.click(await screen.findByRole("button", { name: "Show" }))

    await waitFor(() => expect(screen.getByText("latest-repair-body")).toBeInTheDocument())
    expect(screen.getByText("Latest repair artifact")).toBeInTheDocument()
    expect(screen.queryByText("older-repair-body")).not.toBeInTheDocument()
    expect(screen.queryByText("older-initial-body")).not.toBeInTheDocument()
  })

  it("creates a whole-review comment from the permanent comment form", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))
    const writes = captureReviewWrites(
      commentsPayload([comment({ anchor_kind: "review", path: null, side: null, new_line: null, anchor_key: "review", body: "Looks great overall." })])
    )

    renderWorkspace()

    expect(screen.queryByRole("button", { name: "Comment on this review" })).not.toBeInTheDocument()
    const commentButton = await screen.findByRole("button", { name: "Comment" })
    expect(commentButton).toBeDisabled()

    fireEvent.change(screen.getByLabelText("Whole-review comment"), { target: { value: "Looks great overall." } })
    expect(commentButton).not.toBeDisabled()
    fireEvent.click(commentButton)

    await waitFor(() => {
      expect(writes).toContainEqual(
        commentCreation({
          anchor_kind: "review",
          body: "Looks great overall.",
          diff_review_version_id: 100,
          surface: "job_review_workspace"
        })
      )
    })
    await waitFor(() => {
      expect(screen.getByLabelText("Whole-review comment")).toHaveValue("")
    })
  })

  it("creates a comment from non-empty text then submits the whole review when Submit Feedback is clicked", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([comment({ id: 1 })]))
    const writes = captureReviewWrites(
      commentsPayload([comment({ id: 2, anchor_kind: "review", path: null, side: null, new_line: null, anchor_key: "review", body: "One more thing." })]),
      {
        message: "Diff comments submitted as chat feedback.",
        workflow: { id: 7, trigger_kind: "chat_feedback", state: "queued" },
        comments: []
      }
    )

    renderWorkspace()

    await screen.findByText("Please add a regression spec.")
    fireEvent.change(screen.getByLabelText("Whole-review comment"), { target: { value: "One more thing." } })
    fireEvent.click(screen.getByRole("button", { name: "Submit Feedback" }))

    await waitFor(() => {
      expect(writes).toContainEqual(
        commentCreation({
          anchor_kind: "review",
          body: "One more thing.",
          diff_review_version_id: 100,
          surface: "job_review_workspace"
        })
      )
    })
    await waitFor(() => {
      expect(writes).toContainEqual(feedbackSubmission([1, 2]))
    })
  })

  it("makes the comments sidebar a sticky, viewport-height column", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    const stickyWrapper = await screen.findByTestId("review-comments-panel")
    expect(stickyWrapper).toHaveClass("lg:sticky", "lg:top-0", "lg:h-screen", "lg:overflow-y-auto")
  })

  it("keeps the natural-scroll diff in page flow without an internal vertical overflow wrapper", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Review conversation")
    const diffPanel = screen.getByTestId("review-diff-natural-scroll-panel")
    expect(diffPanel).toHaveClass("min-w-0", "max-w-full", "[clip-path:inset(0_round_var(--radius-panel))]")
    expect(diffPanel).not.toHaveClass("overflow-hidden", "overflow-y-auto")
    expect(screen.getByTestId("agent-diff-viewer").querySelector(".max-h-\\[32rem\\]")).not.toBeInTheDocument()
  })

  it("renders the comments splitter expanded at the previous default width", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Review conversation")
    const separator = screen.getByRole("separator", { name: "Resize review conversation" })
    expect(separator).toHaveAttribute("aria-valuenow", "384")
    expect(separator).toHaveClass("h-screen", "lg:sticky", "lg:top-0")
    expect(screen.getByTestId("review-comments-panel")).toHaveStyle({ width: "384px" })
    expect(screen.queryByRole("complementary", { name: "Collapsed review conversation" })).not.toBeInTheDocument()
  })

  it("collapses and reopens the comments panel with a splitter click and remembers the preference", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Review conversation")
    const separator = screen.getByRole("separator", { name: "Resize review conversation" })

    fireEvent.click(separator)

    expect(screen.queryByText("Review conversation")).not.toBeInTheDocument()
    expect(screen.getByRole("complementary", { name: "Collapsed review conversation" })).toBeInTheDocument()
    expect(window.localStorage.getItem("syrus.review.comments.collapsed")).toBe("true")

    fireEvent.click(separator)

    expect(screen.getByText("Review conversation")).toBeVisible()
    expect(screen.queryByRole("complementary", { name: "Collapsed review conversation" })).not.toBeInTheDocument()
    expect(window.localStorage.getItem("syrus.review.comments.collapsed")).toBe("false")
  })

  it("restores a persisted custom comments width", async () => {
    window.localStorage.setItem("syrus.review.comments.width", "512")
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Review conversation")
    expect(screen.getByTestId("review-comments-panel")).toHaveStyle({ width: "512px" })
    expect(screen.getByRole("separator", { name: "Resize review conversation" })).toHaveAttribute("aria-valuenow", "512")
  })

  it("resizes from the splitter and snaps the comments panel collapsed below the threshold", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    await screen.findByText("Review conversation")
    const separator = screen.getByRole("separator", { name: "Resize review conversation" })

    fireEvent.mouseDown(separator, { clientX: 1000 })
    fireEvent.mouseMove(window, { clientX: 900 })
    fireEvent.mouseUp(window, { clientX: 900 })

    expect(screen.getByTestId("review-comments-panel")).toHaveStyle({ width: "484px" })
    expect(window.localStorage.getItem("syrus.review.comments.width")).toBe("484")

    fireEvent.mouseDown(separator, { clientX: 900 })
    fireEvent.mouseMove(window, { clientX: 1200 })
    fireEvent.mouseUp(window, { clientX: 1200 })

    expect(screen.queryByText("Review conversation")).not.toBeInTheDocument()
    expect(screen.getByRole("complementary", { name: "Collapsed review conversation" })).toBeInTheDocument()
    expect(window.localStorage.getItem("syrus.review.comments.collapsed")).toBe("true")
  })

  it("shows collapsed rail badges only for versions with comments and peeks the panel on hover", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        version: version({ id: 300, version_index: 3, label: "Preview fixture without comments" }),
        versions: [
          version({ id: 100, version_index: 1, label: "Preview fixture" }),
          version({ id: 200, version_index: 2, label: "Long repair label" }),
          version({ id: 300, version_index: 3, label: "Preview fixture without comments" })
        ]
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(
      commentsPayload(
        [
          comment({ id: 1, diff_review_version_id: 100, diff_review_version: version({ id: 100, version_index: 1, label: "Preview fixture" }) }),
          comment({
            id: 2,
            diff_review_version_id: 200,
            diff_review_version: version({ id: 200, version_index: 2, label: "Long repair label" }),
            body: "Comment on v2."
          }),
          comment({
            id: 3,
            diff_review_version_id: 200,
            diff_review_version: version({ id: 200, version_index: 2, label: "Long repair label" }),
            body: "Another comment on v2."
          })
        ],
        300
      )
    )

    renderWorkspace()

    await screen.findByText("Review conversation")
    vi.useFakeTimers()
    fireEvent.click(screen.getByRole("separator", { name: "Resize review conversation" }))

    const rail = screen.getByRole("complementary", { name: "Collapsed review conversation" })
    expect(within(rail).getByText("v1")).toBeInTheDocument()
    expect(within(rail).getByText("1")).toBeInTheDocument()
    expect(within(rail).getByText("v2")).toBeInTheDocument()
    expect(within(rail).getByText("2")).toBeInTheDocument()
    expect(within(rail).queryByText("Preview fixture")).not.toBeInTheDocument()
    expect(within(rail).queryByText("Long repair label")).not.toBeInTheDocument()
    expect(within(rail).queryByText("v3")).not.toBeInTheDocument()
    expect(screen.queryByTestId("review-comments-peek")).not.toBeInTheDocument()

    fireEvent.mouseEnter(rail)
    // A brief hover must not open the panel before the 350 ms dwell threshold.
    const hoverDelayMs = 350
    act(() => vi.advanceTimersByTime(hoverDelayMs - 1))
    expect(screen.queryByTestId("review-comments-peek")).not.toBeInTheDocument()

    act(() => vi.advanceTimersToNextTimer())
    expect(screen.getByTestId("review-comments-peek")).toBeInTheDocument()
    expect(within(screen.getByTestId("review-comments-peek")).getByText("Comment on v2.")).toBeInTheDocument()
  })

  it("keeps the sidebar column from stretching the mobile grid track past the viewport", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    const stickyWrapper = await screen.findByTestId("review-comments-panel")
    expect(stickyWrapper).toHaveClass("min-w-0")
  })

  it("wraps long review artifact and test plan text instead of letting it overflow", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    fireEvent.click(await screen.findByRole("button", { name: "Show" }))
    const step = screen.getByText("Review the diff")
    expect(step.tagName).toBe("LI")
    expect(step).toHaveClass("break-words")
  })

  it("falls back to horizontal scroll within each review artifact tile when wrapping isn't enough", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    fireEvent.click(await screen.findByRole("button", { name: "Show" }))
    const testPlanTile = screen.getByText("Test plan").closest("div")
    expect(testPlanTile).toHaveClass("overflow-x-auto")
  })

  it("wraps long comment bodies and paths instead of letting them overflow the sidebar", async () => {
    const longPathComment = comment({
      body: "A very long comment body with no natural wrap points: xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
      path: "app/services/some/deeply/nested/module/with/a/very/long/unbroken/file_name_that_could_overflow_a_narrow_sidebar.rb"
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([longPathComment]))

    renderWorkspace()

    const body = await screen.findByText(longPathComment.body)
    expect(body).toHaveClass("break-words")
    const pathLabel = screen.getByText(`${longPathComment.path}:2`)
    expect(pathLabel).toHaveClass("break-words")
  })

  it("shows both code-anchored and whole-review comments together in the sidebar", async () => {
    const lineComment = comment({ id: 1, new_line: 1, anchor_key: "right::1", body: "Please add a regression spec." })
    const globalComment = comment({
      id: 2,
      anchor_kind: "review",
      path: null,
      side: null,
      new_line: null,
      anchor_key: "review",
      body: "Looks great overall."
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([lineComment, globalComment]))

    renderWorkspace()

    await screen.findByText("Looks great overall.")
    const sidebar = within(screen.getByTestId("review-comments-panel"))
    expect(sidebar.getAllByText("Please add a regression spec.").length).toBeGreaterThan(0)
    expect(sidebar.getByText("Looks great overall.")).toBeInTheDocument()
    expect(sidebar.getByText("Whole-review comment")).toBeInTheDocument()
    expect(sidebar.getByRole("button", { name: "Edit" })).toBeInTheDocument()
  })

  it("mixes review notes and comments in one version group ordered by diff position", async () => {
    const lineComment = comment({ id: 1, new_line: 2, anchor_key: "right::2", body: "Human comment after the first note." })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        review_annotations: {
          annotations: {},
          ranges: {
            "app/models/user.rb": [
              {
                id: "cognitive_review_note:7",
                component: "cognitive_review/note_marker",
                path: "app/models/user.rb",
                side: "new",
                start_line: 1,
                end_line: 1,
                title: "First review note",
                body: "Agent-authored note before the comment."
              }
            ],
            "app/models/run.rb": [
              {
                id: "cognitive_review_note:8",
                component: "cognitive_review/note_marker",
                path: "app/models/run.rb",
                side: "new",
                start_line: 5,
                end_line: 5,
                title: "Second review note",
                body: "Agent-authored note in the next file."
              }
            ]
          },
          panels: [
            reviewNotePanel({
              noteId: 7,
              title: "First review note",
              explanation: "Agent-authored note before the comment.",
              path: "app/models/user.rb",
              startLine: 1
            }),
            reviewNotePanel({
              noteId: 8,
              title: "Second review note",
              explanation: "Agent-authored note in the next file.",
              path: "app/models/run.rb",
              startLine: 5
            })
          ],
          actions: [],
          counts: [{ id: "cognitive_review.open", label: "Review Notes", value: 2, tone: "warning" }]
        }
      })
    )
    // Comments resolve after the diff, as they can on a loaded grader.
    let releaseComments!: (payload: DiffReviewCommentsPayload) => void
    const pendingComments = new Promise<DiffReviewCommentsPayload>((resolve) => {
      releaseComments = resolve
    })
    vi.mocked(fetchDiffReviewComments).mockReturnValue(pendingComments)

    renderWorkspace()

    await screen.findByText("First review note")
    const sidebar = screen.getByTestId("review-comments-panel")
    expect(within(sidebar).getByText("Second review note")).toBeVisible()
    expect(within(sidebar).queryByText("Human comment after the first note.")).not.toBeInTheDocument()
    releaseComments(commentsPayload([lineComment]))
    await within(sidebar).findAllByText("Human comment after the first note.")
    const sidebarText = sidebar.textContent || ""

    expect(within(sidebar).getByText("Review Notes: 2")).toBeInTheDocument()
    expect(sidebarText.indexOf("First review note")).toBeLessThan(sidebarText.indexOf("Human comment after the first note."))
    expect(sidebarText.indexOf("Human comment after the first note.")).toBeLessThan(sidebarText.indexOf("Second review note"))
    expect(document.querySelector('[data-diff-review-annotation-ids~="cognitive_review_note:7"]')).toBeInTheDocument()
    expect(document.querySelector('[data-diff-review-annotation-ids~="cognitive_review_note:8"]')).toBeInTheDocument()
  })

  it("shows code-anchored comments in the sidebar without a sidebar edit affordance, and edits them inline in the diff", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([comment({ new_line: 1, anchor_key: "right::1" })]))
    const writes = captureReviewWrites(commentsPayload([comment({ body: "Updated body." })]))

    renderWorkspace()

    await screen.findAllByText("Please add a regression spec.")
    const sidebar = within(screen.getByTestId("review-comments-panel"))
    expect(sidebar.queryByRole("button", { name: "Edit" })).not.toBeInTheDocument()
    expect(sidebar.getByRole("button", { name: "View in diff" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Edit" }))
    fireEvent.change(screen.getByLabelText("Edit comment 1"), { target: { value: "Updated body." } })
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    await waitFor(() => {
      expect(writes).toContainEqual({
        path: `${commentsPath}/1?diff_review_version_id=100`,
        method: "PATCH",
        body: { diff_review_comment: expect.objectContaining({ body: "Updated body.", diff_review_version_id: 100 }) }
      })
    })
  })

  it("shows a little surrounding diff context above and below a code-anchored comment in the sidebar", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(
      commentsPayload([
        comment({
          new_line: 1,
          anchor_key: "right::1",
          diff_hunk: "@@ -1,2 +1,2 @@\n-old\n+new",
          context: { line_kind: "add", line_text: "new" }
        })
      ])
    )

    renderWorkspace()

    await screen.findByText("Review conversation")
    await waitFor(() => expect(screen.queryByText("No review notes or comments.")).not.toBeInTheDocument())
    const sidebar = within(screen.getByTestId("review-comments-panel"))
    expect(sidebar.getByText("@@ -1,2 +1,2 @@")).toBeInTheDocument()
    expect(sidebar.getByText("-old")).toBeInTheDocument()
    expect(sidebar.getByText("+new")).toHaveClass("ring-brand")
  })

  it("deletes a draft global comment from the sidebar after confirming", async () => {
    const globalComment = comment({
      id: 2,
      anchor_kind: "review",
      path: null,
      side: null,
      new_line: null,
      anchor_key: "review",
      body: "Looks great overall."
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([globalComment]))
    const writes = captureReviewWrites({ job_id: 42, deleted_id: 2 })

    renderWorkspace()

    await screen.findByText("Looks great overall.")
    fireEvent.click(screen.getByRole("button", { name: "Delete" }))

    const dialog = await screen.findByRole("dialog")
    fireEvent.click(within(dialog).getByRole("button", { name: "Delete" }))

    await waitFor(() => {
      expect(writes).toContainEqual(expect.objectContaining({ path: `${commentsPath}/2?diff_review_version_id=100`, method: "DELETE" }))
    })
  })

  it("does not delete a comment when the confirmation dialog is cancelled", async () => {
    const globalComment = comment({
      id: 2,
      anchor_kind: "review",
      path: null,
      side: null,
      new_line: null,
      anchor_key: "review",
      body: "Looks great overall."
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([globalComment]))

    const writes = captureReviewWrites()
    renderWorkspace()

    await screen.findByText("Looks great overall.")
    fireEvent.click(screen.getByRole("button", { name: "Delete" }))

    const dialog = await screen.findByRole("dialog")
    fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))

    expect(writes).not.toContainEqual(expect.objectContaining({ method: "DELETE" }))
    expect(screen.getByText(globalComment.body)).toBeVisible()
  })

  it("deletes a draft code-anchored comment from the review conversation after confirming", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([comment({ new_line: 1, anchor_key: "right::1" })]))
    const writes = captureReviewWrites({ job_id: 42, deleted_id: 1 })

    renderWorkspace()

    await screen.findAllByText("Please add a regression spec.")
    const sidebar = within(screen.getByTestId("review-comments-panel"))
    fireEvent.click(sidebar.getByRole("button", { name: "Delete" }))

    const dialog = await screen.findByRole("dialog")
    fireEvent.click(within(dialog).getByRole("button", { name: "Delete" }))

    await waitFor(() => {
      expect(writes).toContainEqual(expect.objectContaining({ path: `${commentsPath}/1?diff_review_version_id=100`, method: "DELETE" }))
    })
  })

  it("submits actionable comments as chat feedback", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([comment()]))
    const writes = captureReviewWrites({
      message: "Diff comments submitted as chat feedback.",
      workflow: { id: 7, trigger_kind: "chat_feedback", state: "queued" },
      comments: [comment({ state: "submitted", workflow: { id: 7, trigger_kind: "chat_feedback", state: "queued" } })]
    })

    renderWorkspace()

    await screen.findByText("Please add a regression spec.")
    fireEvent.click(screen.getByRole("button", { name: "Submit Feedback" }))

    await waitFor(() => {
      expect(writes).toContainEqual(feedbackSubmission([1]))
    })
  })

  it("does not resubmit comments whose feedback workflow already succeeded", async () => {
    const handled = comment({
      id: 1,
      state: "submitted",
      workflow_id: 8,
      workflow: { id: 8, trigger_kind: "chat_feedback", state: "succeeded" }
    })
    const retryable = comment({
      id: 2,
      state: "submitted",
      workflow_id: 9,
      workflow: { id: 9, trigger_kind: "chat_feedback", state: "failed" }
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([handled, retryable]))
    const writes = captureReviewWrites({
      message: "Diff comments submitted as chat feedback.",
      workflow: { id: 10, trigger_kind: "chat_feedback", state: "queued" },
      comments: [retryable]
    })

    renderWorkspace()

    await screen.findByText("1 acknowledged")
    fireEvent.click(screen.getByRole("button", { name: "Submit Feedback" }))

    await waitFor(() => {
      expect(writes).toContainEqual(feedbackSubmission([2]))
    })
  })

  it("lets any eligible user reply to an existing comment", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([comment()]))
    const writes = captureReviewWrites(commentsPayload([comment({ id: 2, parent_id: 1, body: "Fixed in the follow-up commit." })]))

    renderWorkspace()

    await screen.findAllByText("Please add a regression spec.")
    fireEvent.click(within(screen.getByTestId("review-comments-panel")).getByRole("button", { name: "Reply" }))
    fireEvent.change(screen.getByLabelText("Reply"), { target: { value: "Fixed in the follow-up commit." } })
    fireEvent.click(screen.getByRole("button", { name: "Send reply" }))

    await waitFor(() => {
      expect(writes).toContainEqual({
        path: `${commentsPath}/1/reply?diff_review_version_id=100`,
        method: "POST",
        body: expect.objectContaining({ body: "Fixed in the follow-up commit." })
      })
    })
  })

  describe("diff performance events", () => {
    const bootstrap = document.createElement("script")
    bootstrap.id = "syrus-bootstrap-data"
    bootstrap.type = "application/json"
    bootstrap.textContent = JSON.stringify({ feature_flags: { performance_logging: true } })

    beforeEach(() => {
      document.body.append(bootstrap)
    })

    afterEach(() => {
      bootstrap.remove()
      resetBrowserPerformanceObserversForTest()
      resetPerformanceMarkersForTest()
    })

    function captureEvents(sourceResponse = () => jsonResponse(sourceDiffPayload())) {
      const events: BrowserTracePayload[] = []
      vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
        if (String(url).startsWith("/api/v1/app/jobs/42/source_diff")) return sourceResponse()
        if (url === "/api/v1/app/performance_events") events.push(...JSON.parse(String(init?.body)).performance_events)
        return jsonResponse({})
      })
      return (name: string) => {
        flushPerformanceMarkerQueue()
        return events.find((event) => event.name === name)
      }
    }

    it("marks the source diff fetch as a diff_review.fetch_source_diff span", async () => {
      const event = captureEvents()
      const diff = sourceDiffPayload()
      vi.mocked(fetchJobSourceDiff).mockResolvedValue(diff)
      vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

      renderWorkspace()

      await waitFor(() =>
        expect(event("diff_review.fetch_source_diff")).toMatchObject({
          metadata: { job_id: 42, request_kind: "current", file_count: diff.files.length, patch_character_count: expect.any(Number) },
          spans: expect.arrayContaining([expect.objectContaining({ name: "api_transport" }), expect.objectContaining({ name: "payload_parse_prepare" })])
        })
      )
    })

    it("attributes a range fetch using the API client's scrubbed request path", async () => {
      const jobs = await vi.importActual<typeof import("../../api/jobs")>("../../api/jobs")
      vi.mocked(fetchJobSourceDiff).mockImplementation(jobs.fetchJobSourceDiff)
      let clock = 100
      vi.spyOn(performance, "now").mockImplementation(() => clock)
      const event = captureEvents(() => {
        clock += 18
        const response = jsonResponse(sourceDiffPayload())
        response.headers.set("X-Request-Id", "range-request")
        return response
      })

      await fetchProfiledSourceDiff("42", "?base=private-base&head=private-head")

      expect(event("diff_review.fetch_source_diff")).toMatchObject({
        api_requests: [expect.objectContaining({ duration_ms: 18, path: "/api/v1/app/jobs/:id/source_diff", request_id: "range-request" })],
        spans: expect.arrayContaining([
          expect.objectContaining({ duration_ms: 18, name: "api_transport" }),
          expect.objectContaining({ name: "payload_parse_prepare" })
        ])
      })
    })

    it("marks the initial diff render once the source diff has loaded", async () => {
      const event = captureEvents()
      const diff = sourceDiffPayload()
      vi.mocked(fetchJobSourceDiff).mockResolvedValue(diff)
      vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

      // Hold browser paint until after React has committed the loaded diff.
      const frames: FrameRequestCallback[] = []
      vi.spyOn(window, "requestAnimationFrame").mockImplementation((callback) => frames.push(callback))
      renderWorkspace()
      await screen.findByText("Implementation review")
      expect(event("diff_review.initial_render")).toBeUndefined()
      vi.mocked(window.requestAnimationFrame).mockRestore()
      act(() => frames.forEach((frame) => frame(performance.now())))
      await waitFor(() => expect(event("diff_review.initial_render")).toMatchObject({ metadata: { total_files: diff.files.length } }))
    })
  })

  it("renders a structured version range picker with aligned endpoint buttons and compact row metadata", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        versions: [
          version({ id: 100, version_index: 1, label: "Initial implementation", comments_count: 1, created_at: "2026-05-01T12:00:00Z" }),
          version({
            id: 200,
            version_index: 2,
            label: "v2 repair range",
            reason: "chat_feedback",
            trigger_kind: "chat_feedback",
            workflow_id: 12,
            run_id: 34,
            comments_count: 2,
            created_at: "2026-05-02T12:00:00Z",
            base_ref: "refs/heads/main-with-a-very-long-name",
            base_sha: "base-sha-1234567890",
            head_ref: "syrus/direct-42-with-a-very-long-branch-name",
            head_sha: "head-sha-1234567890"
          })
        ],
        version: version({
          id: 200,
          version_index: 2,
          label: "v2 repair range",
          reason: "chat_feedback",
          trigger_kind: "chat_feedback",
          workflow_id: 12,
          run_id: 34,
          comments_count: 2,
          created_at: "2026-05-02T12:00:00Z",
          base_ref: "refs/heads/main-with-a-very-long-name",
          base_sha: "base-sha-1234567890",
          head_ref: "syrus/direct-42-with-a-very-long-branch-name",
          head_sha: "head-sha-1234567890"
        })
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    const selector = await screen.findByLabelText("Version")
    expect(selector).toHaveRole("button")
    expect(selector).toHaveTextContent("v2 repair range")
    expect(selector).toHaveAttribute("aria-haspopup", "listbox")
    expect(selector).toHaveAttribute("aria-expanded", "false")
    expect(selector.closest("div")).toHaveClass("w-full", "min-w-0", "max-w-full")
    expect(screen.queryByText(/Latest - chat_feedback - Workflow 12, Run 34/)).not.toBeInTheDocument()

    fireEvent.click(selector)

    expect(selector).toHaveAttribute("aria-expanded", "true")
    const listbox = screen.getByRole("listbox", { name: "Version" })
    expect(listbox).toHaveClass("max-h-[min(22rem,70vh)]", "w-[min(100%,calc(100vw-2rem))]", "overflow-y-auto")
    const selectedRange = within(listbox).getByRole("option", {
      name: /v2 repair range - From refs\/heads\/main-with-a-very-long-name \(base-sh\) to syrus\/direct-42-with-a-very-long-branch-name \(head-sh\)/
    })
    expect(selectedRange).toHaveAttribute("aria-selected", "true")
    expect(within(selectedRange).getByRole("button", { name: "From v2 RUN-34" })).toHaveClass("w-16", "border-brand")
    expect(within(selectedRange).getByRole("button", { name: "To v2 RUN-34" })).toHaveClass("w-16", "border-brand")
    expect(within(selectedRange).getByRole("button", { name: "v2 RUN-34" })).toHaveAttribute(
      "title",
      expect.stringMatching(/v2 - WF-12 - RUN-34 - .* - 2 files - 2 comments - From refs\/heads\/main-with-a-very-long-name/)
    )
    expect(within(selectedRange).queryByText("refs/hea...ong-name")).not.toBeInTheDocument()
    expect(screen.getByTitle("refs/heads/main-with-a-very-long-name @ base-sha-1234567890")).toHaveTextContent("From")
    expect(screen.getByTitle("syrus/direct-42-with-a-very-long-branch-name @ head-sha-1234567890")).toHaveTextContent("To")
    expect(
      screen.queryByText(
        /Latest - chat_feedback - Workflow 12, Run 34 - .* - From refs\/heads\/main-with-a-very-long-name \(base-sh\) to syrus\/direct-42-with-a-very-long-branch-name \(head-sh\) - 2 files - 2 comments/
      )
    ).not.toBeInTheDocument()
  })

  it("defaults to All changes while keeping a smaller repair-step range selectable", async () => {
    const latest = sourceDiffPayload({
      version: version({
        id: 200,
        version_index: 2,
        base_sha: "branch-base",
        head_sha: "branch-head",
        label: "All changes",
        reason: "source_diff",
        metadata: { range_kind: "all_changes" }
      }),
      versions: [
        version({ id: 100, version_index: 1, base_sha: "initial-head", head_sha: "branch-head", label: "Initial implementation", run_id: 34, files_count: 1 }),
        version({
          id: 200,
          version_index: 2,
          base_sha: "branch-base",
          head_sha: "branch-head",
          label: "All changes",
          reason: "source_diff",
          metadata: { range_kind: "all_changes" },
          files_count: 2
        })
      ],
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/all_changes.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+all-changes"
        }
      ],
      review_annotations: {
        annotations: {},
        ranges: {},
        panels: [{ id: "latest-panel", title: "Latest review note", body: "This belongs to the all-changes diff." }],
        actions: [],
        counts: [{ id: "latest-count", label: "Latest", value: 1 }]
      }
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(latest)
    vi.mocked(fetchDiffReviewVersion).mockResolvedValue({
      ...version({ id: 100, version_index: 1, base_sha: "initial-head", head_sha: "branch-head", label: "Initial implementation", run_id: 34, files_count: 1 }),
      job_id: 42,
      default_ref: "main",
      diff_error: null,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "db/migrate/repair.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+repair-only"
        }
      ],
      review_annotations: {
        annotations: {},
        ranges: {
          "db/migrate/repair.rb": [{ id: "historical-note", side: "new", start_line: 1, end_line: 1, title: "Historical review note" }]
        },
        panels: [{ id: "historical-panel", title: "Historical review note", body: "This belongs to the selected version." }],
        actions: [],
        counts: [{ id: "historical-count", label: "Historical", value: 1 }]
      }
    })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    renderWorkspace()

    const selector = await screen.findByLabelText("Version")
    expect(selector).toHaveRole("button")
    expect(selector).toHaveTextContent("All changes")
    expect(screen.getByTitle("app/models/all_changes.rb")).toBeInTheDocument()

    fireEvent.click(selector)
    const listbox = screen.getByRole("listbox", { name: "Version" })
    expect(within(listbox).getAllByRole("option")[0]).toHaveTextContent("All changes")
    const allChanges = within(listbox).getByRole("option", { name: /All changes - From main \(branch-\) to syrus\/issue-42 \(branch-\)/ })
    expect(allChanges).toHaveAttribute("aria-selected", "true")
    expect(within(allChanges).queryByText("From")).not.toBeInTheDocument()
    expect(within(allChanges).queryByText("To")).not.toBeInTheDocument()

    const initialRange = within(listbox).getByRole("option", { name: /Initial implementation - From main \(initial\) to syrus\/issue-42 \(branch-\)/ })
    fireEvent.click(within(initialRange).getByRole("button", { name: "v1 RUN-34" }))

    expect(await screen.findByTitle("db/migrate/repair.rb")).toBeInTheDocument()
    expect(fetchDiffReviewVersion).toHaveBeenCalledWith(42, 100)
    expect(screen.queryByText("all-changes")).not.toBeInTheDocument()
    expect(screen.queryByText("Latest review note")).not.toBeInTheDocument()
    expect(screen.getAllByText("Historical review note").length).toBeGreaterThan(0)
    expect(document.querySelector('[data-diff-review-annotation-ids~="historical-note"]')).toBeInTheDocument()
  })

  it("prefers a persisted All changes version over a payload-matched step version", async () => {
    const staleAllChanges = version({
      id: 3750,
      version_index: 3,
      base_sha: "old-base",
      head_sha: "old-head",
      label: "All changes",
      reason: "source_diff",
      metadata: { range_kind: "all_changes" },
      files_count: 11
    })
    const currentVersion = version({
      id: 3795,
      version_index: 11,
      base_sha: "current-base",
      head_sha: "current-head",
      label: "Rebase",
      reason: "rebase",
      metadata: {},
      files_count: 26
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        base_sha: "current-base",
        head_sha: "current-head",
        version: currentVersion,
        versions: [staleAllChanges, currentVersion],
        files: [
          {
            additions: 1,
            deletions: 0,
            path: "app/services/current_rebase.rb",
            status: "modified",
            patch: "@@ -1 +1 @@\n+current"
          }
        ]
      })
    )
    vi.mocked(fetchDiffReviewVersion).mockResolvedValue({
      ...staleAllChanges,
      job_id: 42,
      default_ref: "main",
      diff_error: null,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/stored_all_changes.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+stored"
        }
      ],
      review_annotations: { annotations: {}, ranges: {}, panels: [], actions: [], counts: [] }
    })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([], 3795))

    renderWorkspace()

    const selector = await screen.findByLabelText("Version")
    expect(selector).toHaveTextContent("All changes")
    expect(await screen.findByTitle("app/models/stored_all_changes.rb")).toBeInTheDocument()
    expect(fetchDiffReviewVersion).toHaveBeenCalledWith(42, 3750)

    fireEvent.click(selector)
    expect(within(screen.getByRole("listbox", { name: "Version" })).getByRole("button", { name: "v11 Rebase" })).toBeInTheDocument()
  })

  it("warns when the review must fall back to a step diff", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        step_diff_fallback: true,
        version: version({ id: 44, reason: "initial", label: "Initial implementation" }),
        versions: [version({ id: 44, reason: "initial", label: "Initial implementation" })]
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([], 44))

    renderWorkspace()

    expect(await screen.findByText("Showing a step diff; the full PR diff is unavailable")).toBeInTheDocument()
    expect(screen.getByLabelText("Version")).toHaveTextContent("Initial implementation")
  })

  it("loads stored-version annotation context from the snapshot head SHA instead of a stale branch ref", async () => {
    const latest = sourceDiffPayload({
      version: version({
        id: 200,
        version_index: 2,
        base_sha: "branch-base",
        head_sha: "branch-head",
        label: "All changes",
        reason: "source_diff",
        metadata: { range_kind: "all_changes" }
      }),
      versions: [
        version({ id: 100, version_index: 1, base_sha: "historical-base", head_sha: "historical-head", label: "Initial implementation", run_id: 34 }),
        version({
          id: 200,
          version_index: 2,
          base_sha: "branch-base",
          head_sha: "branch-head",
          label: "All changes",
          reason: "source_diff",
          metadata: { range_kind: "all_changes" }
        })
      ]
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(latest)
    vi.mocked(fetchDiffReviewVersion).mockResolvedValue({
      ...version({
        id: 100,
        version_index: 1,
        base_sha: "historical-base",
        head_sha: "historical-head",
        head_ref: "syrus/stale-branch",
        label: "Initial implementation",
        run_id: 34
      }),
      job_id: 42,
      default_ref: "main",
      diff_error: null,
      files: [
        {
          additions: 0,
          deletions: 0,
          path: "app/services/example.rb",
          status: "modified",
          patch: [
            "@@ -29,11 +29,11 @@",
            " line 29",
            " line 30",
            " line 31",
            " line 32",
            " line 33",
            " line 34",
            " line 35",
            " line 36",
            " line 37",
            " line 38",
            " line 39",
            "@@ -43,8 +43,8 @@",
            " line 43",
            " line 44",
            " line 45",
            " line 46",
            " line 47",
            " line 48",
            " line 49",
            " line 50"
          ].join("\n")
        }
      ],
      review_annotations: {
        annotations: {},
        ranges: {
          "app/services/example.rb": [
            {
              id: "historical-note",
              side: "new",
              start_line: 32,
              end_line: 46,
              title: "Historical review note"
            }
          ]
        },
        panels: [],
        actions: [],
        counts: [{ id: "cognitive_review.open", label: "Open notes", value: 1, tone: "warning" }]
      }
    })
    vi.mocked(fetchJobSourceFileContent).mockResolvedValue(Array.from({ length: 60 }, (_, i) => `line ${i + 1}`).join("\n"))
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([], 200))

    renderWorkspace()

    fireEvent.click(await screen.findByLabelText("Version"))
    fireEvent.click(within(screen.getByRole("listbox", { name: "Version" })).getByRole("button", { name: "v1 RUN-34" }))

    await screen.findByText("Historical review note")
    await waitFor(() => {
      expect(fetchJobSourceFileContent).toHaveBeenCalledWith(42, "historical-head", "app/services/example.rb")
    })
    expect(fetchJobSourceFileContent).not.toHaveBeenCalledWith(42, "syrus/stale-branch", "app/services/example.rb")
    await waitFor(() => {
      expect(document.querySelector('[data-diff-anchor="right:40:40"]')).toBeInTheDocument()
    })
  })

  it("does not default to an empty legacy All changes version when real versions exist", async () => {
    const emptyAllChanges = version({
      id: 100,
      version_index: 1,
      base_sha: "main",
      head_sha: "main",
      label: "All changes",
      reason: "source_diff",
      metadata: { range_kind: "all_changes" },
      files_count: 0
    })
    const implementationVersion = version({
      id: 200,
      version_index: 2,
      base_sha: "impl-base",
      head_sha: "impl-head",
      label: "Initial implementation",
      reason: "initial",
      run_id: 34,
      files_count: 43
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        version: null,
        versions: [emptyAllChanges, implementationVersion],
        files: []
      })
    )
    vi.mocked(fetchDiffReviewVersion).mockResolvedValue({
      ...implementationVersion,
      job_id: 42,
      default_ref: "main",
      diff_error: null,
      files: [
        {
          additions: 0,
          deletions: 19,
          path: "CLAUDE.md",
          status: "modified",
          patch: "@@ -1,2 +1 @@\n-old\n-new"
        }
      ]
    })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([], 200))

    renderWorkspace()

    expect(await screen.findByTitle("CLAUDE.md")).toBeInTheDocument()
    expect(fetchDiffReviewVersion).toHaveBeenCalledWith(42, 200)
    expect(screen.queryByText("No changed files found.")).not.toBeInTheDocument()
  })

  it("selects independent From and To endpoints as an explicit review range", async () => {
    const initial = sourceDiffPayload({
      version: version({
        id: 300,
        version_index: 3,
        base_sha: "branch-base",
        head_sha: "third-head",
        label: "All changes",
        reason: "source_diff",
        metadata: { range_kind: "all_changes" }
      }),
      versions: [
        version({ id: 100, version_index: 1, base_sha: "branch-base", head_sha: "first-head", label: "Initial implementation", run_id: 11 }),
        version({ id: 200, version_index: 2, base_sha: "first-head", head_sha: "second-head", label: "Repair", run_id: 22 }),
        version({
          id: 300,
          version_index: 3,
          base_sha: "branch-base",
          head_sha: "third-head",
          label: "All changes",
          reason: "source_diff",
          metadata: { range_kind: "all_changes" }
        })
      ],
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/all_changes.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+all-changes"
        }
      ]
    })
    const explicit = sourceDiffPayload({
      version: version({
        id: 400,
        version_index: 4,
        base_sha: "first-head",
        head_sha: "third-head",
        label: null,
        reason: "source_diff_selection",
        metadata: { range_kind: "explicit_selection" }
      }),
      versions: initial.versions,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/custom_range.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+custom-range"
        }
      ]
    })
    await stubSourceRanges(initial, { "first-head..third-head": explicit })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([], 300))

    renderWorkspace()

    const selector = await screen.findByLabelText("Version")
    fireEvent.click(selector)
    const listbox = screen.getByRole("listbox", { name: "Version" })
    const repairRange = within(listbox).getByRole("option", { name: /Repair - From main \(first-h\) to syrus\/issue-42 \(second-\)/ })
    fireEvent.click(within(repairRange).getByRole("button", { name: "From v2 RUN-22" }))

    expect(await screen.findByTitle("app/models/custom_range.rb")).toBeInTheDocument()
  })

  it("shows a targeted stale-ref message when an explicit live comparison cannot resolve", async () => {
    const initial = sourceDiffPayload({
      version: version({
        id: 300,
        version_index: 3,
        base_sha: "branch-base",
        head_sha: "third-head",
        label: "All changes",
        reason: "source_diff",
        metadata: { range_kind: "all_changes" }
      }),
      versions: [
        version({ id: 100, version_index: 1, base_sha: "branch-base", head_sha: "first-head", label: "Initial implementation", run_id: 11 }),
        version({ id: 200, version_index: 2, base_sha: "first-head", head_sha: "second-head", label: "Repair", run_id: 22 }),
        version({
          id: 300,
          version_index: 3,
          base_sha: "branch-base",
          head_sha: "third-head",
          label: "All changes",
          reason: "source_diff",
          metadata: { range_kind: "all_changes" }
        })
      ]
    })
    await stubSourceRanges(initial, {
      "first-head..third-head": jsonResponse({ error: { code: "unknown_revision", refs: ["syrus/stale-branch"] } }, 404)
    })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([], 300))

    renderWorkspace()

    fireEvent.click(await screen.findByLabelText("Version"))
    const repairRange = within(screen.getByRole("listbox", { name: "Version" })).getByRole("option", {
      name: /Repair - From main \(first-h\) to syrus\/issue-42 \(second-\)/
    })
    fireEvent.click(within(repairRange).getByRole("button", { name: "From v2 RUN-22" }))

    expect(
      await screen.findByText("Unable to load this live comparison because syrus/stale-branch no longer resolves. Select the stored version snapshot instead.")
    ).toBeInTheDocument()
    expect(screen.getByLabelText("Version")).toHaveTextContent("v2 to v3")

    fireEvent.click(screen.getByLabelText("Version"))
    expect(screen.getByRole("button", { name: "From v2 RUN-22" })).toHaveClass("bg-brand")
  })

  it("keeps a FROM/TO endpoint pick as an explicit range even when it coincides with a stored version's own base/head", async () => {
    // Regression: the default selection is "All changes" (v1's base to v4's
    // head). Picking FROM v1 while TO is still at its fallback computes
    // exactly that same base/head pair, which used to opportunistically
    // collapse back to re-selecting "All changes" -- silently discarding the
    // operator's FROM click instead of entering range mode.
    const versions = orderedRangeVersions()
    const initial = sourceDiffPayload({
      version: versions[4],
      versions,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/all_changes.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+all-changes"
        }
      ]
    })
    const explicitRange = sourceDiffPayload({
      version: version({
        id: 600,
        version_index: 6,
        base_sha: "branch-base",
        head_sha: "fourth-head",
        label: null,
        reason: "source_diff_selection",
        metadata: { range_kind: "explicit_selection" }
      }),
      versions,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/from_click_range.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+from-click-range"
        }
      ]
    })
    await stubSourceRanges(initial, { "branch-base..fourth-head": explicitRange })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([], 500))

    renderWorkspace()

    const selector = await screen.findByLabelText("Version")
    fireEvent.click(selector)
    fireEvent.click(within(screen.getByRole("listbox", { name: "Version" })).getByRole("button", { name: "From v1 RUN-11" }))

    expect(await screen.findByTitle("app/models/from_click_range.rb")).toBeInTheDocument()
    expect(fetchDiffReviewVersion).not.toHaveBeenCalled()
  })

  it("shows one canonical row when persisted versions duplicate the same run range", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        version: version({
          id: 700,
          version_index: 7,
          base_sha: "branch-base",
          head_sha: "branch-head",
          label: "All changes",
          reason: "source_diff",
          metadata: { range_kind: "all_changes" }
        }),
        versions: [
          version({ id: 500, version_index: 5, base_sha: "old-base", head_sha: "old-head", label: "Run-scoped range", run_id: 321 }),
          version({ id: 600, version_index: 6, base_sha: "old-base", head_sha: "old-head", label: "Run-scoped range", run_id: 321 }),
          version({
            id: 700,
            version_index: 7,
            base_sha: "branch-base",
            head_sha: "branch-head",
            label: "All changes",
            reason: "source_diff",
            metadata: { range_kind: "all_changes" }
          })
        ]
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([], 700))

    renderWorkspace()

    fireEvent.click(await screen.findByLabelText("Version"))
    const listbox = screen.getByRole("listbox", { name: "Version" })

    expect(within(listbox).getByRole("button", { name: "v5 RUN-321" })).toBeInTheDocument()
    expect(within(listbox).queryByRole("button", { name: "v6 RUN-321" })).not.toBeInTheDocument()
  })

  it("submits a newer From with the independently selected older To", async () => {
    const versions = orderedRangeVersions()
    const initial = sourceDiffPayload({
      version: versions[4],
      versions,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/all_changes.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+all-changes"
        }
      ]
    })
    const firstRange = sourceDiffPayload({
      version: version({
        id: 600,
        version_index: 6,
        base_sha: "branch-base",
        head_sha: "second-head",
        label: null,
        reason: "source_diff_selection",
        metadata: { range_kind: "explicit_selection" }
      }),
      versions,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/first_range.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+first-range"
        }
      ]
    })
    const crossedRange = sourceDiffPayload({
      version: version({
        id: 700,
        version_index: 7,
        base_sha: "third-head",
        head_sha: "second-head",
        label: null,
        reason: "source_diff_selection",
        metadata: { range_kind: "explicit_selection" }
      }),
      versions,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/fourth_range.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+fourth-range"
        }
      ]
    })
    await stubSourceRanges(initial, { "branch-base..second-head": firstRange, "third-head..second-head": crossedRange })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([], 500))

    renderWorkspace()

    const selector = await screen.findByLabelText("Version")
    fireEvent.click(selector)
    fireEvent.click(within(screen.getByRole("listbox", { name: "Version" })).getByRole("button", { name: "To v2 RUN-22" }))
    expect(await screen.findByTitle("app/models/first_range.rb")).toBeInTheDocument()

    fireEvent.click(await screen.findByLabelText("Version"))
    fireEvent.click(within(screen.getByRole("listbox", { name: "Version" })).getByRole("button", { name: "From v4 RUN-44" }))

    // Comparability belongs to git resolution, not persisted row ordering.
    // Selecting FROM must retain the operator's existing TO even when the
    // version indices appear inverted.
    expect(await screen.findByTitle("app/models/fourth_range.rb")).toBeInTheDocument()
    expect(fetchDiffReviewVersion).not.toHaveBeenCalled()
  })

  it("submits an older To with the independently selected newer From", async () => {
    const versions = orderedRangeVersions()
    const initial = sourceDiffPayload({
      version: versions[4],
      versions,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/all_changes.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+all-changes"
        }
      ]
    })
    const firstRange = sourceDiffPayload({
      version: version({
        id: 600,
        version_index: 6,
        base_sha: "second-head",
        head_sha: "fourth-head",
        label: null,
        reason: "source_diff_selection",
        metadata: { range_kind: "explicit_selection" }
      }),
      versions,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/first_range.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+first-range"
        }
      ]
    })
    const crossedRange = sourceDiffPayload({
      version: version({
        id: 700,
        version_index: 7,
        base_sha: "second-head",
        head_sha: "second-head",
        label: null,
        reason: "source_diff_selection",
        metadata: { range_kind: "explicit_selection" }
      }),
      versions,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/second_range.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+second-range"
        }
      ]
    })
    await stubSourceRanges(initial, { "second-head..fourth-head": firstRange, "second-head..second-head": crossedRange })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([], 500))

    renderWorkspace()

    const selector = await screen.findByLabelText("Version")
    fireEvent.click(selector)
    fireEvent.click(within(screen.getByRole("listbox", { name: "Version" })).getByRole("button", { name: "From v3 RUN-33" }))
    expect(await screen.findByTitle("app/models/first_range.rb")).toBeInTheDocument()

    fireEvent.click(await screen.findByLabelText("Version"))
    fireEvent.click(within(screen.getByRole("listbox", { name: "Version" })).getByRole("button", { name: "To v2 RUN-22" }))

    // Selecting TO likewise preserves FROM and submits the exact pair.
    expect(await screen.findByTitle("app/models/second_range.rb")).toBeInTheDocument()
    expect(fetchDiffReviewVersion).not.toHaveBeenCalled()
  })

  it("does not keep the previous explicit range visible while a new range loads", async () => {
    const initial = sourceDiffPayload({
      version: version({
        id: 500,
        version_index: 5,
        base_sha: "branch-base",
        head_sha: "fourth-head",
        label: "All changes",
        reason: "source_diff",
        metadata: { range_kind: "all_changes" }
      }),
      versions: [
        version({ id: 100, version_index: 1, base_sha: "branch-base", head_sha: "first-head", label: "Initial implementation", run_id: 11 }),
        version({ id: 200, version_index: 2, base_sha: "first-head", head_sha: "second-head", label: "Repair", run_id: 22 }),
        version({ id: 300, version_index: 3, base_sha: "second-head", head_sha: "third-head", label: "Follow-up", run_id: 33 }),
        version({ id: 400, version_index: 4, base_sha: "third-head", head_sha: "fourth-head", label: "Final", run_id: 44 }),
        version({
          id: 500,
          version_index: 5,
          base_sha: "branch-base",
          head_sha: "fourth-head",
          label: "All changes",
          reason: "source_diff",
          metadata: { range_kind: "all_changes" }
        })
      ]
    })
    const firstExplicit = sourceDiffPayload({
      version: version({
        id: 600,
        version_index: 6,
        base_sha: "first-head",
        head_sha: "fourth-head",
        label: null,
        reason: "source_diff_selection",
        metadata: { range_kind: "explicit_selection" }
      }),
      versions: initial.versions,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/first_custom_range.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+first-custom-range"
        }
      ]
    })
    let resolveSecondExplicit: (payload: JobSourceDiffPayload) => void = () => {}
    const secondExplicit = new Promise<JobSourceDiffPayload>((resolve) => {
      resolveSecondExplicit = resolve
    })
    await stubSourceRanges(initial, { "first-head..fourth-head": firstExplicit, "first-head..third-head": secondExplicit })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([], 500))

    renderWorkspace()

    const selector = await screen.findByLabelText("Version")
    fireEvent.click(selector)
    fireEvent.click(within(screen.getByRole("listbox", { name: "Version" })).getByRole("button", { name: "From v2 RUN-22" }))
    expect(await screen.findByTitle("app/models/first_custom_range.rb")).toBeInTheDocument()

    fireEvent.click(await screen.findByLabelText("Version"))
    fireEvent.click(within(screen.getByRole("listbox", { name: "Version" })).getByRole("button", { name: "To v3 RUN-33" }))

    expect(screen.getByText("Loading diff...")).toBeInTheDocument()
    expect(screen.queryByTitle("app/models/first_custom_range.rb")).not.toBeInTheDocument()
    resolveSecondExplicit(
      sourceDiffPayload({
        version: version({
          id: 700,
          version_index: 7,
          base_sha: "first-head",
          head_sha: "third-head",
          label: null,
          reason: "source_diff_selection",
          metadata: { range_kind: "explicit_selection" }
        }),
        versions: initial.versions,
        files: [
          {
            additions: 1,
            deletions: 0,
            path: "app/models/second_custom_range.rb",
            status: "modified",
            patch: "@@ -1 +1 @@\n+second-custom-range"
          }
        ]
      })
    )
    expect(await screen.findByTitle("app/models/second_custom_range.rb")).toBeInTheDocument()
  })

  it("prefers the All changes full range even when the embedded payload version is a narrower range", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        version: version({ id: 100, version_index: 1, label: "Preview fixture", base_sha: "preview-base", head_sha: "preview-head" }),
        versions: [
          version({ id: 100, version_index: 1, label: "Preview fixture", base_sha: "preview-base", head_sha: "preview-head", files_count: 1 }),
          version({
            id: 200,
            version_index: 2,
            base_sha: "branch-base",
            head_sha: "branch-head",
            label: "All changes",
            reason: "source_diff",
            metadata: { range_kind: "all_changes" },
            files_count: 2
          })
        ],
        files: [
          {
            additions: 1,
            deletions: 0,
            path: "app/models/preview_fixture.rb",
            status: "modified",
            patch: "@@ -1 +1 @@\n+preview-fixture"
          }
        ]
      })
    )
    vi.mocked(fetchDiffReviewVersion).mockResolvedValue({
      ...version({
        id: 200,
        version_index: 2,
        base_sha: "branch-base",
        head_sha: "branch-head",
        label: "All changes",
        reason: "source_diff",
        metadata: { range_kind: "all_changes" },
        files_count: 2
      }),
      job_id: 42,
      default_ref: "main",
      diff_error: null,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/all_changes.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+all-changes"
        }
      ]
    })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([], 200))

    renderWorkspace()

    const selector = await screen.findByLabelText("Version")
    expect(selector).toHaveTextContent("All changes")
    expect(fetchDiffReviewVersion).toHaveBeenCalledWith(42, 200)
    expect(screen.getByTitle("app/models/all_changes.rb")).toBeInTheDocument()
    expect(screen.queryByTitle("app/models/preview_fixture.rb")).not.toBeInTheDocument()

    fireEvent.click(selector)
    expect(
      within(screen.getByRole("listbox", { name: "Version" })).getByRole("option", {
        name: /All changes - From main \(branch-\) to syrus\/issue-42 \(branch-\)/
      })
    ).toHaveAttribute("aria-selected", "true")
  })

  it("keeps latest-version review behavior working while comment history is enabled across review surfaces", async () => {
    const sourceDiffComment = comment({
      id: 1,
      surface: "job_source_diff",
      body: "Source diff comment should stay visible in review.",
      state: "submitted"
    })
    const draftReviewComment = comment({
      id: 2,
      body: "Draft review comment remains actionable."
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([sourceDiffComment, draftReviewComment]))
    const writes = captureReviewWrites({
      message: "Diff comments submitted as chat feedback.",
      workflow: { id: 7, trigger_kind: "chat_feedback", state: "queued" },
      comments: []
    })

    renderWorkspace()

    await screen.findByText("Source diff comment should stay visible in review.")
    fireEvent.click(screen.getByRole("button", { name: "Submit Feedback" }))

    await waitFor(() => {
      const queries = vi
        .mocked(fetchDiffReviewComments)
        .mock.calls.filter(([jobId]) => jobId === 42)
        .map(([, search]) => new URLSearchParams(search))
      expect(
        queries.some((query) => {
          const surfaces = query.get("surface")?.split(",")
          return query.get("all_versions") === "1" && surfaces?.includes("job_review_workspace") && surfaces.includes("job_source_diff")
        })
      ).toBe(true)
      expect(writes).toContainEqual(feedbackSubmission([2]))
    })
  })

  it("starts a discussion chat from the diff comment composer", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))
    const fetchSpy = vi.spyOn(window, "fetch").mockReturnValue(new Promise(() => {}))

    renderWorkspace()

    fireEvent.click(await screen.findByRole("button", { name: "Comment on app/models/user.rb:new:1" }))

    const composer = screen.getByTestId("diff-review-composer")
    fireEvent.change(within(composer).getByLabelText("Comment"), { target: { value: "Please add a regression spec." } })
    expect(within(composer).getByText("Moves this unposted draft into Job chat without creating a diff comment.")).toBeInTheDocument()
    fireEvent.click(within(composer).getByRole("button", { name: "Discuss in chat" }))

    await waitFor(() => {
      const request = fetchSpy.mock.calls.find(([url, init]) => url === "/api/v1/app/jobs/42/start_chat" && init?.method === "POST")
      expect(JSON.parse(String(request?.[1]?.body ?? "{}"))).toMatchObject({
        message_context: [
          "The operator opened this chat discussion from an unposted diff draft. No review comment was created.",
          "Job: JOB-42",
          "Revision: head-sha",
          "File: app/models/user.rb",
          "Side: new",
          "Selected line: 1",
          "Selected source: +new",
          "",
          "Surrounding diff hunk:",
          "```diff",
          "--- a/app/models/user.rb",
          "+++ b/app/models/user.rb",
          "@@ -1,2 +1,2 @@",
          "-old",
          "+new",
          "```"
        ].join("\n"),
        draft_note: "Please add a regression spec."
      })
    })

    // Still pending (the mock never resolves) -- the composer stays put showing
    // the in-flight state rather than disappearing before we know it worked.
    expect(await within(composer).findByRole("button", { name: "Starting..." })).toBeDisabled()
    expect(fetchSpy).not.toHaveBeenCalledWith(commentsPath, expect.objectContaining({ method: "POST" }))
  })

  it("keeps the draft and shows an error in the composer when starting a discussion chat fails", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(sourceDiffPayload())
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))
    const fetchSpy = vi.spyOn(window, "fetch").mockRejectedValue(new TypeError("Network unavailable"))

    renderWorkspace()

    fireEvent.click(await screen.findByRole("button", { name: "Comment on app/models/user.rb:new:1" }))

    const composer = screen.getByTestId("diff-review-composer")
    fireEvent.change(within(composer).getByLabelText("Comment"), { target: { value: "Please add a regression spec." } })
    fireEvent.click(within(composer).getByRole("button", { name: "Discuss in chat" }))

    await within(composer).findByText("Unable to start discussion.")

    // The draft survives the failure so the user can retry instead of losing it.
    expect(within(composer).getByLabelText("Comment")).toHaveValue("Please add a regression spec.")
    expect(fetchSpy).not.toHaveBeenCalledWith(commentsPath, expect.objectContaining({ method: "POST" }))
  })

  it("groups old comments under their own version section, keeps them out of the current diff, and switches to their anchored diff line", async () => {
    const oldComment = comment({
      id: 10,
      diff_review_version_id: 100,
      diff_review_version: version({ id: 100, version_index: 1 }),
      new_line: 1,
      anchor_key: "right::1",
      body: "Old v1 note."
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        version: version({ id: 200, version_index: 2, label: "Chat feedback #1" }),
        versions: [
          version({ id: 100, version_index: 1, label: "Initial implementation", comments_count: 1 }),
          version({ id: 200, version_index: 2, label: "Chat feedback #1", comments_count: 0 })
        ]
      })
    )
    vi.mocked(fetchDiffReviewVersion).mockResolvedValue({
      ...version({ id: 100, version_index: 1, label: "Initial implementation" }),
      job_id: 42,
      default_ref: "main",
      diff_error: null,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/user.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+new"
        }
      ]
    })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([oldComment], 200))

    renderWorkspace()

    await screen.findByText("Initial implementation")
    expect(screen.queryByTestId("diff-review-thread")).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "View in diff" }))

    await waitFor(() => expect(screen.getByLabelText("Version")).toHaveTextContent("Initial implementation"))
    expect(document.querySelector('[data-diff-anchor="right::1"]')).toBeInTheDocument()
    expect(await screen.findByTestId("diff-review-thread")).toBeInTheDocument()
    await waitFor(() => expect(HTMLElement.prototype.scrollIntoView).toHaveBeenCalled())
  })

  it("sprinkles chat feedback into the review conversation for the version it produced", async () => {
    const feedbackVersion = version({
      id: 200,
      version_index: 2,
      label: "Chat feedback #1",
      workflow_id: 77,
      trigger_kind: "chat_feedback"
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        version: feedbackVersion,
        versions: [version({ id: 100, label: "Initial implementation" }), feedbackVersion]
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([], 200))

    const payload = jobPayload()
    payload.feedback_history = [
      {
        kind: "chat_feedback",
        body: "Please keep the **empty state** concise.",
        created_at: "2026-10-25T10:00:00Z",
        state: "succeeded",
        feedback_source: null,
        workflow_id: 77,
        workflow_slug: "WF-77",
        workflow_path: "/jobs/42?tab=workflows#workflow-77"
      }
    ]

    renderWorkspace(payload)

    const feedback = await screen.findByTestId("review-chat-feedback")
    expect(feedback).toHaveTextContent("Chat feedback")
    expect(feedback).toHaveTextContent("Please keep the empty state concise.")
    expect(within(feedback).getByText("empty state").tagName).toBe("STRONG")
    expect(screen.queryByText("No review notes or comments.")).not.toBeInTheDocument()
    const conversation = feedback.closest("section") as HTMLElement
    expect(feedback.compareDocumentPosition(within(conversation).getByText("Chat feedback #1"))).toBe(Node.DOCUMENT_POSITION_PRECEDING)
  })

  it("shows chat feedback without a matching diff version in the currently viewed version", async () => {
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        version: version({ id: 100, label: "Initial implementation", workflow_id: 10 }),
        versions: [version({ id: 100, label: "Initial implementation", workflow_id: 10 })]
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([]))

    const payload = jobPayload()
    payload.feedback_history = [
      {
        kind: "chat_feedback",
        body: "Please handle the no-change outcome.",
        created_at: "2026-10-25T10:00:00Z",
        state: "running",
        feedback_source: null,
        workflow_id: 88,
        workflow_slug: "WF-88",
        workflow_path: "/jobs/42?tab=workflows#workflow-88"
      }
    ]

    renderWorkspace(payload)

    const feedback = await screen.findByTestId("review-chat-feedback")
    expect(feedback).toHaveTextContent("Please handle the no-change outcome.")
    expect(screen.queryByText("No review notes or comments.")).not.toBeInTheDocument()
    expect(within(feedback.closest("section") as HTMLElement).getByText("Initial implementation")).toBeInTheDocument()
  })

  it("sends historical comment mutations with the comment's own version id", async () => {
    const oldComment = comment({
      id: 12,
      diff_review_version_id: 100,
      diff_review_version: version({ id: 100, version_index: 1 }),
      body: "Old comment needing a reply."
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        version: version({ id: 200, version_index: 2 }),
        versions: [version({ id: 100, version_index: 1, comments_count: 1 }), version({ id: 200, version_index: 2 })]
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([oldComment], 200))
    const writes = captureReviewWrites(commentsPayload([comment({ id: 13, parent_id: 12, body: "Acknowledged." })]))

    renderWorkspace()

    await screen.findByText("Old comment needing a reply.")
    fireEvent.click(screen.getByRole("button", { name: "Reply" }))
    fireEvent.change(screen.getByLabelText("Reply"), { target: { value: "Acknowledged." } })
    fireEvent.click(screen.getByRole("button", { name: "Send reply" }))

    await waitFor(() => {
      expect(writes).toContainEqual({
        path: `${commentsPath}/12/reply?diff_review_version_id=100`,
        method: "POST",
        body: expect.objectContaining({ body: "Acknowledged." })
      })
    })
  })

  it("switches whole-review old comments to their version and focuses the sidebar record", async () => {
    const oldComment = comment({
      id: 11,
      anchor_kind: "review",
      path: null,
      side: null,
      new_line: null,
      anchor_key: "review",
      diff_review_version_id: 100,
      diff_review_version: version({ id: 100, version_index: 1 }),
      body: "Old whole-review note."
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        version: version({ id: 200, version_index: 2 }),
        versions: [version({ id: 100, version_index: 1, comments_count: 1 }), version({ id: 200, version_index: 2 })]
      })
    )
    vi.mocked(fetchDiffReviewVersion).mockResolvedValue({
      ...version({ id: 100, version_index: 1 }),
      job_id: 42,
      default_ref: "main",
      diff_error: null,
      files: sourceDiffPayload().files
    })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([oldComment], 200))

    renderWorkspace()

    await screen.findByText("Old whole-review note.")
    fireEvent.click(screen.getByRole("button", { name: "View in diff" }))

    await waitFor(() => expect(screen.getByLabelText("Version")).toHaveTextContent("Version 1"))
    await waitFor(() => {
      const note = screen.getByText(oldComment.body)
      expect(vi.mocked(HTMLElement.prototype.scrollIntoView).mock.contexts.some((target) => target instanceof HTMLElement && target.contains(note))).toBe(true)
    })
  })

  it("keeps a comment from another version out of a multi-version range's inline diff, grouped in the sidebar instead", async () => {
    const rangeVersions = [
      version({ id: 100, version_index: 1, base_sha: "branch-base", head_sha: "first-head", label: "Initial implementation", run_id: 11 }),
      version({ id: 200, version_index: 2, base_sha: "first-head", head_sha: "second-head", label: "Repair", run_id: 22 }),
      version({
        id: 300,
        version_index: 3,
        base_sha: "branch-base",
        head_sha: "third-head",
        label: "All changes",
        reason: "source_diff",
        metadata: { range_kind: "all_changes" }
      })
    ]
    const initial = sourceDiffPayload({
      version: rangeVersions[2],
      versions: rangeVersions,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/shared.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+shared"
        }
      ]
    })
    const range = sourceDiffPayload({
      version: version({
        id: 400,
        version_index: 4,
        base_sha: "first-head",
        head_sha: "third-head",
        label: null,
        reason: "source_diff_selection",
        metadata: { range_kind: "explicit_selection" }
      }),
      versions: rangeVersions,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/shared.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+shared"
        }
      ]
    })
    await stubSourceRanges(initial, { "first-head..third-head": range })
    const oldComment = comment({
      id: 20,
      diff_review_version_id: 100,
      diff_review_version: version({ id: 100, version_index: 1, label: "Initial implementation", run_id: 11 }),
      path: "app/models/shared.rb",
      new_line: 1,
      anchor_key: "right::1",
      body: "Comment anchored to the initial implementation version."
    })
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([oldComment], 300))
    vi.mocked(fetchDiffReviewVersion).mockResolvedValue({
      ...version({ id: 100, version_index: 1, label: "Initial implementation", run_id: 11 }),
      job_id: 42,
      default_ref: "main",
      diff_error: null,
      files: [
        {
          additions: 1,
          deletions: 0,
          path: "app/models/shared.rb",
          status: "modified",
          patch: "@@ -1 +1 @@\n+shared"
        }
      ]
    })

    renderWorkspace()

    await screen.findByText("Comment anchored to the initial implementation version.")
    expect(screen.queryByTestId("diff-review-thread")).not.toBeInTheDocument()

    const selector = await screen.findByLabelText("Version")
    fireEvent.click(selector)
    const listbox = screen.getByRole("listbox", { name: "Version" })
    const repairRange = within(listbox).getByRole("option", { name: /Repair - From main \(first-h\) to syrus\/issue-42 \(second-\)/ })
    fireEvent.click(within(repairRange).getByRole("button", { name: "From v2 RUN-22" }))

    await waitFor(() => expect(screen.getByLabelText("Version")).toHaveTextContent("v2 to v3"))
    expect(await screen.findByTitle("app/models/shared.rb")).toBeInTheDocument()
    // The range (v2's base .. All changes' head) is a brand new persisted
    // version distinct from the comment's own v1 -- it must never render
    // inline just because the file/line happens to coincide.
    expect(screen.queryByTestId("diff-review-thread")).not.toBeInTheDocument()
    expect(screen.getByText("Comment anchored to the initial implementation version.")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "View in diff" }))

    await waitFor(() => expect(screen.getByLabelText("Version")).toHaveTextContent("Initial implementation"))
    expect(document.querySelector('[data-diff-anchor="right::1"]')).toBeInTheDocument()
    expect(await screen.findByTestId("diff-review-thread")).toBeInTheDocument()
  })

  it("orders sidebar comment sections by version_index and marks only the currently displayed version", async () => {
    const currentComment = comment({
      id: 30,
      diff_review_version_id: 200,
      diff_review_version: version({ id: 200, version_index: 2, label: "Repair", run_id: 22 }),
      body: "Comment on the current version."
    })
    const oldComment = comment({
      id: 31,
      diff_review_version_id: 100,
      diff_review_version: version({ id: 100, version_index: 1, label: "Initial implementation", run_id: 11 }),
      body: "Comment on an earlier version."
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        version: version({ id: 200, version_index: 2, label: "Repair", run_id: 22 }),
        versions: [
          version({ id: 100, version_index: 1, label: "Initial implementation", run_id: 11, comments_count: 1 }),
          version({ id: 200, version_index: 2, label: "Repair", run_id: 22, comments_count: 1 })
        ]
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([oldComment, currentComment], 200))

    renderWorkspace()

    await screen.findByText("Comment on the current version.")
    const sidebar = screen.getByTestId("review-comments-panel")
    expect(within(sidebar).getByText("Comment on an earlier version.")).toBeInTheDocument()

    const sidebarText = sidebar.textContent || ""
    expect(sidebarText.indexOf("Initial implementation")).toBeLessThan(sidebarText.indexOf("Repair"))
    expect(within(sidebar).getAllByText("Currently viewing")).toHaveLength(1)
  })

  it("groups all-version review notes and comments by version while keeping each version ordered", async () => {
    const oldComment = comment({
      id: 31,
      diff_review_version_id: 100,
      diff_review_version: version({ id: 100, version_index: 1, label: "Initial implementation", run_id: 11 }),
      body: "Earlier version comment."
    })
    const currentComment = comment({
      id: 32,
      diff_review_version_id: 200,
      diff_review_version: version({ id: 200, version_index: 2, label: "Repair", run_id: 22 }),
      new_line: 2,
      anchor_key: "right::2",
      body: "Current version human comment."
    })
    vi.mocked(fetchJobSourceDiff).mockResolvedValue(
      sourceDiffPayload({
        version: version({ id: 200, version_index: 2, label: "Repair", run_id: 22 }),
        versions: [
          version({ id: 100, version_index: 1, label: "Initial implementation", run_id: 11, comments_count: 1 }),
          version({ id: 200, version_index: 2, label: "Repair", run_id: 22, comments_count: 1 })
        ],
        review_annotations: {
          annotations: {},
          ranges: {
            "app/models/user.rb": [
              {
                id: "cognitive_review_note:9",
                component: "cognitive_review/note_marker",
                path: "app/models/user.rb",
                side: "new",
                start_line: 1,
                end_line: 1,
                title: "Current version review note",
                body: "The note comes before the current comment."
              }
            ]
          },
          panels: [
            reviewNotePanel({
              noteId: 9,
              versionId: 200,
              title: "Current version review note",
              explanation: "The note comes before the current comment.",
              path: "app/models/user.rb",
              startLine: 1
            })
          ],
          sidebar_panels: [
            reviewNotePanel({
              noteId: 8,
              versionId: 100,
              title: "Earlier version review note",
              explanation: "Older review note still belongs in the unified sidebar.",
              path: "app/models/user.rb",
              startLine: 1
            }),
            reviewNotePanel({
              noteId: 9,
              versionId: 200,
              title: "Current version review note",
              explanation: "The note comes before the current comment.",
              path: "app/models/user.rb",
              startLine: 1
            })
          ],
          actions: [],
          counts: [{ id: "cognitive_review.open", label: "Review Notes", value: 1, tone: "warning" }],
          sidebar_counts: [{ id: "cognitive_review.open", label: "Review Notes", value: 2, tone: "warning" }]
        }
      })
    )
    vi.mocked(fetchDiffReviewComments).mockResolvedValue(commentsPayload([currentComment, oldComment], 200))

    renderWorkspace()

    await screen.findByText("Current version review note")
    const sidebar = screen.getByTestId("review-comments-panel")
    // Human comments load independently of the diff's review notes.
    await within(sidebar).findByText("Current version human comment.")
    const sidebarText = sidebar.textContent || ""

    expect(sidebarText.indexOf("Initial implementation")).toBeLessThan(sidebarText.indexOf("Repair"))
    expect(sidebarText.indexOf("Earlier version review note")).toBeGreaterThan(sidebarText.indexOf("Initial implementation"))
    expect(sidebarText.indexOf("Earlier version review note")).toBeLessThan(sidebarText.indexOf("Repair"))
    expect(sidebarText.indexOf("Current version review note")).toBeLessThan(sidebarText.indexOf("Current version human comment."))
    expect(within(sidebar).getByText("Review Notes: 2")).toBeInTheDocument()
    expect(document.querySelector('[data-diff-review-annotation-ids~="cognitive_review_note:9"]')).toBeInTheDocument()
    expect(document.querySelector('[data-diff-review-annotation-ids~="cognitive_review_note:8"]')).not.toBeInTheDocument()
    expect(within(sidebar).getAllByText("Currently viewing")).toHaveLength(1)
  })
})

function reviewNotePanel({
  explanation,
  noteId,
  path,
  startLine,
  title,
  versionId
}: {
  explanation: string
  noteId: number
  path: string
  startLine: number
  title: string
  versionId?: number
}): JobSourceDiffPayload["review_annotations"]["panels"][number] {
  return {
    id: `cognitive_review.note.${noteId}`,
    ...(versionId != null ? { diff_review_version_id: versionId } : {}),
    component: "cognitive_review/note_panel",
    title,
    body: explanation,
    props: {
      hide_header: true,
      ...(versionId != null ? { diff_review_version_id: versionId } : {}),
      total: 1,
      notes: [
        {
          note_id: noteId,
          job_id: 42,
          path,
          side: "new",
          start_line: startLine,
          end_line: startLine,
          title,
          explanation
        }
      ]
    }
  }
}

function sourceDiffPayload(overrides: Partial<JobSourceDiffPayload> = {}): JobSourceDiffPayload {
  return {
    job_id: 42,
    base_ref: "base-sha",
    head_ref: "head-sha",
    base_sha: "base-sha",
    head_sha: "head-sha",
    merge_base_sha: "base-sha",
    default_ref: "main",
    branch_commits: [],
    truncated: false,
    diff_error: null,
    step_diff_fallback: false,
    version: version(),
    versions: [version()],
    review_annotations: {
      annotations: {},
      ranges: {},
      panels: [],
      actions: [],
      counts: []
    },
    files: [
      {
        additions: 1,
        deletions: 1,
        path: "app/models/user.rb",
        status: "modified",
        patch: [
          "diff --git a/app/models/user.rb b/app/models/user.rb",
          "--- a/app/models/user.rb",
          "+++ b/app/models/user.rb",
          "@@ -1,2 +1,2 @@",
          "-old",
          "+new"
        ].join("\n")
      },
      {
        additions: 1,
        deletions: 0,
        path: "app/models/run.rb",
        status: "modified",
        patch: [
          "diff --git a/app/models/run.rb b/app/models/run.rb",
          "--- a/app/models/run.rb",
          "+++ b/app/models/run.rb",
          "@@ -4,1 +4,2 @@",
          " context",
          "+added"
        ].join("\n")
      }
    ],
    ...overrides
  }
}

function sourceDiffPayloadWithCognitiveReviewRisk(overrides: Partial<JobSourceDiffPayload> = {}): JobSourceDiffPayload {
  return sourceDiffPayload({
    review_annotations: {
      annotations: {},
      ranges: {
        "app/models/user.rb": [
          {
            id: "cognitive_review_note:7",
            path: "app/models/user.rb",
            side: "new",
            start_line: 1,
            end_line: 1,
            title: "Inspect this branch",
            body: "The provider flagged this range.",
            tone: "warning"
          }
        ]
      },
      panels: [],
      actions: [],
      counts: [{ id: "cognitive_review.open", label: "Open notes", value: 1, tone: "warning" }]
    },
    ...overrides
  })
}

function sourceDiffPayloadWithReviewNotes({ state = "open" }: { state?: "open" | "acknowledged" | "discussed" } = {}): JobSourceDiffPayload {
  const handled = state === "acknowledged" || state === "discussed"
  const tone = handled ? "success" : "warning"
  const note = {
    note_id: 7,
    job_id: 42,
    path: "app/models/user.rb",
    side: "new" as const,
    start_line: 1,
    end_line: 1,
    title: "Inspect this branch",
    summary: "Branch state risk",
    explanation: "The provider flagged this range.",
    handled,
    open_unhandled: !handled,
    state
  }

  return sourceDiffPayload({
    review_annotations: {
      annotations: {},
      ranges: {
        "app/models/user.rb": [
          {
            id: "cognitive_review_note:7",
            component: "cognitive_review/note_marker",
            marker_component: "cognitive_review/note_marker",
            inline_component: "cognitive_review/note_panel",
            path: "app/models/user.rb",
            side: "new",
            start_line: 1,
            end_line: 1,
            title: "Inspect this branch",
            body: "The provider flagged this range.",
            tone,
            props: note
          }
        ]
      },
      panels: [
        {
          id: "cognitive_review.summary",
          component: "cognitive_review/note_panel",
          props: {
            total: 1,
            rollup: {
              total_flagged_ranges: 1,
              open_unhandled_count: handled ? 0 : 1,
              acknowledged_count: state === "acknowledged" ? 1 : 0,
              discussed_count: state === "discussed" ? 1 : 0,
              user_commented_count: 0,
              dismissed_count: 0,
              handled_count: handled ? 1 : 0,
              zero_note_state: false
            },
            notes: [note]
          }
        }
      ],
      actions: [],
      counts: [
        { id: "cognitive_review.total", label: "Flagged ranges", value: 1 },
        { id: "cognitive_review.open", label: "Open notes", value: handled ? 0 : 1, tone: handled ? "success" : "warning" },
        { id: "cognitive_review.handled", label: "Acknowledged", value: handled ? 1 : 0, tone: "success" },
        { id: "cognitive_review.dismissed", label: "Dismissed", value: 0 }
      ]
    }
  })
}

function sourceDiffPayloadWithCoverageAnnotations(overrides: Partial<JobSourceDiffPayload> = {}): JobSourceDiffPayload {
  return sourceDiffPayload({
    coverage_annotations: {
      "app/models/user.rb": { "1": "covered" },
      "app/models/run.rb": { "5": "uncovered" }
    },
    ...overrides
  })
}

function orderedRangeVersions(): NonNullable<JobSourceDiffPayload["version"]>[] {
  return [
    version({ id: 100, version_index: 1, base_sha: "branch-base", head_sha: "first-head", label: "Initial implementation", run_id: 11 }),
    version({ id: 200, version_index: 2, base_sha: "first-head", head_sha: "second-head", label: "Repair", run_id: 22 }),
    version({ id: 300, version_index: 3, base_sha: "second-head", head_sha: "third-head", label: "Follow-up", run_id: 33 }),
    version({ id: 400, version_index: 4, base_sha: "third-head", head_sha: "fourth-head", label: "Final", run_id: 44 }),
    version({
      id: 500,
      version_index: 5,
      base_sha: "branch-base",
      head_sha: "fourth-head",
      label: "All changes",
      reason: "source_diff",
      metadata: { range_kind: "all_changes" }
    })
  ]
}

function version(overrides: Partial<NonNullable<JobSourceDiffPayload["version"]>> = {}): NonNullable<JobSourceDiffPayload["version"]> {
  return {
    id: 100,
    job_id: 42,
    version_index: 1,
    base_sha: "base-sha",
    head_sha: "head-sha",
    base_ref: "main",
    head_ref: "syrus/issue-42",
    workflow_id: null,
    workflow: null,
    run_id: null,
    trigger_kind: "initial",
    label: "Version 1",
    reason: "initial",
    truncated: false,
    files_count: 2,
    comments_count: 0,
    metadata: {},
    created_at: null,
    ...overrides
  }
}

function commentsPayload(comments: DiffReviewComment[], selectedVersionId = 100): DiffReviewCommentsPayload {
  return { job_id: 42, diff_review_version_id: selectedVersionId, latest_version_id: selectedVersionId, comments }
}

function comment(overrides: Partial<DiffReviewComment> = {}): DiffReviewComment {
  return {
    id: 1,
    job_id: 42,
    diff_review_version_id: 100,
    diff_review_version: version(),
    parent_id: null,
    user_id: 5,
    user: { id: 5, display_name: "Ada", email_address: "ada@example.com", avatar_url: null },
    workflow_id: null,
    workflow: null,
    run_id: null,
    surface: "job_review_workspace",
    base_ref: "base-sha",
    head_ref: "head-sha",
    anchor_kind: "line",
    path: "app/models/user.rb",
    side: "right",
    old_line: null,
    new_line: 2,
    anchor_key: "right::2",
    diff_hunk: "@@ -1,2 +1,2 @@\n-old\n+new",
    context: {},
    body: "Please add a regression spec.",
    state: "draft",
    created_at: null,
    updated_at: null,
    submitted_at: null,
    resolved_at: null,
    superseded_at: null,
    ...overrides
  }
}

function jobPayload(): JobDetailPayload {
  return {
    job: {
      id: 42,
      state: "implemented",
      summary_state: "implemented"
    },
    repository: {
      id: 1,
      slug: "acme/widgets",
      owner: "acme",
      name: "widgets",
      default_branch: "main",
      review_policy: "self",
      feedback_policy: "confirm",
      main_health: "healthy",
      landing_paused: false,
      main_branch_repair_blocks_work: false,
      repository_path: "/repositories/1",
      edit_repository_path: "/repositories/1/edit"
    },
    epic: null,
    origin_chat: null,
    pinned: false,
    tags: [],
    tag_options: [],
    dependencies: [],
    dependents: [],
    unsatisfied_dependencies: [],
    dependency_target_options: [],
    epic_dependency_target_options: [],
    attachments: [],
    pr_links: [],
    typed_artifacts: [],
    coverage: null,
    summary: { run_id: 9, text: "Implemented the requested change.", finished_at: null },
    test_plan: { workflow_id: 2, steps: ["Review the diff"], notes: null },
    feedback_history: [],
    pending_feedback: [],
    landing_queue_entry: null,
    preview: null,
    deploy: null,
    workflows: [],
    workflows_pagination: { page: 1, per_page: 20, total_workflows: 0, total_pages: 0, first_item: 0, last_item: 0, previous_path: null, next_path: null },
    actions: {} as JobDetailPayload["actions"],
    paths: {} as JobDetailPayload["paths"]
  } as unknown as JobDetailPayload
}
