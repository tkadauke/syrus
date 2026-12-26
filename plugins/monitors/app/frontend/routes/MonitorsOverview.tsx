import { useQuery } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { Badge, Page, PageHeading } from "@app/components/ui"
import { UnderlineTabs } from "@app/components/Tabs"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { fetchInFlightRuns } from "../api/monitors"
import { MONITORS_QUERY_KEY, useMonitorRunEvents } from "../api/monitorsLive"
import { InFlightRuns } from "../components/InFlightRuns"
import { MonitorsList } from "../components/MonitorsList"

type Tab = "monitors" | "in_flight"

function tabFrom(search: string): Tab {
  return new URLSearchParams(search).get("tab") === "in_flight" ? "in_flight" : "monitors"
}

function tabLink(pathname: string, search: string, tab: Tab) {
  const params = new URLSearchParams(search)
  if (tab === "monitors") params.delete("tab")
  else params.set("tab", tab)
  const query = params.toString()
  return query ? `${pathname}?${query}` : pathname
}

export function MonitorsOverview() {
  const { t } = useT("monitors")
  usePageTitle(t("heading"))
  useMonitorRunEvents()
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  const tab = tabFrom(location.search)
  const inFlight = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "in_flight"], queryFn: fetchInFlightRuns, staleTime: 30_000 })
  const count = inFlight.data?.runs.length ?? 0

  const items = [
    { key: "monitors" as const, label: t("tab_monitors"), to: tabLink(location.pathname, location.search, "monitors") },
    {
      key: "in_flight" as const,
      label: t("tab_in_flight"),
      badge:
        count > 0 ? (
          <Badge className="ml-2" data-testid="in-flight-count">
            {count}
          </Badge>
        ) : undefined,
      to: tabLink(location.pathname, location.search, "in_flight")
    }
  ]

  return (
    <Page.Root aria-label={t("aria_page")} gutter="responsive" size="wide">
      <Page.Header>
        <PageHeading>{t("heading")}</PageHeading>
        <Page.Description className="max-w-2xl">{t("description")}</Page.Description>
        <nav aria-label={t("manage_aria")} className="flex flex-wrap gap-4 text-sm">
          <Link className="text-brand hover:underline" to={withRoutePrefix("/monitors/new", prefix)}>
            {t("new_monitor")}
          </Link>
          <Link className="text-brand hover:underline" to={withRoutePrefix("/monitors/incidents", prefix)}>
            {t("manage_incidents")}
          </Link>
          <Link className="text-brand hover:underline" to={withRoutePrefix("/monitors/targets", prefix)}>
            {t("manage_targets")}
          </Link>
          <Link className="text-brand hover:underline" to={withRoutePrefix("/monitors/modules", prefix)}>
            {t("manage_modules")}
          </Link>
          <Link className="text-brand hover:underline" to={withRoutePrefix("/admin/monitors/templates", prefix)}>
            {t("manage_templates")}
          </Link>
        </nav>
      </Page.Header>
      <Page.Nav>
        <UnderlineTabs activeKey={tab} ariaLabel={t("tabs_aria")} items={items} />
      </Page.Nav>
      {tab === "in_flight" ? <InFlightRuns /> : <MonitorsList />}
    </Page.Root>
  )
}
