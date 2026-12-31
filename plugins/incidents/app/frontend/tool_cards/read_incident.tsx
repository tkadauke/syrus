import type { ToolCardRenderer } from "@app/pluginToolCards"
import { useT } from "@app/hooks/useT"

function IncidentResult({ failed }: { failed: boolean }) {
  const { t } = useT("incidents")
  return <p>{t(failed ? "unavailable" : "title")}</p>
}

// Stored results may contain targets the viewer can no longer read.
export default {
  toolName: "read_incident",
  readOnly: true,
  argumentSummary: () => "",
  collapsedSummary: () => "",
  renderExpanded: ({ resultError }) => <IncidentResult failed={resultError} />
} satisfies ToolCardRenderer

export const examples = [{ id: "unavailable", label: "Unavailable", resultBody: "Unavailable", resultError: true }]
