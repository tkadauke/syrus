import { render, screen } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import type { ToolCardRenderer } from "@app/pluginToolCards"
import { toolStatus } from "./toolWorkStatus"
import listJobs from "./tool_cards/list_jobs"
import searchJobs from "./tool_cards/search_jobs"
import readJob from "./tool_cards/read_job"
import readEpic from "./tool_cards/read_epic"
import updateJob from "./tool_cards/update_job"
import addDependency from "./tool_cards/add_job_dependency"

function context(card: ToolCardRenderer, parsedResult: unknown) {
  return { toolName: card.toolName, parsedResult, resultError: false, resultBody: "" }
}

const jobs = [
  { id: 1, state: "queued" },
  { id: 2, state: "running" },
  { id: 3, state: "landing" },
  { id: 4, state: "closed", work_status: { state: "closed", outcome: "merged", effective_state: "merged" } },
  { id: 5, state: "closed", closure_reason: "repair_exhausted" },
  { id: 6, state: "closed", issue_title: "Merged yesterday", summary_state: "running", work_status: { state: "running", outcome: "merged" } }
]

describe("recorded tool statuses", () => {
  it.each([
    [listJobs, "jobs"],
    [searchJobs, "results"]
  ] as const)("renders the same compact states in $toolName", (card, key) => {
    render(<>{card.renderExpanded(context(card, { [key]: jobs }))}</>)
    for (const [label, tone, motion] of [
      ["Queued", "info", null],
      ["Running", "info", "spin"],
      ["Landing", "info", "dock"],
      ["Merged", "success", null],
      ["Gave up", "danger", null],
      ["Closed", "neutral", null]
    ] as const) {
      const pill = screen.getByText(label).closest("[data-work-tone]")
      expect(pill).toHaveAttribute("data-work-tone", tone)
      const animations = pill!.querySelectorAll("[data-work-motion]")
      expect(animations).toHaveLength(motion ? 1 : 0)
      if (motion) expect(animations[0]).toHaveAttribute("data-work-motion", motion)
    }
    expect(screen.getByText("Queued").querySelector("svg")).toBeInTheDocument()
  })

  it.each([
    [listJobs, "jobs"],
    [searchJobs, "results"]
  ] as const)("shows blocked agents without a running spinner in $toolName", (card, key) => {
    const ctx = context(card, { [key]: [{ id: 1, state: "blocked", needs_attention: true }] })
    const { container } = render(<>{card.renderExpanded(ctx)}</>)
    expect(screen.getByText(/^blocked$/i)).toBeVisible()
    expect(screen.getByText("Needs attention")).toBeVisible()
    expect(container.querySelector("[data-work-motion]")).toBeNull()
  })

  it("counts only completed children and animates the landing stripe alone", () => {
    const { container } = render(<>{readEpic.renderExpanded(context(readEpic, { epic: { id: 7, state: "archived", landing: true }, child_jobs: jobs }))}</>)
    expect(screen.getByText("Child Jobs (1/6)")).toBeVisible()
    expect(screen.getByText("Archived").closest("[data-work-tone]")).toHaveAttribute("data-work-tone", "neutral")
    expect(container.querySelectorAll('[data-work-motion="fade"]')).toHaveLength(1)
    expect(container.querySelector('[data-work-motion="dock"]')).toBeNull()
    expect(container.querySelectorAll('[data-work-motion="spin"]')).toHaveLength(1)
  })

  it("shares the recorded outcome between the preview and the expanded Job", () => {
    const ctx = context(readJob, { job: jobs[3], latest_workflow: { id: 9, state: "failed" } })
    expect(readJob.collapsedSummary?.(ctx)).toBe("JOB-4 (Merged)")
    render(<>{readJob.renderExpanded(ctx)}</>)
    expect(screen.getByText("Merged")).toBeVisible()
    expect(screen.getByText("failed").closest("[data-work-tone]")).toBeNull()
  })

  it("keeps a successful edit distinct from its failed subject", () => {
    const ctx = context(updateJob, { job_id: 42, state: "failed", title: "New title" })
    expect(updateJob.collapsedSummary?.(ctx)).toBe("Updated · JOB-42")
    render(<>{updateJob.renderExpanded(ctx)}</>)
    expect(screen.getByText("success")).toBeVisible()
    expect(screen.getByText("Failed").closest("[data-work-tone]")).toHaveAttribute("data-work-tone", "danger")
  })

  it("keeps a dependency's closure evidence on the related Job", () => {
    render(
      <>
        {addDependency.renderExpanded(
          context(addDependency, {
            job_id: 2,
            depends_on_job_ids: [1, 3],
            depends_on_epic_ids: [],
            dependencies: [
              { id: 30, depends_on_job_id: 1, satisfaction_mode: "success", state: "closed", work_status: jobs[3].work_status },
              { id: 31, depends_on_job_id: 3, satisfaction_mode: "closed" }
            ]
          })
        )}
      </>
    )
    expect(screen.getByText("Merged").closest("[data-work-tone]")).toHaveAttribute("data-work-tone", "success")
  })

  it("keeps a structured-only dependency separate from the subject", () => {
    const job = { id: 7, state: "queued", dependencies: [{ id: 8, work_status: jobs[3].work_status }] }
    render(<>{readJob.renderExpanded(context(readJob, { job }))}</>)
    expect(screen.getByText("Queued")).toBeVisible()
    expect(screen.getByText("Merged")).toBeVisible()
    expect(screen.getByRole("link", { name: "JOB-8" })).toHaveAttribute("href", "/jobs/8")
  })

  it("accepts structured-only results and hides closure details for restricted records", () => {
    const ctx = context(readJob, { job: { id: 22, work_status: jobs[3].work_status } })
    expect(readJob.collapsedSummary?.(ctx)).toBe("JOB-22 (Merged)")
    render(<>{listJobs.renderExpanded(context(listJobs, { jobs: [{ id: 2, state: "closed", restricted: true, closure_reason: "pr_merged" }] }))}</>)
    expect(screen.getByText("Restricted")).toBeVisible()
    expect(screen.queryByText("pr_merged")).toBeNull()
  })

  it("ignores stale Epic activity and preserves restrictions", () => {
    expect(toolStatus("epic", { state: "ready", work_status: { state: "in_progress", effective_state: "landing" } }).key).toBe("ready")
    expect(toolStatus("job", { state: "closed", closure_reason: "pr_merged", restricted: true, needs_attention: true })).toMatchObject({
      key: "restricted",
      attention: false
    })
    expect(toolStatus("job", { state: "closed", summary_state: "merged" }).tone).toBe("neutral")
  })
})
