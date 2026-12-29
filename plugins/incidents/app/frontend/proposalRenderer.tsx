import type { ToolCardRenderer } from "@app/pluginToolCards"
import { isPlainObject } from "@app/toolCardParsing"
import { ProposalCard } from "./Decisions"

export function proposalRenderer(toolName: string): ToolCardRenderer {
  return {
    toolName,
    readOnly: toolName === "incident_proposal_status",
    renderExpanded({ parsedResult, resultError }) {
      if (resultError || !isPlainObject(parsedResult) || typeof parsedResult.proposal_id !== "number") return null
      return <ProposalCard id={parsedResult.proposal_id} />
    }
  }
}

export const proposalExamples = [
  { id: "pending_review", label: "Filing request", parsedResult: { proposal_id: 0, status: "pending" } },
  { id: "unavailable", label: "Unavailable", resultBody: "Unavailable", resultError: true }
]
