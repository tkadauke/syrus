import type { ToolCardRenderer } from "@app/pluginToolCards"
import { useT } from "@app/hooks/useT"

function ChatResult({ failed }: { failed: boolean }) {
  const { t } = useT("incidents")
  return <p>{t(failed ? "unavailable" : "groupChat")}</p>
}

// Never replay a stored excerpt after the source has been redacted.
export default {
  toolName: "preview_incident_chat",
  readOnly: true,
  argumentSummary: () => "",
  collapsedSummary: () => "",
  renderExpanded: ({ resultError }) => <ChatResult failed={resultError} />
} satisfies ToolCardRenderer

export const examples = [{ id: "unavailable", label: "Unavailable", resultBody: "Unavailable", resultError: true }]
