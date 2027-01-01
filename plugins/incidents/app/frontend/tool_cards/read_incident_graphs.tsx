import type { ToolCardRenderer } from "@app/pluginToolCards"
import { useT } from "@app/hooks/useT"

function GraphResult({ failed }: { failed: boolean }) {
  const { t } = useT("incidents")
  return <p>{t(failed ? "graph.unavailable" : "graph.heading")}</p>
}

// Never replay a stored excerpt after the source has been redacted.
export default {
  toolName: "read_incident_graphs",
  readOnly: true,
  argumentSummary: () => "",
  collapsedSummary: () => "",
  renderExpanded: ({ resultError }) => <GraphResult failed={resultError} />
} satisfies ToolCardRenderer

export const examples = [{ id: "unavailable", label: "Unavailable", resultBody: "Unavailable", resultError: true }]
