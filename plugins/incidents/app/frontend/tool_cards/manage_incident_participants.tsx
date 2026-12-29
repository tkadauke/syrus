import type { ToolCardRenderer } from "@app/pluginToolCards"
import { isPlainObject } from "@app/toolCardParsing"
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
    return isPlainObject(parsedResult) && parsedResult.changed === true ? <Result changed /> : null
  }
} satisfies ToolCardRenderer

export const examples = [
  { id: "changed", label: "Participation updated", parsedResult: { changed: true } },
  { id: "unavailable", label: "Unavailable", resultBody: "Unavailable", resultError: true }
]
