import type { ToolCardRenderer } from "@app/pluginToolCards"
import { isPlainObject } from "@app/toolCardParsing"
import { ProposalCard, ProposalUnavailable } from "../Decisions"

export default {
  toolName: "request_incident_decision",
  readOnly: false,
  renderExpanded({ parsedResult, resultError }) {
    if (resultError) return <ProposalUnavailable />
    if (!isPlainObject(parsedResult) || typeof parsedResult.request_id !== "number") return null
    return <ProposalCard id={parsedResult.request_id} />
  }
} satisfies ToolCardRenderer

export const examples = [{ id: "unavailable", label: "Unavailable", resultBody: "Unavailable", resultError: true }]
