import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useCallback, useState } from "react"
import { Link, useLocation, useNavigate } from "react-router-dom"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { TonePill } from "@app/components/StatusPill"
import { Button, CodeSurface, DescriptionList, Notice, Page, Section, Text } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { errorMessage } from "@app/lib/errorMessage"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { fetchRun, runAgain, type Artifact, type LiveEvent, type RunDetail, type StepOutcome, type StepResult } from "../api/monitors"
import { useMonitorsLive } from "../hooks/useMonitorsLive"
import { RUN_STATE_TONES, formatDuration, formatMilliseconds } from "./format"

const OUTCOME_TONES: Record<StepOutcome, "green" | "red" | "gray" | "amber"> = {
  passed: "green",
  assertion_failed: "red",
  timeout: "red",
  unreachable: "red",
  auth_failed: "red",
  script_error: "red",
  setup_failed: "red",
  skipped: "gray"
}

// Which evidence a step shows under which heading, in reading order.
const ARTIFACT_SECTIONS: Array<{ kind: Artifact["kind"]; titleKey: string }> = [
  { kind: "request_body", titleKey: "artifact_request_body" },
  { kind: "response_body", titleKey: "artifact_response_body" },
  { kind: "script_log", titleKey: "artifact_script_log" },
  { kind: "console_log", titleKey: "artifact_console_log" },
  { kind: "network_log", titleKey: "artifact_network_log" },
  { kind: "screenshot", titleKey: "artifact_screenshot" }
]

export function runQueryKey(id: number) {
  return ["monitors", "run", id] as const
}

function displayValue(value: unknown) {
  if (typeof value === "string") return value
  return JSON.stringify(value, null, 2) ?? ""
}

function ArtifactView({ artifact, title }: { artifact: Artifact; title: string }) {
  const { t } = useT("monitors")
  if (artifact.kind === "screenshot") {
    return artifact.content_path ? <img alt={title} className="max-h-96 rounded border border-border" src={artifact.content_path} /> : null
  }

  return (
    <div>
      <CodeSurface code={artifact.content ?? ""} copyLabel={t("copy")} mode="multiline" />
      {artifact.truncated ? (
        <Text muted variant="caption">
          {t("artifact_truncated", { size: artifact.byte_size })}
        </Text>
      ) : null}
    </div>
  )
}

function StepFields({ step }: { step: StepResult }) {
  const { t } = useT("monitors")
  const entries = Object.entries(step.fields)
  if (entries.length === 0) return null

  return (
    <DescriptionList.Root density="compact">
      {entries.map(([key, value]) => (
        <DescriptionList.Item key={key} label={t(`field_${key}`, { defaultValue: key })}>
          {key === "reason" ? (
            t(`skip_reason_${String(value)}`, { defaultValue: String(value) })
          ) : (
            <span className="whitespace-pre-wrap break-words font-mono text-xs">{displayValue(value)}</span>
          )}
        </DescriptionList.Item>
      ))}
    </DescriptionList.Root>
  )
}

function StepCard({ step }: { step: StepResult }) {
  const { t } = useT("monitors")
  const pending = step.outcome == null

  return (
    <li className="rounded-[var(--radius-panel)] border border-border p-3" data-testid={`step-${step.phase}-${step.step_id}`}>
      <div className="flex flex-wrap items-center gap-2">
        <span className="font-mono text-sm font-medium">{step.step_id}</span>
        {step.type ? (
          <Text as="span" muted variant="caption">
            {step.type}
          </Text>
        ) : null}
        {pending ? (
          <TonePill tone="gray">{t("step_pending")}</TonePill>
        ) : (
          <TonePill tone={OUTCOME_TONES[step.outcome!]}>{t(`outcome_${step.outcome}`)}</TonePill>
        )}
        {!pending ? (
          <Text as="span" muted variant="caption">
            {formatMilliseconds(step.duration_ms)}
          </Text>
        ) : null}
      </div>
      {step.assertions.length > 0 ? (
        <Text as="div" muted variant="caption">
          {t("step_assertions", { list: step.assertions.map((assertion) => assertion.id).join(", ") })}
        </Text>
      ) : null}
      <div className="mt-2 flex flex-col gap-2">
        <StepFields step={step} />
        {ARTIFACT_SECTIONS.map(({ kind, titleKey }) => {
          const artifacts = step.artifacts.filter((artifact) => artifact.kind === kind)
          return artifacts.map((artifact) => (
            <div key={artifact.id}>
              <Text as="div" variant="label">
                {t(titleKey)}
              </Text>
              <ArtifactView artifact={artifact} title={t(titleKey)} />
            </div>
          ))
        })}
      </div>
    </li>
  )
}

// Replaces a step with its recorded result, adding it when it is new.
export function applyStepEvent(run: RunDetail, step: StepResult): RunDetail {
  const key = step.phase === "teardown" ? "teardown" : "steps"
  const steps = run[key].some((candidate) => candidate.step_id === step.step_id)
    ? run[key].map((candidate) =>
        candidate.step_id === step.step_id
          ? { ...candidate, ...step, type: step.type ?? candidate.type, assertions: step.assertions.length ? step.assertions : candidate.assertions }
          : candidate
      )
    : [...run[key], step]
  return { ...run, [key]: steps }
}

export function RunInspector({ runId }: { runId: number }) {
  const { t } = useT("monitors")
  const location = useLocation()
  const navigate = useNavigate()
  const prefix = routePrefix(location.pathname)
  const queryClient = useQueryClient()
  const [actionError, setActionError] = useState<string | null>(null)
  const query = useQuery({ queryKey: runQueryKey(runId), queryFn: () => fetchRun(runId) })
  const run = query.data
  usePageTitle(
    run ? t("inspector_title", { name: run.monitor?.name ?? t("dry_run_name", { target: run.target?.name ?? "" }), id: run.id }) : t("inspector_heading")
  )

  const onEvent = useCallback(
    (event: LiveEvent) => {
      if (event.type === "step") {
        queryClient.setQueryData<RunDetail>(runQueryKey(runId), (current) => (current ? applyStepEvent(current, event.step) : current))
      } else if (event.run.id === runId) {
        queryClient.setQueryData<RunDetail>(runQueryKey(runId), (current) => (current ? { ...current, ...event.run } : current))
        // The run's own state decides what else changed (teardown, artifacts).
        if (event.run.state !== "queued" && event.run.state !== "running") queryClient.invalidateQueries({ queryKey: runQueryKey(runId) })
      }
    },
    [queryClient, runId]
  )
  useMonitorsLive(onEvent, runId)

  const again = useMutation({
    mutationFn: () => runAgain(runId),
    onMutate: () => setActionError(null),
    onSuccess: (started) => {
      queryClient.invalidateQueries({ queryKey: ["monitors"] })
      navigate(withRoutePrefix(`/monitors/runs/${started.id}`, prefix))
    },
    onError: (error) => setActionError(errorMessage(error, t("error_unknown")))
  })

  if (query.isError) return <Notice tone="danger">{t("inspector_error", { message: errorMessage(query.error, t("error_unknown")) })}</Notice>
  if (!run) return <Text muted>{t("loading")}</Text>

  const name = run.monitor?.name ?? t("dry_run_name", { target: run.target?.name ?? "" })
  const reason = run.interruption_reason ?? run.cancellation_reason

  return (
    <Page.Root>
      <Page.Header>
        <Page.HeadingGroup>
          <Link className="text-sm hover:underline" to={withRoutePrefix("/monitors", prefix)}>
            {t("inspector_back")}
          </Link>
          <Page.Title>{t("inspector_title", { name, id: run.id })}</Page.Title>
          <Page.Description>
            <TonePill tone={RUN_STATE_TONES[run.state]}>{t(`run_state_${run.state}`)}</TonePill>
          </Page.Description>
        </Page.HeadingGroup>
        <Page.Actions>
          {run.can_run_again ? (
            <Button disabled={again.isPending} onClick={() => again.mutate()} variant="primary">
              {t("run_again")}
            </Button>
          ) : null}
        </Page.Actions>
      </Page.Header>

      {actionError ? <Notice tone="danger">{t("run_again_error", { message: actionError })}</Notice> : null}

      <Section.Root>
        <Section.Body padding="sm">
          <DescriptionList.Root density="compact">
            <DescriptionList.Item label={t("meta_trigger")}>{t(`trigger_${run.trigger}`, { defaultValue: run.trigger })}</DescriptionList.Item>
            <DescriptionList.Item label={t("meta_started")}>
              <RelativeTimestamp fallback={t("meta_not_started")} value={run.started_at} />
            </DescriptionList.Item>
            <DescriptionList.Item label={t("meta_duration")}>{formatDuration(run.duration_seconds)}</DescriptionList.Item>
            {run.target ? <DescriptionList.Item label={t("meta_target")}>{run.target.name}</DescriptionList.Item> : null}
            {run.version_number ? <DescriptionList.Item label={t("meta_version")}>{`v${run.version_number}`}</DescriptionList.Item> : null}
            {run.target_revision ? <DescriptionList.Item label={t("meta_revision")}>{run.target_revision}</DescriptionList.Item> : null}
            {reason ? <DescriptionList.Item label={t("meta_reason")}>{t(`reason_${reason}`, { defaultValue: reason })}</DescriptionList.Item> : null}
            {run.worker_hostname ? <DescriptionList.Item label={t("meta_worker")}>{run.worker_hostname}</DescriptionList.Item> : null}
          </DescriptionList.Root>
        </Section.Body>
      </Section.Root>

      <Section.Root>
        <Section.Header>
          <Section.Title>{t("steps_heading")}</Section.Title>
        </Section.Header>
        <Section.Body padding="sm">
          <ol className="flex flex-col gap-2" data-testid="run-steps">
            {run.steps.map((step) => (
              <StepCard key={`${step.phase}-${step.step_id}`} step={step} />
            ))}
          </ol>
        </Section.Body>
      </Section.Root>

      {run.teardown.length > 0 ? (
        <Section.Root>
          <Section.Header>
            <Section.Title>{t("teardown_heading")}</Section.Title>
            <Section.Description>{t("teardown_description")}</Section.Description>
          </Section.Header>
          <Section.Body padding="sm">
            <ol className="flex flex-col gap-2" data-testid="run-teardown">
              {run.teardown.map((step) => (
                <StepCard key={`${step.phase}-${step.step_id}`} step={step} />
              ))}
            </ol>
          </Section.Body>
        </Section.Root>
      ) : null}
    </Page.Root>
  )
}
