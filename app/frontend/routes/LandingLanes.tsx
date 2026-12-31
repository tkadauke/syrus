import { useQuery, useQueryClient } from "@tanstack/react-query"
import { useEffect, useId, useState, type ReactNode } from "react"
import { Link, useLocation } from "react-router-dom"
import { fetchLandingLanes, landingLaneSections, type LandingLane, type LandingLanesPayload, type LandingLanesRepository } from "../api/landingLanes"
import type { DashboardLandingQueueStatus } from "../api/dashboard"
import { readInitialBootstrap, type BootstrapPayload } from "../api/bootstrap"
import { SlugHoverCard } from "../components/SlugHoverCard"
import { LinkedCopyableSlug } from "../lib/linkifySlugs"
import { PageHeading } from "../components/Heading"
import { Notice, Page, PageHeading as UiPageHeading, Section, Surface, Text } from "../components/ui"
import { classes } from "../components/ui/classes"
import { usePageTitle } from "../hooks/usePageTitle"
import { useT } from "../hooks/useT"
import { routePrefix, withRoutePrefix } from "../lib/routing"

export function LandingLanesRoute() {
  if (!useLandingLanesEnabled()) return <LandingLanesUnavailable />
  return <EnabledLandingLanesRoute />
}

function EnabledLandingLanesRoute() {
  const { t } = useT("dashboard")
  usePageTitle(t("landing_lanes.title"))
  const query = useQuery({ queryKey: ["landing_lanes"], queryFn: ({ signal }) => fetchLandingLanes({ signal }) })

  return (
    <Page.Root>
      <PageHeading>{t("landing_lanes.title")}</PageHeading>
      {query.isError ? <Notice tone="danger">{t("landing_lanes.load_error")}</Notice> : null}
      {query.isLoading ? <div className="text-sm text-muted">{t("loading")}</div> : null}
      {query.data ? <LandingLanesPage payload={query.data} /> : null}
    </Page.Root>
  )
}

function LandingLanesUnavailable() {
  const { t } = useT("nav")
  return (
    <Page.Root size="narrow">
      <Page.Header>
        <UiPageHeading>{t("sidebar_pages.unavailable_heading")}</UiPageHeading>
        <Text>{t("sidebar_pages.unavailable_body")}</Text>
      </Page.Header>
    </Page.Root>
  )
}

export function LandingLanesPage({ payload }: { payload: LandingLanesPayload }) {
  return (
    <div className="space-y-6">
      {payload.repositories.map((repository) => (
        <RepositoryLanes key={repository.id} repository={repository} />
      ))}
    </div>
  )
}

function useRoutePrefixedPath() {
  const prefix = routePrefix(useLocation().pathname)
  return (path: string) => withRoutePrefix(path, prefix)
}

function RepositoryLanes({ repository }: { repository: LandingLanesRepository }) {
  const { t } = useT("dashboard")
  const prefixed = useRoutePrefixedPath()
  const sections = landingLaneSections(repository)
  return (
    <Section.Root>
      <div className="mb-3 flex flex-wrap items-baseline justify-between gap-2">
        <h2 className="text-lg font-semibold text-default">{repository.slug}</h2>
        <div className="text-sm text-muted">
          {t("landing_lanes.repository_summary", {
            busy: repository.busy_lane_count,
            total: sections.reduce((sum, section) => sum + section.lanes.length, 0),
            waiting: repository.approved_backlog.length
          })}
        </div>
      </div>
      <div className="space-y-4">
        {sections.map((section) => (
          <div className="space-y-3" key={section.branch ?? ""}>
            {section.branch ? <h3 className="text-sm font-semibold text-default">{t("landing_lanes.branch", { branch: section.branch })}</h3> : null}
            {section.lanes.map((lane) => (
              <LaneCard key={lane.number} lane={lane} repositorySlug={section.branch ? `${repository.slug} ${section.branch}` : repository.slug} />
            ))}
          </div>
        ))}
      </div>
      <div className="mt-4">
        <h3 className="text-xs font-semibold uppercase tracking-wide text-muted">{t("landing_lanes.waiting_backlog")}</h3>
        {repository.approved_backlog.length === 0 ? (
          <p className="mt-2 text-sm text-muted">{t("landing_lanes.no_waiting")}</p>
        ) : (
          <ol className="mt-2 flex flex-wrap gap-2">
            {repository.approved_backlog.map((job) => (
              <li key={job.id}>
                <Link className="text-sm font-medium text-link hover:underline" to={prefixed(job.app_path)}>
                  {job.position}. {job.slug}
                </Link>
              </li>
            ))}
          </ol>
        )}
      </div>
    </Section.Root>
  )
}

function LaneCard({ lane, repositorySlug }: { lane: LandingLane; repositorySlug: string }) {
  const { t } = useT("dashboard")
  const prefixed = useRoutePrefixedPath()
  if (lane.empty) {
    return (
      <Surface className="border-dashed px-4 py-4">
        <div className="flex items-center gap-3 text-sm text-muted">
          <span className="font-semibold text-default">{t("landing_lanes.lane", { number: lane.number })}</span>
          <span>{lane.draining ? t("landing_lanes.draining") : t("landing_lanes.empty")}</span>
        </div>
      </Surface>
    )
  }

  const estimate = bestCaseMinutes(lane.best_case_remaining_seconds)
  return (
    <Surface className="px-4 py-4">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div>
          <div className="flex flex-wrap items-center gap-x-2 gap-y-1 text-sm">
            <span className="font-semibold text-default">{t("landing_lanes.lane", { number: lane.number })}</span>
            <LaneOwner lane={lane} />
            {lane.workflow ? (
              <Link className="text-link hover:underline" to={prefixed(lane.workflow.app_path)}>
                {lane.workflow.slug}
              </Link>
            ) : null}
          </div>
          {lane.member_jobs && lane.member_jobs.length > 0 ? (
            <div className="mt-1 flex flex-wrap gap-2 text-xs text-muted">
              <span>{t("landing_lanes.bundle_members")}</span>
              {lane.member_jobs.map((job) => (
                <LaneSlug href={job.app_path} id={job.id} key={job.id} kind="job" slug={job.slug} />
              ))}
            </div>
          ) : null}
        </div>
        <div className="text-right text-sm">
          <div className="font-medium text-default">{phaseLabel(lane, t)}</div>
          {lane.started_at ? <LaneElapsed startedAt={lane.started_at} /> : null}
          <div className="text-muted">{t("landing_lanes.best_case", { minutes: estimate })}</div>
        </div>
      </div>
      {lane.multisect?.sub_lanes.length ? (
        <div className="mt-3 space-y-2">
          {lane.multisect.sub_lanes.map((subLane) => {
            const rungLabel = t("landing_lanes.multisect_rung", { role: subLane.role, round: subLane.round })
            const progressContext = `${repositorySlug} ${t("landing_lanes.lane", { number: lane.number })} ${rungLabel}`
            return (
              <div className="grid grid-cols-[minmax(7rem,auto)_1fr] items-center gap-3" key={subLane.step_id}>
                <span className="text-xs text-muted">{rungLabel}</span>
                <ProgressBar label={t("landing_lanes.progress", { context: progressContext })} progress={subLaneProgress(subLane.state)} />
              </div>
            )
          })}
        </div>
      ) : (
        <div className="mt-3">
          <LaneProgress lane={lane} repositorySlug={repositorySlug} />
        </div>
      )}
      {lane.repair_round ? (
        <div className="mt-3 text-xs text-muted">
          <span className="font-semibold text-default">{t("landing_lanes.repair_round", { round: lane.repair_round })}</span>
          {lane.graders?.length ? (
            <span className="ml-2">
              {lane.graders.map((grader) => (grader.carried ? t("landing_lanes.carried_grader", { name: grader.name }) : grader.name)).join(" · ")}
            </span>
          ) : null}
        </div>
      ) : null}
    </Surface>
  )
}

function LaneOwner({ lane: { epic, anchor_job: job } }: { lane: LandingLane }) {
  return (
    <span className="flex min-w-0 flex-wrap items-center gap-x-1 font-medium">
      {epic ? <LaneSlug href={epic.app_path} id={epic.number} kind="epic" slug={epic.slug} /> : null}
      {job ? <LaneSlug href={job.app_path} id={job.id} kind="job" slug={job.slug} /> : null}
    </span>
  )
}

function LaneSlug({ href, id, kind, slug }: { href: string; id: number; kind: "job" | "epic"; slug: string }) {
  const prefixed = useRoutePrefixedPath()
  const path = prefixed(href)
  return (
    <LinkedCopyableSlug
      href={path}
      slug={slug}
      tone="default"
      wrapLink={(link) => (
        <SlugHoverCard href={path} id={id} kind={kind}>
          {link}
        </SlugHoverCard>
      )}
    />
  )
}

function LaneElapsed({ startedAt }: { startedAt: string }) {
  const { t } = useT("dashboard")
  const [now, setNow] = useState(Date.now)
  useEffect(() => {
    const timer = window.setInterval(() => setNow(Date.now()), 10_000)
    return () => window.clearInterval(timer)
  }, [])
  const minutes = Math.floor((now - Date.parse(startedAt)) / 60_000)
  return (
    <time className="whitespace-nowrap tabular-nums" dateTime={startedAt}>
      {t("landing_lanes.elapsed", { minutes: minutes > 0 ? minutes : "<1" })}
    </time>
  )
}

const SUB_LANE_PROGRESS: Record<string, number> = { queued: 0, running: 0.35, succeeded: 1 }

function subLaneProgress(state: string) {
  return SUB_LANE_PROGRESS[state] ?? 0
}

function ProgressBar({ label, progress }: { label: string; progress: number }) {
  const boundedProgress = Math.max(0, Math.min(progress, 1))
  const width = `${boundedProgress * 100}%`
  return (
    <div
      aria-label={label}
      aria-valuemax={100}
      aria-valuemin={0}
      aria-valuenow={boundedProgress * 100}
      className="h-1.5 overflow-hidden rounded-full bg-subtle"
      role="progressbar"
    >
      <div className="h-full rounded-full bg-brand" style={{ width }} />
    </div>
  )
}

const PHASES = ["assemble", "build", "prepare", "reconcile", "grade", "collect", "land"]

function LaneProgress({ lane, repositorySlug }: { lane: LandingLane; repositorySlug: string }) {
  const { t } = useT("dashboard")
  const currentIndex = Math.max(0, PHASES.indexOf(lane.phase ?? "assemble"))
  const activeGraders = (lane.graders ?? []).filter((grader) => !grader.carried)
  const gradeWeight = Math.max(2, activeGraders.reduce((sum, grader) => sum + grader.expected_seconds, 0) / 30)
  const gradeProgress = weightedGraderProgress(lane)
  const progress = Math.max(0, Math.min(lane.progress ?? 0, 1))
  const progressContext = `${repositorySlug} ${t("landing_lanes.lane", { number: lane.number })}`

  return (
    <div
      aria-label={t("landing_lanes.progress", { context: progressContext })}
      aria-valuemax={100}
      aria-valuemin={0}
      aria-valuenow={progress * 100}
      className="flex h-1.5 gap-0.5 overflow-hidden rounded-full"
      role="progressbar"
    >
      {lane.rebasing ? <ProgressSegment progress={lane.phase === "reconcile" ? 0.5 : 1} weight={0.6} /> : null}
      {PHASES.map((phase, index) => (
        <ProgressSegment
          key={phase}
          progress={lane.empty ? 0 : index < currentIndex ? 1 : index > currentIndex ? 0 : phase === "grade" ? gradeProgress : 0.5}
          weight={phase === "grade" ? gradeWeight : 1}
        />
      ))}
    </div>
  )
}

function ProgressSegment({ progress, weight }: { progress: number; weight: number }) {
  return (
    <div className="relative h-full bg-subtle" style={{ flex: weight }}>
      <div className="absolute inset-y-0 left-0 bg-brand" style={{ width: `${progress * 100}%` }} />
    </div>
  )
}

function weightedGraderProgress(lane: LandingLane) {
  const graders = (lane.graders ?? []).filter((grader) => !grader.carried)
  const total = graders.reduce((sum, grader) => sum + grader.expected_seconds, 0)
  if (total === 0) return lane.progress ?? 0
  return graders.reduce((sum, grader) => sum + grader.expected_seconds * grader.progress, 0) / total
}

function bestCaseMinutes(seconds = 0) {
  return Math.max(1, Math.ceil(seconds / 60))
}

function phaseLabel(lane: LandingLane, t: (key: string, options?: Record<string, unknown>) => string) {
  if (lane.rebasing) return t("landing_lanes.rebasing")
  return t(`landing_lanes.phases.${lane.phase ?? "assemble"}`)
}

type LandingLanesStripProps = {
  prefix?: string
  // Queue status details, shown in a "?" tooltip in the strip header.
  status?: DashboardLandingQueueStatus | null
  // Rendered instead of the strip when it has nothing to show (lanes disabled or no active lanes).
  fallback?: ReactNode
}

export function LandingLanesStrip({ prefix = "", status = null, fallback = null }: LandingLanesStripProps) {
  if (!useLandingLanesEnabled()) return <>{fallback}</>
  return <EnabledLandingLanesStrip prefix={prefix} status={status} fallback={fallback} />
}

function LandingQueueStatusHelp({ status, prefix }: { status: DashboardLandingQueueStatus; prefix: string }) {
  const { t } = useT("dashboard")
  const tooltipId = useId()
  return (
    <span className="group relative inline-flex">
      <button
        aria-describedby={tooltipId}
        aria-label={t("landing_lanes.status_details")}
        className={classes(
          "inline-flex h-4 w-4 items-center justify-center rounded-full border border-current",
          "text-[10px] font-semibold text-muted hover:text-default focus:text-default"
        )}
        type="button"
      >
        ?
      </button>
      <Surface
        className={classes(
          "invisible absolute left-0 top-full z-20 mt-1 w-72 max-w-[80vw] p-3",
          "text-xs font-normal text-default shadow-lg group-focus-within:visible group-hover:visible"
        )}
        id={tooltipId}
        role="tooltip"
      >
        <span className="block font-semibold">{status.title}</span>
        <span className="mt-1 block">{status.summary}</span>
        {status.links && status.links.length > 0 ? (
          <span className="mt-2 flex flex-wrap gap-2">
            {status.links.map((link) => (
              <Link className="font-semibold text-link hover:underline" key={`${link.label}-${link.path}`} to={withRoutePrefix(link.path, prefix)}>
                {link.label}
              </Link>
            ))}
          </span>
        ) : null}
      </Surface>
    </span>
  )
}

function EnabledLandingLanesStrip({ prefix = "", status = null, fallback = null }: LandingLanesStripProps) {
  const { t } = useT("dashboard")
  const query = useQuery({ queryKey: ["landing_lanes"], queryFn: ({ signal }) => fetchLandingLanes({ signal }) })
  if (!query.data) return <>{fallback}</>
  const activeRepositories = query.data.repositories.flatMap((repository) => {
    const sections = landingLaneSections(repository).flatMap((section) => {
      const lanes = section.lanes.filter((lane) => !lane.empty)
      return lanes.length > 0 ? [{ ...section, lanes }] : []
    })
    return sections.length > 0 ? [{ repository, sections }] : []
  })
  if (activeRepositories.length === 0) return <>{fallback}</>

  return (
    <Surface className="px-3 py-3 [container-type:inline-size]">
      <div className="mb-2 flex items-center justify-between gap-3">
        <div className="flex items-center gap-2">
          <h2 className="text-sm font-semibold text-default">{t("landing_lanes.title")}</h2>
          {status ? <LandingQueueStatusHelp prefix={prefix} status={status} /> : null}
        </div>
        <Link className="text-xs font-semibold text-link hover:underline" to={withRoutePrefix("/landing_lanes", prefix)}>
          {t("landing_lanes.view_all")}
        </Link>
      </div>
      <div className="space-y-3">
        {activeRepositories.map(({ repository, sections }) => (
          <div key={repository.id}>
            <div className="mb-1 text-xs font-semibold text-muted">{repository.slug}</div>
            <div className="max-w-5xl space-y-2">
              {sections.map((section) => (
                <div className="space-y-1" key={section.branch ?? ""}>
                  {section.branch ? <div className="text-xs text-muted">{t("landing_lanes.branch", { branch: section.branch })}</div> : null}
                  {section.lanes.map((lane) => (
                    <div
                      className={classes(
                        "grid grid-cols-[auto_minmax(0,1fr)] items-center text-xs",
                        "gap-x-3 gap-y-1 @[52rem]:gap-2",
                        "@[52rem]:grid-cols-[4rem_15rem_minmax(6rem,9rem)_minmax(7rem,14rem)_auto]"
                      )}
                      key={lane.number}
                    >
                      <span className="whitespace-nowrap">{t("landing_lanes.lane", { number: lane.number })}</span>
                      <LaneOwner lane={lane} />
                      <span className="min-w-0 break-words text-muted @[52rem]:col-auto @[52rem]:row-auto">{phaseLabel(lane, t)}</span>
                      <div className="col-span-2 min-w-0 @[52rem]:col-span-1">
                        <ProgressBar
                          label={t("landing_lanes.progress", {
                            context: `${section.branch ? `${repository.slug} ${section.branch}` : repository.slug} ${t("landing_lanes.lane", { number: lane.number })}`
                          })}
                          progress={lane.progress ?? 0}
                        />
                      </div>
                      <span
                        className={classes(
                          "col-start-2 row-start-2 flex flex-wrap justify-end gap-x-3 text-muted",
                          "@[52rem]:col-auto @[52rem]:row-auto @[52rem]:justify-start"
                        )}
                      >
                        {lane.started_at ? <LaneElapsed startedAt={lane.started_at} /> : null}
                        <span>{t("landing_lanes.best_case", { minutes: bestCaseMinutes(lane.best_case_remaining_seconds) })}</span>
                      </span>
                    </div>
                  ))}
                </div>
              ))}
            </div>
          </div>
        ))}
      </div>
    </Surface>
  )
}

function useLandingLanesEnabled() {
  const queryClient = useQueryClient()
  const bootstrap = queryClient.getQueryData<BootstrapPayload>(["bootstrap"]) ?? readInitialBootstrap()
  return bootstrap?.feature_flags?.landing_lanes === true
}
