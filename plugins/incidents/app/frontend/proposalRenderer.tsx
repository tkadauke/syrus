import type { ToolCardRenderer } from "@app/pluginToolCards"
import { isPlainObject } from "@app/toolCardParsing"
import { DecisionCard, ProposalCard, ProposalUnavailable, type Request } from "./Decisions"

// The catalog supplies this synthetic chat context separately from the tool payload.
const catalogChat = "incident-proposal-example"
const pendingExample: Request = {
  id: 12,
  action: "file",
  revision: "example",
  proposal: { title: "Checkout requests are timing out", level: "L2", impact: "Customers cannot complete orders." },
  repositories: ["example/checkout"],
  rationale: "The failures affect multiple regions.",
  evidence: "Three consecutive checkout probes timed out.",
  requester: { actor_kind: "agent", user_id: 4, run_id: null, created_at: "2026-01-01T12:00:00Z" },
  decision: null,
  can_decide: false,
  can_withdraw: false
}

export function proposalRenderer(toolName: string): ToolCardRenderer {
  return {
    toolName,
    readOnly: toolName === "incident_proposal_status",
    renderExpanded({ chatSessionId, parsedResult, resultError }) {
      if (chatSessionId === catalogChat) return resultError ? <ProposalUnavailable /> : <DecisionCard row={pendingExample} />
      if (resultError || !isPlainObject(parsedResult) || typeof parsedResult.proposal_id !== "number") return null
      return <ProposalCard id={parsedResult.proposal_id} />
    }
  }
}

export const proposalExamples = [
  { id: "pending_review", label: "Filing request", chatSessionId: catalogChat, parsedResult: { proposal_id: pendingExample.id, status: "pending" } },
  { id: "unavailable", label: "Unavailable", chatSessionId: catalogChat, resultBody: "Unavailable", resultError: true }
]
