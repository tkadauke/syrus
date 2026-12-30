import type { ToolCardRenderer } from "@app/pluginToolCards"
import { isPlainObject } from "@app/toolCardParsing"
import { ProposalCard } from "../Decisions"
import { useT } from "@app/hooks/useT"

function Result({ changed }: { changed: boolean }) {
  const { t } = useT("incidents")
  return <p>{t(changed ? "teamChanged" : "unavailable")}</p>
}

export default {
  toolName: "manage_incident_participants",
  readOnly: false,
  renderExpanded({ parsedResult, resultError }) {
    if (resultError) return <Result changed={false} />
    if (!isPlainObject(parsedResult)) return null
    if (typeof parsedResult.request_id === "number") return <ProposalCard id={parsedResult.request_id} />
    return parsedResult.changed === true ? <Result changed /> : null
  }
} satisfies ToolCardRenderer

export const examples = [
  { id: "changed", label: "Participation updated", parsedResult: { changed: true } },
  { id: "unavailable", label: "Unavailable", resultBody: "Unavailable", resultError: true }
]
