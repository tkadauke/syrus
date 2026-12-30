import { expectCatalogExamples } from "../../../../../spec/support/toolCardAssertions"
import { render, screen } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import type { ChatPendingActionInline } from "@app/api/chats"
import { toolCardContextForExample, type ToolCardContext } from "@app/pluginToolCards"
import { normalizedToolCardParsedResult } from "@app/toolCardParsing"
import { redactToolCardValue } from "@app/toolCardSecurity"
import { normalizedToolName } from "../toolRendering"
import card, { examples } from "./wake_provider_admission"
import i18n from "../../../i18n"

const result = {
  pending_confirmation_id: 501,
  pending_action_id: 501,
  state: "pending",
  reason: "**Capacity recovered** after reviewing provider evidence.",
  message: "Wake 12 queued codex workflows and 3 delayed auto-retries?",
  observed_preview: {
    provider: "codex",
    workflow_ids: Array.from({ length: 12 }, (_, index) => index + 1),
    workflow_count: 12,
    auto_retry_attempt_ids: [71, 72, 73],
    auto_retry_count: 3
  }
}

function context(parsedResult: unknown, overrides: Partial<ToolCardContext> = {}): ToolCardContext {
  return {
    toolName: "wake_provider_admission",
    input: { provider: "codex", user_id: 9, reason: "**Capacity recovered** after reviewing provider evidence." },
    resultBody: "",
    resultError: false,
    parsedResult: redactToolCardValue(parsedResult),
    ...overrides
  }
}

function liveAction(state: ChatPendingActionInline["state"]): ChatPendingActionInline {
  return {
    id: 501,
    action: "wake_provider_admission",
    state,
    label: "Wake provider admission",
    detail: null,
    app_confirm_path: "/api/v1/app/chats/1/pending_actions/501/confirm",
    app_reject_path: "/api/v1/app/chats/1/pending_actions/501/reject"
  }
}

describe("wake_provider_admission tool card", () => {
  it("exports catalog fixtures for every reviewable action state", () => {
    expectCatalogExamples(examples, ["pending_scoped_wake", "confirmed_scoped_wake", "rejected_all_users_wake", "preview_error"])

    for (const example of examples) {
      const exampleContext = toolCardContextForExample(card.toolName, example)
      expect(card.renderExpanded(exampleContext), example.id).not.toBeNull()
    }
  })

  it("renders scoped inputs and labelled preview counts from structured content", () => {
    const rawName = "mcp__syrus-chat-sidecar__wake_provider_admission"
    const parsedResult = normalizedToolCardParsedResult({ structured_content: result })

    expect(normalizedToolName(rawName)).toBe(card.toolName)
    render(<>{card.renderExpanded(context(parsedResult))}</>)

    expect(screen.getByText("codex")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "9" })).toHaveAttribute("href", "/admin/users/9")
    expect(screen.getAllByText("Capacity recovered").length).toBeGreaterThan(0)
    expect(screen.getByText("Queued workflows").nextElementSibling).toHaveTextContent("12")
    expect(screen.getByText("Delayed auto-retries").nextElementSibling).toHaveTextContent("3")
    expect(screen.getByText("pending")).toBeInTheDocument()
  })

  it("resolves field and empty-state labels after a live locale switch", async () => {
    await i18n.changeLanguage("de")
    try {
      render(<>{card.renderExpanded(context(result, { input: { provider: "codex", reason: "Recovered." } }))}</>)
      expect(screen.getByText("Benutzerbereich")).toBeInTheDocument()
      expect(screen.getByText("Alle Benutzer")).toBeInTheDocument()
      expect(screen.getByText("Ziele und Parameter")).toBeInTheDocument()
      expect(screen.getAllByText("Grund").length).toBeGreaterThan(0)
      expect(screen.getByText("Voraussichtliche Auswirkung")).toBeInTheDocument()
      expect(screen.getByText("Workflows in der Warteschlange").nextElementSibling).toHaveTextContent("12")
      expect(screen.getByText("Verzögerte automatische Wiederholungen").nextElementSibling).toHaveTextContent("3")
      expect(screen.getByText("12 wartende codex-Workflows und 3 verzögerte automatische Wiederholungen aufwecken?")).toBeInTheDocument()
    } finally {
      await i18n.changeLanguage("en")
    }
  })

  it("uses count-driven singular action copy", async () => {
    await i18n.changeLanguage("de")
    try {
      const singularResult = {
        ...result,
        observed_preview: { ...result.observed_preview, workflow_count: 1, auto_retry_count: 1 }
      }
      expect(card.collapsedSummary?.(context(singularResult))).toBe("1 wartenden codex-Workflow und 1 verzögerte automatische Wiederholung aufwecken?")
    } finally {
      await i18n.changeLanguage("en")
    }
  })

  it("normalizes a content text JSON envelope and shows an unscoped wake", () => {
    const envelope = { content: [{ type: "text", text: JSON.stringify(result) }] }
    const parsedResult = normalizedToolCardParsedResult(envelope)

    render(<>{card.renderExpanded(context(parsedResult, { input: { provider: "claude", reason: "Recovered." } }))}</>)

    expect(screen.getByText("claude")).toBeInTheDocument()
    expect(screen.getByText("All users")).toBeInTheDocument()
    expect(screen.getByText("Queued workflows").nextElementSibling).toHaveTextContent("12")
  })

  it.each(["confirmed", "rejected"] as const)("prefers the live %s state", (state) => {
    render(<>{card.renderExpanded(context(result, { livePendingAction: liveAction(state) }))}</>)

    expect(screen.getByText(state)).toBeInTheDocument()
    expect(screen.queryByText("pending")).not.toBeInTheDocument()
  })

  it("renders errors with the requested inputs and without preview counts", () => {
    render(<>{card.renderExpanded(context({ content: [{ type: "text", text: "Provider admission preview failed" }] }, { resultError: true }))}</>)

    expect(screen.getByText("failed")).toBeInTheDocument()
    expect(screen.getByText("Provider admission preview failed")).toBeInTheDocument()
    expect(screen.getByText("codex")).toBeInTheDocument()
    expect(screen.queryByText("Queued workflows")).not.toBeInTheDocument()
  })
})
