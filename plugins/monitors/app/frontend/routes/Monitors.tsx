import { useParams } from "react-router-dom"
import { Page } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { InFlightRuns } from "../components/InFlightRuns"
import { MonitorsList } from "../components/MonitorsList"
import { RunInspector } from "../components/RunInspector"

function MonitorsOverview() {
  const { t } = useT("monitors")
  usePageTitle(t("heading"))

  return (
    <Page.Root>
      <Page.Header>
        <Page.HeadingGroup>
          <Page.Title>{t("heading")}</Page.Title>
          <Page.Description>{t("description")}</Page.Description>
        </Page.HeadingGroup>
      </Page.Header>
      <InFlightRuns />
      <MonitorsList />
    </Page.Root>
  )
}

// One page component serves both routes the plugin declares: the overview at
// /monitors and the run inspector at /monitors/runs/:id.
export default function Monitors() {
  const { id } = useParams()
  const runId = id ? Number(id) : null
  return runId && Number.isInteger(runId) ? <RunInspector runId={runId} /> : <MonitorsOverview />
}
