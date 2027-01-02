import { useActionPublisher } from "@app/pluginSdk"
import { CheckScope } from "../api/checkActions"
import { useContext, useEffect, useMemo, useRef, useState } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { Link, useLocation, useNavigate } from "react-router-dom"
import { Button } from "@app/components/Button"
import { Checkbox } from "@app/components/Checkbox"
import { Input } from "@app/components/Input"
import { Select } from "@app/components/Select"
import { Textarea } from "@app/components/Textarea"
import { Notice, Page, PageHeading } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import {
  createMonitor,
  fetchEditorOptions,
  fetchEditorState,
  fetchMonitorRun,
  startDryRun,
  updateMonitor,
  type EditorOptions,
  type EditorState,
  type MonitorEditSettings,
  type SaveOutcome
} from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { DryRunPanel } from "../components/DryRunPanel"
import { build, definitionKey, draftFrom, emptyStep, freshStepId, type Draft, type StepDraft } from "../components/editorDraft"
import { LocalErrors, RefusalList } from "../components/RefusalList"
import { StepEditor } from "../components/StepEditor"
import { VersionDiffList } from "../components/VersionsPanel"

const DEFAULT_SETTINGS: MonitorEditSettings = {
  interval_minutes: 5,
  after_deploy: false,
  alert_policy: "investigate",
  notification_channels: [],
  product_regression_handling: "offer_fix"
}

const NEW_DEFINITION = { steps: [], teardown: [], modules: [], variables: {} }

// Create a monitor (monitorId undefined) or change one. Every save goes
// through the rule service: a definition is validated, must have passed a dry
// run, and a change that loosens a check is held for an operator's approval.
export function MonitorEditorPage({ monitorId }: { monitorId?: number }) {
  const { t } = useT("monitors")
  const action = useContext(CheckScope)
  const heading = action?.key === "dry_run" ? t("actions.dry_run") : monitorId ? t("editor_heading_edit") : t("editor_heading_new")
  usePageTitle(heading)
  const options = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "options"], queryFn: fetchEditorOptions, staleTime: 30_000 })
  const state = useQuery({
    queryKey: [...MONITORS_QUERY_KEY, "editor", monitorId],
    queryFn: () => fetchEditorState(monitorId as number),
    enabled: monitorId !== undefined,
    staleTime: 0,
    gcTime: 0
  })
  useActionPublisher({ current: state.data?.monitor.action_target })
  const loading = options.isPending || (monitorId !== undefined && state.isPending)
  const failed = options.isError || state.isError
  if (action && state.isSuccess && state.data.monitor.action_target?.revision !== action.target?.revision)
    return (
      <Notice role="alert" tone="danger">
        {t("actions.stale")}
      </Notice>
    )

  return (
    <Page.Root aria-label={t("editor_aria")} gutter="responsive" size="wide">
      <Page.Header>
        <BackLink monitorId={monitorId} />
        <PageHeading>{heading}</PageHeading>
      </Page.Header>
      {loading && !failed ? <Notice>{t("loading")}</Notice> : null}
      {failed ? <Notice tone="danger">{t("editor_error_loading")}</Notice> : null}
      {options.isSuccess && (monitorId === undefined || state.isSuccess) ? <Editor monitorId={monitorId} options={options.data} state={state.data} /> : null}
    </Page.Root>
  )
}

function BackLink({ monitorId }: { monitorId?: number }) {
  const { t } = useT("monitors")
  const prefix = routePrefix(useLocation().pathname)
  return (
    <Link className="text-sm text-brand hover:underline" to={withRoutePrefix(monitorId ? `/monitors/${monitorId}` : "/monitors", prefix)}>
      {monitorId ? t("back_to_monitor") : t("back_to_monitors")}
    </Link>
  )
}

function initialDraft(options: EditorOptions, state: EditorState | undefined): Draft {
  if (state) return draftFrom({ name: state.monitor.name, targetId: state.monitor.target_id, settings: state.monitor, definition: state.definition })
  return draftFrom({ name: "", targetId: options.targets[0]?.id ?? "", settings: DEFAULT_SETTINGS, definition: NEW_DEFINITION })
}

function Editor({ monitorId, options, state }: { monitorId?: number; options: EditorOptions; state?: EditorState }) {
  const { t } = useT("monitors")
  const navigate = useNavigate()
  const monitor_action = useContext(CheckScope)
  const prefix = routePrefix(useLocation().pathname)
  const queryClient = useQueryClient()
  const [draft, setDraft] = useState<Draft>(() => initialDraft(options, state))
  const initial = useMemo(() => {
    const built = build(initialDraft(options, state))
    return definitionKey(String(state?.monitor.target_id ?? ""), built.definition)
  }, [options, state])
  const [dryRun, setDryRun] = useState<{ runId: number; key: string } | null>(null)
  const [saved, setSaved] = useState<SaveOutcome | null>(null)
  const built = useMemo(() => build(draft), [draft])
  const key = definitionKey(draft.targetId, built.definition)
  const definitionChanged = monitorId === undefined || key !== initial

  const dryRunMutation = useMutation({
    mutationFn: () =>
      startDryRun({ monitor_action: monitor_action && { ...monitor_action, key: "dry_run" }, target_id: Number(draft.targetId), definition: built.definition }),
    onSuccess: ({ run }) => setDryRun({ runId: run.id, key })
  })
  // The dry run counts only for the exact definition and target it ran.
  const current = dryRun && dryRun.key === key ? dryRun : null
  const result = useQuery({
    queryKey: [...MONITORS_QUERY_KEY, "run", current?.runId],
    queryFn: () => fetchMonitorRun(current?.runId as number),
    enabled: current !== null
  })
  const passed = result.data?.run.state === "passed"

  // A changed draft invalidates what the save mutation last said.
  useEffect(() => {
    setSaved(null)
  }, [draft])

  const saveMutation = useMutation({
    mutationFn: () => {
      if (monitorId === undefined) {
        return createMonitor({ name: draft.name, target_id: Number(draft.targetId), definition: built.definition, settings: built.settings })
      }
      return updateMonitor(monitorId, { monitor_action, settings: built.settings, ...(definitionChanged ? { definition: built.definition } : {}) })
    },
    onSuccess: async (outcome) => {
      await queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY, refetchType: monitor_action ? "none" : "active" })
      if (outcome.held_for_approval) setSaved(outcome)
      else navigate(withRoutePrefix(`/monitors/${outcome.monitor_id}`, prefix))
    }
  })

  const setStep = (phase: "steps" | "teardown", index: number, step: StepDraft) =>
    setDraft((previous) => ({ ...previous, [phase]: previous[phase].map((candidate, position) => (position === index ? step : candidate)) }))
  const removeStep = (phase: "steps" | "teardown", index: number) =>
    setDraft((previous) => ({ ...previous, [phase]: previous[phase].filter((_, position) => position !== index) }))
  const moveStep = (phase: "steps" | "teardown", index: number, offset: -1 | 1) =>
    setDraft((previous) => {
      const list = [...previous[phase]]
      const target = index + offset
      if (target < 0 || target >= list.length) return previous
      ;[list[index], list[target]] = [list[target], list[index]]
      return { ...previous, [phase]: list }
    })
  const addStep = (phase: "steps" | "teardown") => setDraft((previous) => ({ ...previous, [phase]: [...previous[phase], emptyStep(freshStepId(previous))] }))
  const setSettings = (changes: Partial<Draft["settings"]>) => setDraft((previous) => ({ ...previous, settings: { ...previous.settings, ...changes } }))

  const selectedTarget = options.targets.find((target) => String(target.id) === draft.targetId)
  const hasTarget = !!selectedTarget
  const dryOnly = monitor_action?.key === "dry_run"
  const drySection = useRef<HTMLElement>(null)
  useEffect(() => {
    if (dryOnly) drySection.current?.scrollIntoView?.({ block: "center" })
  }, [dryOnly])
  const canDryRun = hasTarget && built.errors.length === 0 && built.definition.steps.length > 0
  const canSave = !dryOnly && built.errors.length === 0 && hasTarget && (monitorId !== undefined || draft.name.trim() !== "") && (!definitionChanged || passed)

  return (
    <form
      className="space-y-8"
      onSubmit={(event) => {
        event.preventDefault()
        if (canSave) saveMutation.mutate()
      }}
    >
      <section aria-label={t("editor_section_settings")} className="space-y-4 rounded-[var(--radius-panel)] border border-border bg-surface p-4">
        <h2 className="text-base font-medium text-text-primary">{t("editor_section_settings")}</h2>
        <div className="grid gap-4 sm:grid-cols-2">
          <label className="space-y-1 text-sm">
            <span className="text-text-muted">{t("editor_name")}</span>
            <Input disabled={monitorId !== undefined} onChange={(event) => setDraft({ ...draft, name: event.target.value })} value={draft.name} />
          </label>
          <label className="space-y-1 text-sm">
            <span className="text-text-muted">{t("fact_target")}</span>
            <Select disabled={monitorId !== undefined} onChange={(event) => setDraft({ ...draft, targetId: event.target.value })} value={draft.targetId}>
              {options.targets.length === 0 ? <option value="">{t("editor_no_targets")}</option> : null}
              {options.targets.map((target) => (
                <option key={target.id} value={String(target.id)}>
                  {target.name}
                </option>
              ))}
            </Select>
          </label>
          <label className="space-y-1 text-sm">
            <span className="text-text-muted">{t("editor_interval", { min: options.interval_range.min, max: options.interval_range.max })}</span>
            <Input inputMode="numeric" onChange={(event) => setSettings({ interval_minutes: event.target.value })} value={draft.settings.interval_minutes} />
          </label>
          <div className="flex items-end">
            <Checkbox
              checked={draft.settings.after_deploy}
              label={t("schedule_after_deploy")}
              onChange={(event) => setSettings({ after_deploy: event.target.checked })}
            />
          </div>
          <label className="space-y-1 text-sm">
            <span className="text-text-muted">{t("fact_alert_policy")}</span>
            <Select onChange={(event) => setSettings({ alert_policy: event.target.value })} value={draft.settings.alert_policy}>
              {options.alert_policies.map((policy) => (
                <option key={policy} value={policy}>
                  {t(`alert_policy_${policy}`, { defaultValue: policy })}
                </option>
              ))}
            </Select>
          </label>
          <label className="space-y-1 text-sm">
            <span className="text-text-muted">{t("fact_product_regression")}</span>
            <Select onChange={(event) => setSettings({ product_regression_handling: event.target.value })} value={draft.settings.product_regression_handling}>
              {options.product_regression_handling.map((handling) => (
                <option key={handling} value={handling}>
                  {t(`product_regression_${handling}`, { defaultValue: handling })}
                </option>
              ))}
            </Select>
          </label>
          <label className="space-y-1 text-sm sm:col-span-2">
            <span className="text-text-muted">{t("editor_channels")}</span>
            <Input onChange={(event) => setSettings({ notificationChannels: event.target.value })} value={draft.settings.notificationChannels} />
          </label>
        </div>
      </section>

      <StepsSection
        addLabel={t("editor_add_step")}
        draft={draft}
        onAdd={() => addStep("steps")}
        onChange={(index, step) => setStep("steps", index, step)}
        onMove={(index, offset) => moveStep("steps", index, offset)}
        onRemove={(index) => removeStep("steps", index)}
        options={options}
        phase="steps"
        title={t("section_steps")}
      />
      <StepsSection
        addLabel={t("editor_add_teardown")}
        draft={draft}
        onAdd={() => addStep("teardown")}
        onChange={(index, step) => setStep("teardown", index, step)}
        onMove={(index, offset) => moveStep("teardown", index, offset)}
        onRemove={(index) => removeStep("teardown", index)}
        options={options}
        phase="teardown"
        title={t("section_teardown")}
      />

      <section aria-label={t("editor_section_definition")} className="space-y-3">
        <h2 className="text-base font-medium text-text-primary">{t("editor_section_definition")}</h2>
        <p className="text-xs text-text-muted">{t("editor_modules_hint", { modules: options.modules.map((entry) => entry.name).join(", ") || "—" })}</p>
        <label className="block space-y-1 text-sm">
          <span className="text-text-muted">{t("editor_modules")}</span>
          <Textarea
            className="font-mono text-xs"
            onChange={(event) => setDraft({ ...draft, modulesText: event.target.value })}
            rows={3}
            spellCheck={false}
            value={draft.modulesText}
          />
        </label>
        <label className="block space-y-1 text-sm">
          <span className="text-text-muted">{t("editor_variables")}</span>
          <Textarea
            className="font-mono text-xs"
            onChange={(event) => setDraft({ ...draft, variablesText: event.target.value })}
            rows={3}
            spellCheck={false}
            value={draft.variablesText}
          />
        </label>
      </section>

      <LocalErrors errors={built.errors} />

      <section
        ref={drySection}
        aria-label={t("editor_section_dry_run")}
        className="space-y-3 rounded-[var(--radius-panel)] border border-border bg-surface p-4"
      >
        <h2 className="text-base font-medium text-text-primary">{t("editor_section_dry_run")}</h2>
        {dryOnly && selectedTarget && (
          <p className="break-words text-sm">
            {draft.name} · {selectedTarget.name} · {selectedTarget.base_url}
          </p>
        )}
        <p className="text-sm text-text-muted">
          {dryOnly ? t("actions.dry_hint") : definitionChanged ? t("editor_dry_run_required") : t("editor_dry_run_not_needed")}
        </p>
        <Button disabled={!canDryRun || dryRunMutation.isPending} onClick={() => dryRunMutation.mutate()} type="button" variant="secondary">
          {dryRunMutation.isPending ? t("editor_dry_run_starting") : t("editor_dry_run")}
        </Button>
        {dryRunMutation.isError ? <RefusalList error={dryRunMutation.error} fallback={t("editor_dry_run_error")} /> : null}
      </section>
      {current ? <DryRunPanel runId={current.runId} /> : null}

      {saveMutation.isError ? <RefusalList error={saveMutation.error} fallback={t("editor_save_error")} /> : null}
      {saved ? <HeldNotice outcome={saved} /> : null}

      {!dryOnly && (
        <div className="flex flex-wrap items-center gap-3">
          <Button disabled={!canSave || saveMutation.isPending} type="submit" variant="primary">
            {saveMutation.isPending ? t("editor_saving") : monitorId === undefined ? t("editor_create") : t("editor_save")}
          </Button>
          {definitionChanged && !passed ? <span className="text-xs text-text-muted">{t("editor_save_needs_dry_run")}</span> : null}
        </div>
      )}
    </form>
  )
}

// A saved version that loosens a check does not become current: it waits for
// an operator's approval on the monitor page.
function HeldNotice({ outcome }: { outcome: SaveOutcome }) {
  const { t } = useT("monitors")
  const prefix = routePrefix(useLocation().pathname)
  return (
    <Notice role="status" title={t("held_heading", { number: outcome.version?.number ?? 0 })} tone="warning">
      <p>{t("held_body")}</p>
      <VersionDiffList changes={outcome.changes} />
      <Link className="mt-2 inline-block text-brand hover:underline" to={withRoutePrefix(`/monitors/${outcome.monitor_id}`, prefix)}>
        {t("held_open_monitor")}
      </Link>
    </Notice>
  )
}

function StepsSection({
  addLabel,
  draft,
  onAdd,
  onChange,
  onMove,
  onRemove,
  options,
  phase,
  title
}: {
  addLabel: string
  draft: Draft
  onAdd: () => void
  onChange: (index: number, step: StepDraft) => void
  onMove: (index: number, offset: -1 | 1) => void
  onRemove: (index: number) => void
  options: EditorOptions
  phase: "steps" | "teardown"
  title: string
}) {
  return (
    <section aria-label={title} className="space-y-3">
      <h2 className="text-base font-medium text-text-primary">{title}</h2>
      <ol aria-label={title} className="space-y-3">
        {draft[phase].map((step, index) => (
          <StepEditor
            assertionTypes={options.assertion_types}
            draft={draft}
            key={step.key}
            onChange={(next) => onChange(index, next)}
            onMove={(offset) => onMove(index, offset)}
            onRemove={() => onRemove(index)}
            phase={phase}
            step={step}
            stepTypes={options.step_types}
          />
        ))}
      </ol>
      <Button onClick={onAdd} type="button" variant="secondary">
        {addLabel}
      </Button>
    </section>
  )
}
