import { useQuery } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { Notice, Page, PageHeading } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { fetchFailures, type FailureListEntry } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { FailureRow } from "../components/FailuresPanel"

// Every failure across all monitors: the open ones nobody has acknowledged,
// the acknowledged ones, and the most recent closed ones. Each row links to
// its runs and, while open, acknowledges through the same rule service as the
// monitor page.
export default function MonitorFailuresPage() {
  const { t } = useT("monitors")
  usePageTitle(t("failures_heading"))
  const prefix = routePrefix(useLocation().pathname)
  const query = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "failures"], queryFn: fetchFailures, staleTime: 10_000, refetchInterval: 30_000 })

  return (
    <Page.Root aria-label={t("failures_page_aria")} gutter="responsive" size="wide">
      <Page.Header>
        <Link className="text-sm text-brand hover:underline" to={withRoutePrefix("/monitors", prefix)}>
          {t("back_to_monitors")}
        </Link>
        <PageHeading>{t("failures_heading")}</PageHeading>
        <Page.Description className="max-w-2xl">{t("failures_description")}</Page.Description>
      </Page.Header>
      {query.isPending ? <Notice>{t("loading")}</Notice> : null}
      {query.isError ? <Notice tone="danger">{t("failures_error_loading")}</Notice> : null}
      {query.isSuccess ? (
        <div className="space-y-6">
          <Section entries={query.data.open} heading={t("failures_section_open")} label={t("failures_list_open")} />
          <Section entries={query.data.acknowledged} heading={t("failures_section_acknowledged")} label={t("failures_list_acknowledged")} />
          <Section entries={query.data.closed} heading={t("failures_section_closed", { limit: query.data.closed_limit })} label={t("failures_list_closed")} />
        </div>
      ) : null}
    </Page.Root>
  )
}

function Section({ entries, heading, label }: { entries: FailureListEntry[]; heading: string; label: string }) {
  const { t } = useT("monitors")

  return (
    <section aria-label={label} className="space-y-2">
      <h2 className="text-base font-semibold">
        {heading} <span className="text-text-muted">({entries.length})</span>
      </h2>
      {entries.length === 0 ? (
        <p className="text-sm text-text-muted">{t("failures_section_empty")}</p>
      ) : (
        <ul aria-label={label} className="space-y-2">
          {entries.map((failure) => (
            <FailureRow failure={failure} key={failure.id} monitorId={failure.monitor.id} monitorName={failure.monitor.name} />
          ))}
        </ul>
      )}
    </section>
  )
}
