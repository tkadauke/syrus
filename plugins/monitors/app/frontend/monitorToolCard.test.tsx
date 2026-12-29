import { render, screen } from "@testing-library/react"
import i18n from "i18next"
import { ToolGroup } from "@app/routes/chat/MessageCards"
import { toolResultPresentation } from "@app/routes/chat/toolRendering"
import { describe, expect, it } from "vitest"
import type { ToolCardContext } from "@app/pluginToolCards"
import { monitorToolCard, monitorToolCardExamples, type MonitorToolName } from "./monitorToolCard"

const TOOLS: MonitorToolName[] = [
  "monitor_list",
  "monitor_show",
  "monitor_runs",
  "monitor_targets",
  "monitor_dry_run",
  "monitor_create",
  "monitor_update",
  "monitor_pause",
  "monitor_resume",
  "monitor_run_now",
  "monitor_acknowledge",
  "monitor_investigate"
]

function context(toolName: MonitorToolName, overrides: Partial<ToolCardContext> = {}): ToolCardContext {
  return { toolName, resultBody: "", resultError: false, parsedResult: null, ...overrides }
}

const refusal = { error: { code: "dry_run_required", message: "A definition must pass a dry run first.", issues: [] } }

describe("monitor tool cards", () => {
  it.each([
    ["monitor_investigate", "Investigate failure (pending)"],
    ["monitor_acknowledge", "Acknowledge failure (pending)"]
  ])("translates %s on the first collapsed render after a cold start", async (name, expected) => {
    const language = i18n.language
    const bundle = i18n.getResourceBundle(language, "monitors")
    const state = (i18n.services.backendConnector as unknown as { state: Record<string, number> }).state
    i18n.removeResourceBundle(language, "monitors")
    delete state[`${language}|monitors`]
    try {
      const body = JSON.stringify({ failure_id: 9, pending_action_id: 507, state: "pending" })
      const result = toolResultPresentation(name, body)
      const call = {
        message_id: 1,
        tool_name: name,
        raw_name: name,
        detail: "",
        display_label: name,
        progress_label: "Running",
        raw_payload: {},
        result_body: body,
        result_error: false,
        result_kind: result.kind,
        result_summary: result.summary
      }
      render(<ToolGroup item={{ type: "tool_group", tool: name, calls: [call] }} />)
      expect(await screen.findByTestId("tool-group-preview")).toHaveTextContent(expected)
    } finally {
      i18n.addResourceBundle(language, "monitors", bundle)
    }
  })

  it("registers one card under every tool's exact name, with examples", () => {
    for (const toolName of TOOLS) {
      expect(monitorToolCard(toolName).toolName).toBe(toolName)
      expect(monitorToolCardExamples(toolName).length).toBeGreaterThan(0)
    }
  })

  it("summarizes a typed refusal by its code and shows its message", () => {
    for (const toolName of TOOLS) {
      const card = monitorToolCard(toolName)
      const refused = context(toolName, { parsedResult: refusal, resultError: true })

      expect(card.collapsedSummary?.(refused)).toBe("Refused: dry_run_required")
    }

    render(<>{monitorToolCard("monitor_create").renderExpanded(context("monitor_create", { parsedResult: refusal, resultError: true }))}</>)
    expect(screen.getByText("A definition must pass a dry run first.")).toBeInTheDocument()
  })

  it("summarizes reads in one line", () => {
    expect(monitorToolCard("monitor_list").collapsedSummary?.(context("monitor_list", { parsedResult: { monitors: [{}, {}], total: 2 } }))).toBe("2 monitors")
    expect(monitorToolCard("monitor_targets").collapsedSummary?.(context("monitor_targets", { parsedResult: { targets: [{}] } }))).toBe("1 targets")
    expect(monitorToolCard("monitor_runs").collapsedSummary?.(context("monitor_runs", { parsedResult: { runs: [{}, {}, {}] } }))).toBe("3 runs")
  })

  it("shows a pending confirmation, the live state and the held-for-approval notice", () => {
    const parsedResult = {
      operation: "update",
      monitor: { id: 4, name: "Staging health" },
      version_number: 2,
      held_for_approval: true,
      pending_action_id: 502,
      state: "pending"
    }
    const card = monitorToolCard("monitor_update")

    expect(card.collapsedSummary?.(context("monitor_update", { parsedResult }))).toBe("Update monitor (pending)")
    render(<>{card.renderExpanded(context("monitor_update", { parsedResult }))}</>)

    expect(screen.getByText("This change loosens a check and needs operator approval before it takes effect.")).toBeInTheDocument()
    expect(screen.getByText("Version")).toBeInTheDocument()
  })

  it("renders nothing special for a payload it does not recognise", () => {
    expect(monitorToolCard("monitor_show").renderExpanded(context("monitor_show"))).toBeNull()
    expect(monitorToolCard("monitor_show").collapsedSummary?.(context("monitor_show"))).toBeNull()
  })

  it.each([{ failure_id: 9 }, { failure: { id: 9 } }, { incident: { id: 9 } }, { incident_id: 9 }, { failure_id: 9, incident: { id: 9 } }])(
    "shows one Failure for current and saved cards %j",
    (parsedResult) => {
      render(<>{monitorToolCard("monitor_acknowledge").renderExpanded(context("monitor_acknowledge", { parsedResult }))}</>)
      expect(screen.getByText("Failure")).toBeInTheDocument()
      expect(screen.getByText("9")).toBeInTheDocument()
    }
  )

  it("shows the investigation confirmation for a saved card, and refusals of a start", () => {
    const parsedResult = { operation: "investigate", incident: { id: 9 }, repository: "acme/app", pending_action_id: 507, state: "pending" }
    const card = monitorToolCard("monitor_investigate")

    expect(card.readOnly).toBe(false)
    expect(card.collapsedSummary?.(context("monitor_investigate", { parsedResult }))).toBe("Investigate failure (pending)")
    render(<>{card.renderExpanded(context("monitor_investigate", { parsedResult }))}</>)
    expect(screen.getByText("Investigate failure (pending)")).toBeInTheDocument()

    const refused = { error: { code: "investigation_already_started", message: "Incident already has an investigation (5).", issues: [] } }
    expect(card.collapsedSummary?.(context("monitor_investigate", { parsedResult: refused, resultError: true }))).toBe("Refused: investigation_already_started")
  })
})
