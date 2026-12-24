import { useT } from "@app/hooks/useT"
import type { IncidentsPanel as IncidentsPanelData } from "../api/monitors"

// Open and past incidents of a monitor. Incident records are added with
// confirmation and incidents; until a monitor has any, the panel is empty.
export function IncidentsPanel({ incidents }: { incidents: IncidentsPanelData }) {
  const { t } = useT("monitors")
  const count = incidents.open.length + incidents.past.length

  return (
    <div aria-label={t("incidents_aria")} role="group">
      {count === 0 ? <p className="text-sm text-text-muted">{t("incidents_empty")}</p> : null}
    </div>
  )
}
