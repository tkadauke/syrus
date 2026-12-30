import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { jsonResponse } from "../../testSupport"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import type { DiffReviewComment, DiffReviewCommentsPayload } from "../../api/jobs"
import { useDiffReviewFeedback } from "./DiffReviewFeedback"

const file = {
  path: "app/models/job.rb",
  patch: "@@ -1 +1 @@\n-old\n+new",
  status: "modified"
}

const comment: DiffReviewComment = {
  id: 7,
  job_id: 1,
  diff_review_version_id: 2,
  diff_review_version: null,
  parent_id: null,
  user_id: 1,
  user: { id: 1, display_name: "Ada", email_address: "ada@example.com", avatar_url: null },
  workflow_id: null,
  workflow: null,
  run_id: null,
  surface: "job_review",
  base_ref: "main",
  head_ref: "feature",
  anchor_kind: "line",
  path: file.path,
  side: "right",
  old_line: null,
  new_line: 1,
  anchor_key: "right::1",
  diff_hunk: file.patch,
  context: {},
  body: "Original draft",
  state: "draft",
  created_at: null,
  updated_at: null,
  submitted_at: null,
  resolved_at: null,
  superseded_at: null
}

const payload: DiffReviewCommentsPayload = {
  job_id: 1,
  diff_review_version_id: 2,
  latest_version_id: 2,
  comments: [comment]
}

function FeedbackHarness({ includeAllVersions = false, viewedVersionId = 2 }: { includeAllVersions?: boolean; viewedVersionId?: number }) {
  const feedback = useDiffReviewFeedback({
    diffReviewVersionId: viewedVersionId,
    includeAllVersions,
    enabled: true,
    jobId: 1,
    surface: "job_review"
  })

  return (
    <>
      {feedback.panel}
      <button onClick={() => feedback.onStartEditThread({ id: comment.id, body: comment.body, state: comment.state })} type="button">
        Start inline edit
      </button>
      {feedback.editingThreadId === comment.id ? (
        <div>
          <textarea aria-label="Inline edit" onChange={(event) => feedback.onChangeEditingThreadBody(event.target.value)} value={feedback.editingThreadBody} />
          <button onClick={feedback.onSaveEditThread} type="button">
            Save inline edit
          </button>
          {feedback.editingThreadError ? <p>{feedback.editingThreadError}</p> : null}
        </div>
      ) : null}
    </>
  )
}

function renderFeedback(props: { includeAllVersions?: boolean; viewedVersionId?: number } = {}) {
  const client = new QueryClient({ defaultOptions: { mutations: { retry: false }, queries: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <FeedbackHarness {...props} />
    </QueryClientProvider>
  )
}

describe("diff review mutation failures", () => {
  beforeEach(() => {
    vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
      const path = String(url).split("?")[0]
      if (path === "/api/v1/app/jobs/1/diff_review_comments/7" && init?.method === "PATCH") {
        throw new TypeError("Network unavailable")
      }
      if (path === "/api/v1/app/jobs/1/diff_review_comments/7/resolve" && init?.method === "POST") {
        throw new TypeError("Network unavailable")
      }
      return jsonResponse(payload)
    })
  })

  afterEach(() => vi.restoreAllMocks())

  it("shows a failed inline edit and preserves its draft", async () => {
    renderFeedback()

    await screen.findByText("Original draft")
    fireEvent.click(screen.getByRole("button", { name: "Start inline edit" }))
    const editor = screen.getByLabelText("Inline edit")
    fireEvent.change(editor, { target: { value: "Revised draft" } })
    fireEvent.click(screen.getByRole("button", { name: "Save inline edit" }))

    expect(await screen.findByText("Unable to update diff comment.")).toBeInTheDocument()
    expect(screen.getByLabelText("Inline edit")).toHaveValue("Revised draft")
  })

  it("shows a failed resolve beside the affected comment", async () => {
    renderFeedback()

    fireEvent.click(await screen.findByRole("button", { name: "Resolve" }))

    await waitFor(() => expect(screen.getByText("Unable to resolve diff comment.")).toBeInTheDocument())
    expect(screen.getByText("Original draft").closest("[data-diff-review-comment-id]")).toHaveTextContent("Unable to resolve diff comment.")
  })

  it("enables Submit Feedback for a draft belonging to another version when all versions are loaded", async () => {
    renderFeedback({ includeAllVersions: true, viewedVersionId: 3 })

    await screen.findByText("Original draft")
    expect(screen.getByRole("button", { name: "Submit Feedback" })).toBeEnabled()
  })

  it("keeps Submit Feedback disabled for another version's draft when not loading all versions", async () => {
    renderFeedback({ viewedVersionId: 3 })

    await screen.findByText("Original draft")
    expect(screen.getByRole("button", { name: "Submit Feedback" })).toBeDisabled()
  })
})
