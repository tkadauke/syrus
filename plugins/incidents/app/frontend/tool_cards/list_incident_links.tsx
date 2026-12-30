import type { ToolCardRenderer } from "@app/pluginToolCards"
import { useT } from "@app/hooks/useT"

function WorkResult({ failed }: { failed: boolean }) {
  const { t } = useT("incidents")
  return <p>{t(failed ? "unavailable" : "work")}</p>
}

// Stored results may contain targets the viewer can no longer read.
export default {
  toolName: "list_incident_links",
  readOnly: true,
  argumentSummary: () => "",
  collapsedSummary: () => "",
  renderExpanded: ({ resultError }) => <WorkResult failed={resultError} />
} satisfies ToolCardRenderer

export const examples = [{ id: "unavailable", label: "Unavailable", resultBody: "Unavailable", resultError: true }]
