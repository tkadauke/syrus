import { useQuery } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { Notice, Page, PageHeading } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { fetchIncidents, type IncidentListEntry } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { IncidentRow } from "../components/IncidentsPanel"

// Every incident across all monitors: the open ones nobody has acknowledged,
// the acknowledged ones, and the most recent closed ones. Each row links to
// its runs and, while open, acknowledges through the same rule service as the
// monitor page.
export default function MonitorIncidentsPage() {
  const { t } = useT("monitors")
  usePageTitle(t("incidents_heading"))
  const prefix = routePrefix(useLocation().pathname)
  const query = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "incidents"], queryFn: fetchIncidents, staleTime: 10_000, refetchInterval: 30_000 })

  return (
    <Page.Root aria-label={t("incidents_page_aria")} gutter="responsive" size="wide">
      <Page.Header>
        <Link className="text-sm text-brand hover:underline" to={withRoutePrefix("/monitors", prefix)}>
          {t("back_to_monitors")}
        </Link>
        <PageHeading>{t("incidents_heading")}</PageHeading>
        <Page.Description className="max-w-2xl">{t("incidents_description")}</Page.Description>
      </Page.Header>
      {query.isPending ? <Notice>{t("loading")}</Notice> : null}
      {query.isError ? <Notice tone="danger">{t("incidents_error_loading")}</Notice> : null}
      {query.isSuccess ? (
        <div className="space-y-6">
          <Section entries={query.data.open} heading={t("incidents_section_open")} label={t("incidents_list_open")} />
          <Section entries={query.data.acknowledged} heading={t("incidents_section_acknowledged")} label={t("incidents_list_acknowledged")} />
          <Section entries={query.data.closed} heading={t("incidents_section_closed", { limit: query.data.closed_limit })} label={t("incidents_list_closed")} />
        </div>
      ) : null}
    </Page.Root>
  )
}

function Section({ entries, heading, label }: { entries: IncidentListEntry[]; heading: string; label: string }) {
  const { t } = useT("monitors")

  return (
    <section aria-label={label} className="space-y-2">
      <h2 className="text-base font-semibold">
        {heading} <span className="text-text-muted">({entries.length})</span>
      </h2>
      {entries.length === 0 ? (
        <p className="text-sm text-text-muted">{t("incidents_section_empty")}</p>
      ) : (
        <ul aria-label={label} className="space-y-2">
          {entries.map((incident) => (
            <IncidentRow incident={incident} key={incident.id} monitorId={incident.monitor.id} monitorName={incident.monitor.name} />
          ))}
        </ul>
      )}
    </section>
  )
}
