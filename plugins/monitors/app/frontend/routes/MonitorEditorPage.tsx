import { useEffect, useMemo, useState } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { Button } from "@app/components/Button"
import { Form } from "@app/components/ui/Form"
import { Notice, Page, PageHeading } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import {
  ALERT_POLICIES,
  PRODUCT_REGRESSION_HANDLING,
  createMonitor,
  dryRunDefinition,
  fetchMonitorEditor,
  fetchSharedModules,
  fetchTargets,
  refusalsOf,
  updateMonitor,
  type ChangeOutcome,
  type MonitorDefinition,
  type Refusal,
  type SettingsInput
} from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { DryRunResult, useDryRun } from "../components/editor/DryRunResult"
import { emptyStep, toDefinition, toDraft, type DefinitionDraft, type StepDraft } from "../components/editor/definitionDraft"
import { ProblemList, RefusalList } from "../components/editor/RefusalList"
import { StepEditor } from "../components/editor/StepEditor"

const NEW_DEFINITION: MonitorDefinition = {
  steps: [
    {
      id: "health",
      type: "http",
      config: { method: "GET", path: "/health", timeout_ms: 5000 },
      assertions: [{ id: "status_ok", type: "status", op: "equals", value: 200 }]
    }
  ],
  teardown: []
}
const DEFAULT_SETTINGS: SettingsInput = {
  interval_minutes: 5,
  after_deploy: false,
  alert_policy: "investigate",
  notification_channels: [],
  product_regression_handling: "offer_fix"
}

// Create a monitor, or change one. Everything goes through the rule service:
// a dry run against the target is required before a changed definition can be
// saved, and a change that loosens a check is saved as a pending version that
// an operator approves on the monitor page.
export function MonitorEditorPage({ monitorId }: { monitorId: number | null }) {
  const { t } = useT("monitors")
  const creating = monitorId === null
  usePageTitle(creating ? t("editor_heading_new") : t("editor_heading_edit"))
  const editor = useQuery({
    queryKey: [...MONITORS_QUERY_KEY, "editor", monitorId],
    queryFn: () => fetchMonitorEditor(monitorId as number),
    enabled: !creating
  })
  const targets = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "targets"], queryFn: fetchTargets })
  const modules = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "shared_modules"], queryFn: fetchSharedModules })

  const loading = (!creating && editor.isPending) || targets.isPending
  const failed = (!creating && editor.isError) || targets.isError

  return (
    <Page.Root aria-label={t("editor_aria")} gutter="responsive" size="wide">
      <Page.Header>
        <BackLink monitorId={monitorId} />
        <PageHeading>{creating ? t("editor_heading_new") : t("editor_heading_edit")}</PageHeading>
      </Page.Header>
      {loading ? <Notice>{t("loading")}</Notice> : null}
      {failed ? <Notice tone="danger">{t("editor_error_loading")}</Notice> : null}
      {targets.isSuccess && (creating || editor.isSuccess) ? (
        <EditorForm
          canChange={creating ? targets.data.can_change : Boolean(editor.data?.can_change)}
          initial={creating ? null : (editor.data ?? null)}
          moduleNames={(modules.data?.shared_modules ?? []).map((entry) => entry.name)}
          monitorId={monitorId}
          targets={targets.data.targets}
        />
      ) : null}
    </Page.Root>
  )
}

function BackLink({ monitorId }: { monitorId: number | null }) {
  const { t } = useT("monitors")
  const prefix = routePrefix(useLocation().pathname)
  return (
    <Link className="text-sm text-brand hover:underline" to={withRoutePrefix(monitorId === null ? "/monitors" : `/monitors/${monitorId}`, prefix)}>
      {monitorId === null ? t("back_to_monitors") : t("back_to_monitor")}
    </Link>
  )
}

type FormProps = {
  monitorId: number | null
  initial: Awaited<ReturnType<typeof fetchMonitorEditor>> | null
  targets: Awaited<ReturnType<typeof fetchTargets>>["targets"]
  moduleNames: string[]
  canChange: boolean
}

function EditorForm({ monitorId, initial, targets, moduleNames, canChange }: FormProps) {
  const { t } = useT("monitors")
  const prefix = routePrefix(useLocation().pathname)
  const queryClient = useQueryClient()
  const [name, setName] = useState(initial?.monitor.name ?? "")
  const [targetId, setTargetId] = useState<number | null>(initial?.monitor.target_id ?? targets[0]?.id ?? null)
  const [settings, setSettings] = useState<SettingsInput>(
    initial
      ? {
          interval_minutes: initial.monitor.interval_minutes,
          after_deploy: initial.monitor.after_deploy,
          alert_policy: initial.monitor.alert_policy,
          notification_channels: initial.monitor.notification_channels,
          product_regression_handling: initial.monitor.product_regression_handling
        }
      : DEFAULT_SETTINGS
  )
  const [draft, setDraft] = useState<DefinitionDraft>(() => toDraft(initial?.definition ?? NEW_DEFINITION))
  const baseline = useMemo(() => (initial ? JSON.stringify(toDefinition(toDraft(initial.definition)).definition) : null), [initial])
  const [refusals, setRefusals] = useState<Refusal[]>([])
  const [dryRunId, setDryRunId] = useState<number | null>(null)
  const [dryRunKey, setDryRunKey] = useState<string | null>(null)
  const [outcome, setOutcome] = useState<ChangeOutcome | null>(null)
  const dryRun = useDryRun(dryRunId)

  const { definition, problems } = useMemo(() => toDefinition(draft), [draft])
  const definitionKey = `${targetId}:${JSON.stringify(definition)}`
  const definitionChanged = baseline === null || JSON.stringify(definition) !== baseline
  const dryRunPassed = dryRunKey === definitionKey && dryRun.data?.run.state === "passed"
  const dryRunStale = dryRunKey !== null && dryRunKey !== definitionKey

  // A change after a dry run makes that dry run stale; the server checks the
  // same thing, the editor only keeps the operator from trying.
  useEffect(() => setOutcome(null), [definitionKey])

  const dryRunMutation = useMutation({
    mutationFn: () => dryRunDefinition({ target_id: targetId as number, definition }),
    onMutate: () => setRefusals([]),
    onSuccess: ({ run }) => {
      setDryRunId(run.id)
      setDryRunKey(definitionKey)
    },
    onError: (error) => setRefusals(refusalsOf(error))
  })

  const saveMutation = useMutation({
    mutationFn: () => {
      const input = { name, definition: definitionChanged ? definition : undefined, settings }
      return monitorId === null ? createMonitor({ name, target_id: targetId as number, definition, settings }) : updateMonitor(monitorId, input)
    },
    onMutate: () => setRefusals([]),
    onSuccess: async (result) => {
      setOutcome(result)
      await queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY })
    },
    onError: (error) => setRefusals(refusalsOf(error))
  })

  const blocked = !canChange || problems.length > 0 || targetId === null
  const needsDryRun = definitionChanged && !dryRunPassed
  const savedMonitorId = outcome?.monitor.id ?? monitorId

  const setStep = (phase: "steps" | "teardown", index: number, step: StepDraft) =>
    setDraft((current) => ({ ...current, [phase]: current[phase].map((entry, position) => (position === index ? step : entry)) }))
  const moveStep = (phase: "steps" | "teardown", index: number, direction: -1 | 1) =>
    setDraft((current) => {
      const list = [...current[phase]]
      const [moved] = list.splice(index, 1)
      list.splice(index + direction, 0, moved)
      return { ...current, [phase]: list }
    })
  const removeStep = (phase: "steps" | "teardown", index: number) =>
    setDraft((current) => ({ ...current, [phase]: current[phase].filter((_, position) => position !== index) }))
  const addStep = (phase: "steps" | "teardown") => setDraft((current) => ({ ...current, [phase]: [...current[phase], emptyStep()] }))

  const setModule = (moduleName: string, used: boolean) =>
    setDraft((current) => ({
      ...current,
      modules: used ? [...current.modules, { name: moduleName }] : current.modules.filter((entry) => entry.name !== moduleName)
    }))

  if (targets.length === 0) {
    return (
      <Notice>
        {t("editor_no_targets")}{" "}
        <Link className="text-brand hover:underline" to={withRoutePrefix("/monitors/targets", prefix)}>
          {t("editor_create_target")}
        </Link>
      </Notice>
    )
  }

  return (
    <form className="space-y-8" onSubmit={(event) => event.preventDefault()}>
      {!canChange ? <Notice>{t("editor_read_only")}</Notice> : null}

      <section aria-label={t("editor_section_basics")} className="space-y-3">
        <h2 className="text-base font-medium text-text-primary">{t("editor_section_basics")}</h2>
        <div className="grid gap-3 sm:grid-cols-2">
          <Form.Field controlId="monitor-name">
            <Form.Label>{t("editor_name")}</Form.Label>
            <Form.Input onChange={(event) => setName(event.target.value)} value={name} />
          </Form.Field>
          <Form.Field controlId="monitor-target">
            <Form.Label>{t("fact_target")}</Form.Label>
            <Form.Select disabled={monitorId !== null} onChange={(event) => setTargetId(Number(event.target.value))} value={targetId ?? ""}>
              {targets.map((target) => (
                <option key={target.id} value={target.id}>
                  {target.name}
                </option>
              ))}
            </Form.Select>
            <Form.HelpText>{t("editor_target_help")}</Form.HelpText>
          </Form.Field>
        </div>
      </section>

      <section aria-label={t("editor_section_schedule")} className="space-y-3">
        <h2 className="text-base font-medium text-text-primary">{t("editor_section_schedule")}</h2>
        <div className="grid gap-3 sm:grid-cols-2">
          <Form.Field controlId="monitor-interval">
            <Form.Label>{t("editor_interval")}</Form.Label>
            <Form.Input
              max={60}
              min={1}
              onChange={(event) => setSettings({ ...settings, interval_minutes: Number(event.target.value) })}
              type="number"
              value={settings.interval_minutes}
            />
          </Form.Field>
          <Form.Field controlId="monitor-after-deploy">
            <Form.Checkbox
              checked={settings.after_deploy}
              label={t("editor_after_deploy")}
              onChange={(event) => setSettings({ ...settings, after_deploy: event.target.checked })}
            />
          </Form.Field>
          <Form.Field controlId="monitor-alert-policy">
            <Form.Label>{t("fact_alert_policy")}</Form.Label>
            <Form.Select onChange={(event) => setSettings({ ...settings, alert_policy: event.target.value })} value={settings.alert_policy}>
              {ALERT_POLICIES.map((policy) => (
                <option key={policy} value={policy}>
                  {t(`alert_policy_${policy}`)}
                </option>
              ))}
            </Form.Select>
          </Form.Field>
          <Form.Field controlId="monitor-product-regression">
            <Form.Label>{t("fact_product_regression")}</Form.Label>
            <Form.Select
              onChange={(event) => setSettings({ ...settings, product_regression_handling: event.target.value })}
              value={settings.product_regression_handling}
            >
              {PRODUCT_REGRESSION_HANDLING.map((handling) => (
                <option key={handling} value={handling}>
                  {t(`product_regression_${handling}`)}
                </option>
              ))}
            </Form.Select>
          </Form.Field>
          <Form.Field controlId="monitor-channels">
            <Form.Label>{t("fact_channels")}</Form.Label>
            <Form.Input
              onChange={(event) =>
                setSettings({
                  ...settings,
                  notification_channels: event.target.value
                    .split(",")
                    .map((entry) => entry.trim())
                    .filter(Boolean)
                })
              }
              value={settings.notification_channels.join(", ")}
            />
            <Form.HelpText>{t("editor_channels_help")}</Form.HelpText>
          </Form.Field>
        </div>
      </section>

      <section aria-label={t("editor_section_definition")} className="space-y-3">
        <h2 className="text-base font-medium text-text-primary">{t("editor_section_definition")}</h2>
        <Form.Field controlId="monitor-variables">
          <Form.Label>{t("editor_variables")}</Form.Label>
          <Form.Textarea
            className="font-mono text-xs"
            onChange={(event) => setDraft({ ...draft, variablesText: event.target.value })}
            rows={3}
            value={draft.variablesText}
          />
          <Form.HelpText>{t("editor_variables_help")}</Form.HelpText>
        </Form.Field>
        {moduleNames.length > 0 ? (
          <fieldset className="space-y-1">
            <legend className="text-sm font-medium text-text-primary">{t("editor_modules")}</legend>
            {moduleNames.map((moduleName) => (
              <Form.Field controlId={`module-${moduleName}`} key={moduleName}>
                <Form.Checkbox
                  checked={draft.modules.some((entry) => entry.name === moduleName)}
                  label={moduleName}
                  onChange={(event) => setModule(moduleName, event.target.checked)}
                />
              </Form.Field>
            ))}
          </fieldset>
        ) : null}
        {(["steps", "teardown"] as const).map((phase) => (
          <div className="space-y-2" key={phase}>
            <h3 className="text-sm font-medium text-text-primary">{phase === "steps" ? t("section_steps") : t("section_teardown")}</h3>
            <ol aria-label={phase === "steps" ? t("editor_steps_aria") : t("editor_teardown_aria")} className="space-y-3">
              {draft[phase].map((step, index) => (
                <StepEditor
                  count={draft[phase].length}
                  index={index}
                  key={step.key}
                  onChange={(changed) => setStep(phase, index, changed)}
                  onMove={(direction) => moveStep(phase, index, direction)}
                  onRemove={() => removeStep(phase, index)}
                  phase={phase}
                  step={step}
                />
              ))}
            </ol>
            <Button onClick={() => addStep(phase)} size="sm" variant="secondary">
              {phase === "steps" ? t("editor_add_step") : t("editor_add_teardown_step")}
            </Button>
          </div>
        ))}
      </section>

      <ProblemList problems={problems} />
      <RefusalList refusals={refusals} />

      <section aria-label={t("editor_section_save")} className="space-y-3">
        <div className="flex flex-wrap items-center gap-3">
          <Button disabled={blocked || dryRunMutation.isPending} onClick={() => dryRunMutation.mutate()} variant="secondary">
            {dryRunMutation.isPending ? t("editor_dry_run_pending") : t("editor_dry_run")}
          </Button>
          <Button disabled={blocked || needsDryRun || saveMutation.isPending} onClick={() => saveMutation.mutate()}>
            {saveMutation.isPending ? t("editor_saving") : t("editor_save")}
          </Button>
          {definitionChanged && !dryRunPassed ? (
            <span
              className="text-sm text-text-muted"
              data-dry-run-status={dryRunStale ? "stale" : dryRunKey === null ? "required" : (dryRun.data?.run.state ?? "pending")}
            >
              {dryRunStale ? t("editor_dry_run_stale") : dryRunKey === null ? t("editor_dry_run_required") : t("editor_dry_run_not_passed")}
            </span>
          ) : null}
          {dryRunPassed ? <span className="text-sm text-text-muted">{t("editor_dry_run_passed")}</span> : null}
        </div>
        {outcome ? <SavedNotice monitorId={savedMonitorId} outcome={outcome} /> : null}
      </section>

      {dryRunId !== null ? <DryRunResult failed={dryRun.isError} inspection={dryRun.data} loading={dryRun.isPending} /> : null}
    </form>
  )
}

function SavedNotice({ monitorId, outcome }: { monitorId: number | null; outcome: ChangeOutcome }) {
  const { t } = useT("monitors")
  const prefix = routePrefix(useLocation().pathname)
  return (
    <Notice tone={outcome.held_for_approval ? "warning" : "success"} data-saved={outcome.held_for_approval ? "pending" : "current"}>
      <p>
        {outcome.held_for_approval
          ? t("editor_saved_pending", { number: outcome.version?.number })
          : outcome.version
            ? t("editor_saved_version", { number: outcome.version.number })
            : t("editor_saved_settings")}
      </p>
      {monitorId !== null ? (
        <Link className="text-brand hover:underline" to={withRoutePrefix(`/monitors/${monitorId}`, prefix)}>
          {t("editor_view_monitor")}
        </Link>
      ) : null}
    </Notice>
  )
}
