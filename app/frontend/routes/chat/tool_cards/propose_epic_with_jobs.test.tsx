import { expectCardField } from "../../../../../spec/support/toolCardAssertions"
import { render, screen } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import i18n from "@app/i18n"
import type { ToolCardContext } from "@app/pluginToolCards"
import { normalizedToolCardParsedResult, normalizedToolName } from "../toolRendering"
import proposeEpicWithJobsToolCard from "./propose_epic_with_jobs"

function context(overrides: Partial<ToolCardContext> = {}): ToolCardContext {
  return { toolName: "propose_epic_with_jobs", resultBody: "", resultError: false, parsedResult: null, ...overrides }
}

describe("propose_epic_with_jobs tool card", () => {
  it("registers under the exact MCP tool name", () => {
    expect(proposeEpicWithJobsToolCard.toolName).toBe("propose_epic_with_jobs")
  })

  it("summarizes the epic slug, state, and bundled Job count", () => {
    const parsedResult = {
      slug: "tier-2-cards",
      state: "proposed",
      kind: "epic",
      proposer: { type: "coworker", id: 7, label: "Maya", handle: "maya" },
      child_jobs: [
        { slug: "core-proposal-cards", state: "proposed" },
        { slug: "core-schedule-cards", state: "proposed" }
      ]
    }

    expect(proposeEpicWithJobsToolCard.collapsedSummary?.(context({ parsedResult }))).toBe("Epic proposal: tier-2-cards (proposed, 2 Jobs)")
  })

  it("summarizes the default success gate between Epic children", () => {
    const parsedResult = {
      slug: "release",
      state: "proposed",
      child_jobs: [
        { slug: "api", state: "proposed" },
        { slug: "ui", state: "proposed", depends_on: ["api"], dependency_requirements: [{ proposal_slug: "api", satisfaction_mode: "success" }] }
      ]
    }
    expect(proposeEpicWithJobsToolCard.collapsedSummary?.(context({ parsedResult }))).toContain("ui → api — success")
  })

  it("uses locale-aware count plurals while preserving proposal text", async () => {
    const previousLanguage = i18n.language
    const oneChild = { slug: "operator-slug", title: "Operator title", state: "proposed", child_jobs: [{ slug: "child", state: "proposed" }] }
    const twoChildren = { ...oneChild, child_jobs: [...oneChild.child_jobs, { slug: "child-two", state: "proposed" }] }

    try {
      await i18n.changeLanguage("de")
      expect(proposeEpicWithJobsToolCard.collapsedSummary?.(context({ parsedResult: oneChild }))).toBe("Epic-Vorschlag: Operator title (proposed, 1 Job)")
      expect(proposeEpicWithJobsToolCard.collapsedSummary?.(context({ parsedResult: twoChildren }))).toBe("Epic-Vorschlag: Operator title (proposed, 2 Jobs)")
    } finally {
      await i18n.changeLanguage(previousLanguage)
    }
  })

  it("shows a wrapping Job requirement instead of None when the Epic only depends on an unfiled Job", () => {
    const parsedResult = {
      slug: "dashboard",
      state: "proposed",
      dependency_requirements: [{ proposal_slug: "publish-dashboard-api", satisfaction_mode: "deployment_stage", required_deployment_stage_name: "production" }]
    }
    render(<>{proposeEpicWithJobsToolCard.renderExpanded(context({ parsedResult }))}</>)

    expect(proposeEpicWithJobsToolCard.collapsedSummary?.(context({ parsedResult }))).toContain("publish-dashboard-api — deployment stage · stage: production")
    expect(screen.queryByText("None")).not.toBeInTheDocument()
    const gate = screen.getByText("publish-dashboard-api — deployment stage · stage: production").parentElement
    expect(gate).toHaveClass("max-w-full", "[overflow-wrap:anywhere]")
    expect(gate).not.toHaveClass("whitespace-nowrap")
  })

  it("shows None for an Epic without prerequisites", () => {
    const parsedResult = { slug: "dashboard", state: "proposed", dependency_requirements: [] }
    render(<>{proposeEpicWithJobsToolCard.renderExpanded(context({ parsedResult }))}</>)
    expect(screen.getByText("None")).toBeInTheDocument()
  })

  it("renders titles, markdown, dependencies, execution, media, and a materialized child", () => {
    const parsedResult = {
      id: 10,
      slug: "tier-2-cards",
      title: "Tier 2 cards",
      description: "Build **complete** proposal cards.",
      state: "confirmed",
      kind: "epic",
      proposer: { type: "coworker", id: 7, label: "Maya", handle: "maya" },
      target_epic: { id: 292, number: 292, label: "the pending-action tool-card work" },
      depends_on: ["prep-work", "epic:8"],
      depends_on_job_ids: [15],
      dependency_requirements: [{ proposal_slug: "api", satisfaction_mode: "landed" }],
      child_jobs: [
        {
          id: 11,
          slug: "core-proposal-cards",
          title: "Core proposal cards",
          description: "Render JOB-12 and https://example.test/spec.",
          state: "confirmed",
          target_repo: "tkadauke/syrus",
          depends_on_job_ids: [12],
          dependency_requirements: [{ job_id: 12, satisfaction_mode: "deployment_stage", required_deployment_stage_name: "staging" }],
          planned_execution: { target_label: "//:test", capabilities: { os: ["linux"] } },
          provider: "codex",
          media: ["chat_image:42"],
          media_previews: [
            {
              id: "chat_image:42",
              kind: "chat_image",
              filename: "layout.png",
              content_type: "image/png",
              file_path: "/api/v1/app/chats/5/media/chat_images/42/file"
            }
          ],
          materialized: { kind: "job", job_id: 99, job_title: "Core proposal cards", job_state: "running" }
        },
        {
          id: 13,
          slug: "core-schedule-cards",
          title: "Schedule cards",
          description: "",
          state: "proposed",
          target_repo: "tkadauke/syrus",
          depends_on: ["core-proposal-cards"]
        }
      ]
    }

    render(<>{proposeEpicWithJobsToolCard.renderExpanded(context({ parsedResult }))}</>)

    expect(screen.getByRole("link", { name: "the pending-action tool-card work" })).toHaveAttribute("href", "/epics/292")
    expect(screen.getByText("Tier 2 cards")).toBeInTheDocument()
    expect(screen.getByText("Proposed by Maya @maya")).toBeInTheDocument()
    expect(screen.getByText("complete").tagName).toBe("STRONG")
    expect(screen.getByRole("link", { name: "EPIC-8" })).toHaveAttribute("href", "/epics/8")
    expect(screen.getByRole("link", { name: "JOB-15" })).toHaveAttribute("href", "/jobs/15")
    expect(screen.getAllByRole("link", { name: "JOB-12" }).length).toBeGreaterThan(0)
    expectCardField("Planned execution", "target: //:test · os:linux")
    expect(screen.getByText("api — landed")).toBeInTheDocument()
    expect(screen.getByText("JOB-12 — deployment stage · stage: staging")).toBeInTheDocument()
    expect(screen.getByRole("img", { name: "layout.png" })).toHaveAttribute("src", "/api/v1/app/chats/5/media/chat_images/42/file")
    expect(screen.getByRole("link", { name: "Core proposal cards" })).toHaveAttribute("href", "/jobs/99")
    expect(screen.getByText("No description provided.")).toBeInTheDocument()
    expect(screen.getAllByRole("button", { name: "Copy core-proposal-cards to clipboard" }).length).toBeGreaterThan(0)
    expect(screen.getByRole("button", { name: "Copy core-schedule-cards to clipboard" })).toBeInTheDocument()
    expect(screen.getAllByText("confirmed").length).toBeGreaterThan(0)
    expect(screen.getByText("proposed")).toBeInTheDocument()
    expect(screen.queryByText("Proposal #10")).not.toBeInTheDocument()
    expect(screen.queryByText("Proposal #11")).not.toBeInTheDocument()
  })

  it("accepts normalized Codex and Claude MCP envelopes", () => {
    const payload = { slug: "portable", title: "Portable", state: "proposed", child_jobs: [] }
    const codex = { structured_content: payload }
    const claude = { content: [{ type: "text", text: JSON.stringify(payload) }] }

    expect(normalizedToolName("mcp__syrus__propose_epic_with_jobs")).toBe("propose_epic_with_jobs")
    expect(proposeEpicWithJobsToolCard.collapsedSummary?.(context({ parsedResult: normalizedToolCardParsedResult(codex) }))).toBe(
      "Epic proposal: Portable (proposed, 0 Jobs)"
    )
    expect(proposeEpicWithJobsToolCard.collapsedSummary?.(context({ parsedResult: normalizedToolCardParsedResult(claude) }))).toBe(
      "Epic proposal: Portable (proposed, 0 Jobs)"
    )
  })

  it("falls back to null for a malformed payload", () => {
    const parsedResult = { oops: true }
    expect(proposeEpicWithJobsToolCard.collapsedSummary?.(context({ parsedResult }))).toBeNull()
    expect(proposeEpicWithJobsToolCard.renderExpanded(context({ parsedResult }))).toBeNull()
  })

  it("falls back to null for a non-object payload", () => {
    const parsedResult = "not json"
    expect(proposeEpicWithJobsToolCard.collapsedSummary?.(context({ parsedResult }))).toBeNull()
    expect(proposeEpicWithJobsToolCard.renderExpanded(context({ parsedResult }))).toBeNull()
  })

  it("shows where an Epic-chain insertion lands, including the tail variant", () => {
    const base = { slug: "splice", state: "proposed", kind: "epic", child_jobs: [] }
    const mid = { ...base, insertion: { insert_after_job_id: 5, insert_after_slug: "JOB-5", insert_before_job_id: 6, insert_before_slug: "JOB-6" } }
    const tail = { ...base, insertion: { insert_after_job_id: 5, insert_after_slug: "JOB-5", insert_before_job_id: null, insert_before_slug: null } }

    const { unmount } = render(<>{proposeEpicWithJobsToolCard.renderExpanded(context({ parsedResult: mid }))}</>)
    expect(screen.getByText("Inserted after JOB-5, before JOB-6")).toBeTruthy()
    unmount()
    render(<>{proposeEpicWithJobsToolCard.renderExpanded(context({ parsedResult: tail }))}</>)
    expect(screen.getByText("Inserted after JOB-5 (end of chain)")).toBeTruthy()
  })
})
