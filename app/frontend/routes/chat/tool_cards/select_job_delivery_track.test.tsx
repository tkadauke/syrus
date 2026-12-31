import { exampleById, expectCardField, expectCatalogExamples } from "../../../../../spec/support/toolCardAssertions"
import { render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it } from "vitest"
import type { ToolCardContext } from "@app/pluginToolCards"
import i18n from "@app/i18n"
import { normalizedToolCardParsedResult, normalizedToolName } from "../toolRendering"
import addEpicDependencyToolCard, { examples as addEpicDependencyExamples } from "./add_epic_dependency"
import selectJobDeliveryTrackToolCard, { examples } from "./select_job_delivery_track"

function context(overrides: Partial<ToolCardContext> = {}): ToolCardContext {
  return { toolName: "select_job_delivery_track", resultBody: "", resultError: false, parsedResult: null, ...overrides }
}

function normalizedContext(toolName: string, result: unknown, input: Record<string, unknown> = {}, resultError = false): ToolCardContext {
  return context({
    toolName: normalizedToolName(toolName),
    input,
    resultBody: JSON.stringify(result),
    resultError,
    parsedResult: normalizedToolCardParsedResult(result)
  })
}

function renderCard(cardContext: ToolCardContext) {
  return render(<MemoryRouter>{selectJobDeliveryTrackToolCard.renderExpanded(cardContext)}</MemoryRouter>)
}

describe("select_job_delivery_track tool card", () => {
  afterEach(async () => {
    await i18n.changeLanguage("en")
  })

  it("registers under the exact MCP tool name", () => {
    expect(selectJobDeliveryTrackToolCard.toolName).toBe("select_job_delivery_track")
  })

  it("summarizes the before/after track change", () => {
    const parsedResult = { job_id: 4225, previous_delivery_track: null, delivery_track: "staging", resolved_delivery_track: "staging" }
    expect(selectJobDeliveryTrackToolCard.collapsedSummary?.(context({ parsedResult }))).toBe("JOB-4225: Default (not stored) → staging")
  })

  it("renders a cleared track distinctly from its resolved default and links the Job", () => {
    const parsedResult = { job_id: 4225, previous_delivery_track: "staging", delivery_track: null, resolved_delivery_track: "default" }
    renderCard(context({ input: { job_id: 4225, track: "" }, parsedResult }))

    expect(screen.getByRole("link", { name: "JOB-4225" })).toHaveAttribute("href", "/jobs/4225")
    expect(screen.getByText("Clear to default")).toBeInTheDocument()
    expect(screen.getByText("staging")).toBeInTheDocument()
    expect(screen.getByText("Default (not stored)")).toBeInTheDocument()
    expect(screen.getByText("default")).toBeInTheDocument()
  })

  it("shows an unconfigured requested and stored name alongside its resolved fallback", () => {
    const parsedResult = { job_id: 4225, previous_delivery_track: "staging", delivery_track: "canary", resolved_delivery_track: "default" }
    renderCard(context({ input: { job_id: 4225, track: "canary" }, parsedResult }))

    expectCardField("Requested track", "canary")
    expectCardField("Stored track", "canary")
    expectCardField("Resolved track", "default")
  })

  it("uses shared normalizers for an mcp-prefixed text-content envelope", () => {
    const payload = {
      content: [
        { type: "text", text: JSON.stringify({ job_id: 4225, previous_delivery_track: null, delivery_track: "staging", resolved_delivery_track: "staging" }) }
      ]
    }
    const cardContext = normalizedContext("mcp__syrus-chat-sidecar__select_job_delivery_track", payload, { job_id: 4225, track: "staging" })

    expect(cardContext.toolName).toBe("select_job_delivery_track")
    expect(selectJobDeliveryTrackToolCard.collapsedSummary?.(cardContext)).toContain("→ staging")
    renderCard(cardContext)
    for (const field of ["Requested track", "Stored track", "Resolved track"]) expectCardField(field, "staging")
  })

  it("uses the shared structured-content normalization", () => {
    const payload = {
      content: [{ type: "text", text: "ignored fallback" }],
      structured_content: { job_id: 4225, previous_delivery_track: "staging", delivery_track: "canary", resolved_delivery_track: "default" }
    }
    const cardContext = normalizedContext("select_job_delivery_track", payload, { job_id: 4225, track: "canary" })

    renderCard(cardContext)
    expectCardField("Requested track", "canary")
    expectCardField("Stored track", "canary")
    expectCardField("Resolved track", "default")
  })

  it("renders an explicit error state", () => {
    const cardContext = context({ input: { job_id: 4225, track: "staging" }, resultBody: "Error: job is not open", resultError: true })

    expect(selectJobDeliveryTrackToolCard.collapsedSummary?.(cardContext)).toBe("Delivery track selection failed: Error: job is not open")
    renderCard(cardContext)
    expect(screen.getByText("Delivery track selection failed")).toBeInTheDocument()
    expect(screen.getByText("Error: job is not open")).toBeInTheDocument()
    expect(screen.getByText("Set delivery track to staging for JOB-4225")).toBeInTheDocument()
  })

  it("resolves localized delivery-track copy while retaining maintenance-card debt", async () => {
    const cardContext = context({ input: { job_id: 4225, track: "staging" }, resultBody: "Error: job is not open", resultError: true })

    expect(exampleById(examples, "configured_track").label).toBe("Configured delivery track")
    await i18n.changeLanguage("de")

    expect(selectJobDeliveryTrackToolCard.collapsedSummary?.(cardContext)).toBe("Auswahl des Auslieferungspfads fehlgeschlagen: Error: job is not open")
    expect(exampleById(examples, "configured_track").label).toBe("Konfigurierter Auslieferungspfad")
    expect(exampleById(addEpicDependencyExamples, "dependency_added").label).toBe("Abhängigkeit hinzugefügt")
    expect(
      addEpicDependencyToolCard.collapsedSummary?.({
        toolName: "add_epic_dependency",
        input: { epic_id: 42, depends_on_epic_id: 41 },
        parsedResult: { epic_id: 42, depends_on: [41] },
        resultBody: "",
        resultError: false
      })
    ).toBe("Dependency added · EPIC-42")
    render(
      <MemoryRouter>
        {addEpicDependencyToolCard.renderExpanded({
          toolName: "add_epic_dependency",
          input: { epic_id: 42, depends_on_epic_id: 41 },
          parsedResult: { epic_id: 42, depends_on: [41] },
          resultBody: "",
          resultError: false
        })}
      </MemoryRouter>
    )
    expect(screen.getByText("Dependency")).toBeInTheDocument()
    renderCard(cardContext)
    expect(screen.getByText("Auswahl des Auslieferungspfads fehlgeschlagen")).toBeInTheDocument()
    expect(screen.getByText(/Prüfe, ob der Job noch offen ist/)).toBeInTheDocument()
  })

  it("falls back to null for a malformed payload", () => {
    expect(selectJobDeliveryTrackToolCard.collapsedSummary?.(context({ parsedResult: { oops: true } }))).toBeNull()
    expect(selectJobDeliveryTrackToolCard.renderExpanded(context({ parsedResult: "not json" }))).toBeNull()
  })

  it("includes catalog examples for configured, cleared, fallback, and error states", () => {
    expectCatalogExamples(examples, ["configured_track", "cleared_to_default", "unconfigured_fallback", "closed_job_error"])
  })
})
