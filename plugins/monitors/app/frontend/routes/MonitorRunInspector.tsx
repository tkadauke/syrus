import { useActionPublisher } from "@app/pluginSdk"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { Link, useLocation, useNavigate } from "react-router-dom"
import { Button } from "@app/components/Button"
import { MutationError } from "@app/components/MutationError"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { Notice, Page, PageHeading } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { DeploysList } from "../components/DeploysList"
import { fetchMonitorRun, isInFlight, runMonitorRunAgain, type RunInspection } from "../api/monitors"
import { MONITORS_QUERY_KEY, useMonitorRunEvents } from "../api/monitorsLive"
import { ElapsedBar } from "../components/ElapsedBar"
import { formatDuration } from "../components/format"
import { RunStatePill } from "../components/RunStatePill"
import { StepCard } from "../components/StepCard"

export function MonitorRunInspector({ runId }: { runId: number }) {
  const { t } = useT("monitors")
  usePageTitle(t("inspector_heading", { id: runId }))
  useMonitorRunEvents()
  const query = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "run", runId], queryFn: () => fetchMonitorRun(runId), staleTime: 30_000 })

  useActionPublisher({ current: query.data?.run.action_target, focus: query.data?.run.action_focus })

  return (
    <Page.Root aria-label={t("inspector_aria")} gutter="responsive" size="wide">
      <Page.Header>
        <BackLink />
        <PageHeading>{t("inspector_heading", { id: runId })}</PageHeading>
      </Page.Header>
      {query.isPending ? <Notice>{t("loading")}</Notice> : null}
      {query.isError ? <Notice tone="danger">{t("run_error_loading")}</Notice> : null}
      {query.isSuccess ? <Inspection inspection={query.data} /> : null}
    </Page.Root>
  )
}

function BackLink() {
  const { t } = useT("monitors")
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  return (
    <Link className="text-sm text-brand hover:underline" to={withRoutePrefix("/monitors", prefix)}>
      {t("back_to_monitors")}
    </Link>
  )
}

// `embedded` is the dry-run result inside the editor: the same layout, without
// the run-again control, which a dry run does not have.
export function Inspection({ inspection, embedded = false }: { inspection: RunInspection; embedded?: boolean }) {
  const { t } = useT("monitors")
  const { run, progress } = inspection
  const running = isInFlight(run.state)

  return (
    <div className="space-y-5">
      <section aria-label={t("section_summary")} className="space-y-3 rounded-[var(--radius-panel)] border border-border bg-surface p-4">
        <div className="flex flex-wrap items-center gap-3">
          <RunStatePill state={run.state} />
          <span className="text-lg font-medium text-text-primary">{run.monitor?.name ?? t("dry_run")}</span>
          <span className="text-sm text-text-muted">{t(`trigger_${run.trigger}`)}</span>
          {run.version_number != null ? <span className="text-sm text-text-muted">{t("version_number", { number: run.version_number })}</span> : null}
          {embedded ? null : (
            <div className="ml-auto">
              <RunAgain inspection={inspection} />
            </div>
          )}
        </div>
        <dl className="grid grid-cols-2 gap-x-6 gap-y-2 text-sm sm:grid-cols-4">
          <Fact label={t("fact_started")}>
            <RelativeTimestamp fallback={t("not_started")} value={run.started_at} />
          </Fact>
          <Fact label={t("fact_duration")}>{formatDuration(run.duration_ms)}</Fact>
          <Fact label={t("fact_target")}>{run.target?.name ?? "—"}</Fact>
          <Fact label={t("fact_worker")}>{run.worker_hostname ?? "—"}</Fact>
          {run.target_revision ? <Fact label={t("fact_revision")}>{run.target_revision}</Fact> : null}
          {run.repeat_of_run_id ? <Fact label={t("fact_repeat_of")}>#{run.repeat_of_run_id}</Fact> : null}
        </dl>
        <DeploysList deploys={run.deploys} label={t("deploys_since_last_pass")} />
        {run.interruption_reason ? (
          <Notice tone="warning">{t(`interruption_${run.interruption_reason}`, { defaultValue: run.interruption_reason })}</Notice>
        ) : null}
        {run.cancellation_reason ? <Notice>{t(`cancellation_${run.cancellation_reason}`, { defaultValue: run.cancellation_reason })}</Notice> : null}
        {running ? (
          <div className="space-y-1">
            <p className="text-xs text-text-muted">
              {t("step_progress", { current: Math.min(progress.completed_steps + 1, progress.total_steps), total: progress.total_steps })}
              {progress.current_step ? ` · ${progress.current_step.step_id}` : ""}
            </p>
            <ElapsedBar
              active={run.state === "running"}
              deadlineMs={progress.deadline_ms}
              elapsedMs={progress.elapsed_ms}
              label={t("run_deadline_aria", { monitor: run.monitor?.name ?? t("dry_run") })}
            />
          </div>
        ) : null}
      </section>

      <section aria-label={t("section_steps")} className="space-y-2">
        <h2 className="text-sm font-semibold text-text-primary">{t("section_steps")}</h2>
        <ol className="space-y-2">
          {inspection.steps.map((step) => (
            <StepCard key={`${step.phase}-${step.id}`} runId={run.id} step={step} />
          ))}
        </ol>
      </section>

      {inspection.teardown.length > 0 ? (
        <section aria-label={t("section_teardown")} className="space-y-2">
          <h2 className="text-sm font-semibold text-text-primary">{t("section_teardown")}</h2>
          {run.teardown_failed ? <Notice tone="warning">{t("teardown_failed_notice")}</Notice> : null}
          <ol className="space-y-2">
            {inspection.teardown.map((step) => (
              <StepCard key={`${step.phase}-${step.id}`} runId={run.id} step={step} />
            ))}
          </ol>
        </section>
      ) : null}
    </div>
  )
}

function Fact({ children, label }: { children: React.ReactNode; label: string }) {
  return (
    <div>
      <dt className="text-xs text-text-muted">{label}</dt>
      <dd className="text-text-primary">{children}</dd>
    </div>
  )
}

function RunAgain({ inspection }: { inspection: RunInspection }) {
  const { t } = useT("monitors")
  const navigate = useNavigate()
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  const queryClient = useQueryClient()
  const { run_again: runAgain } = inspection
  const mutation = useMutation({
    mutationFn: () => runMonitorRunAgain(inspection.run.id),
    onSuccess: async ({ run }) => {
      await queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY })
      navigate(withRoutePrefix(`/monitors/runs/${run.id}`, prefix))
    }
  })
  const blocked = !runAgain.available || isInFlight(inspection.run.state)

  return (
    <div className="flex flex-col items-end gap-1">
      <Button disabled={blocked || mutation.isPending} onClick={() => mutation.mutate()} variant="secondary">
        {mutation.isPending ? t("run_again_pending") : t("run_again")}
      </Button>
      {runAgain.reason === "no_monitor" ? <span className="text-xs text-text-muted">{t("run_again_no_monitor")}</span> : null}
      {runAgain.reason === "run_in_flight" ? (
        <Link className="text-xs text-brand hover:underline" to={withRoutePrefix(`/monitors/runs/${runAgain.blocked_by_run_id}`, prefix)}>
          {t("run_again_in_flight", { id: runAgain.blocked_by_run_id })}
        </Link>
      ) : null}
      {mutation.isError ? <MutationError error={mutation.error} fallback={t("run_again_error")} /> : null}
    </div>
  )
}
