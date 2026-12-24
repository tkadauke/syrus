<<<<<<< HEAD
import { useState } from "react"
import { useMutation, useQueryClient } from "@tanstack/react-query"
import { Button } from "@app/components/Button"
import { Notice } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { disableStep, enableStep, type MonitorStepDefinition, type SaveOutcome } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { DisableForm } from "./DisableForm"
import { formatValue } from "./format"
import { RefusalList } from "./RefusalList"
=======
import { useT } from "@app/hooks/useT"
import type { MonitorStepDefinition } from "../api/monitors"
import { formatValue } from "./format"
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)

// One assertion as a single readable line: its type, then every other field.
// The definition holds only structured values, so nothing here is parsed.
function assertionSummary(assertion: Record<string, unknown>) {
  return Object.entries(assertion)
    .filter(([key]) => key !== "id" && key !== "type")
    .map(([key, value]) => `${key}: ${typeof value === "object" ? JSON.stringify(value) : String(value)}`)
    .join(" · ")
}

<<<<<<< HEAD
// Disable or enable one step. A disable with an expiry takes effect at once;
// one without loosens the check, so the server holds it for approval and the
// step stays enabled until then.
function StepControls({ monitorId, step }: { monitorId: number; step: MonitorStepDefinition }) {
  const { t } = useT("monitors")
  const queryClient = useQueryClient()
  const [disabling, setDisabling] = useState(false)
  const [outcome, setOutcome] = useState<SaveOutcome | null>(null)
  const settle = async (result: SaveOutcome) => {
    setOutcome(result)
    setDisabling(false)
    await queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY })
  }
  const disable = useMutation({ mutationFn: (body: Parameters<typeof disableStep>[2]) => disableStep(monitorId, step.id, body), onSuccess: settle })
  const enable = useMutation({ mutationFn: () => enableStep(monitorId, step.id), onSuccess: settle })

  return (
    <div className="mt-2 space-y-2">
      {step.enabled ? (
        <Button aria-label={t("disable_step_aria", { step: step.id })} onClick={() => setDisabling(true)} size="sm" variant="secondary">
          {t("disable_step")}
        </Button>
      ) : (
        <Button aria-label={t("enable_step_aria", { step: step.id })} disabled={enable.isPending} onClick={() => enable.mutate()} size="sm" variant="secondary">
          {t("enable_step")}
        </Button>
      )}
      {disabling ? (
        <DisableForm
          error={disable.error}
          label={t("disable_step_form", { step: step.id })}
          noExpiryHint={t("disable_step_no_expiry_hint")}
          onCancel={() => setDisabling(false)}
          onSubmit={(body) => disable.mutate(body)}
          pending={disable.isPending}
        />
      ) : null}
      {enable.isError ? <RefusalList error={enable.error} fallback={t("enable_error")} /> : null}
      {outcome?.held_for_approval ? <Notice tone="warning">{t("step_change_held", { number: outcome.version?.number ?? 0 })}</Notice> : null}
    </div>
  )
}

function StepDefinition({ monitorId, step }: { monitorId?: number; step: MonitorStepDefinition }) {
=======
function StepDefinition({ step }: { step: MonitorStepDefinition }) {
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
  const { t } = useT("monitors")
  const config = Object.entries(step.config ?? {})

  return (
    <li className="rounded-[var(--radius-panel)] border border-border bg-surface px-4 py-3" data-step-id={step.id}>
      <div className="flex flex-wrap items-center gap-2">
        <span className="font-mono text-sm text-text-primary">{step.id}</span>
        <span className="rounded bg-surface-subtle px-1.5 py-0.5 font-mono text-xs text-text-muted">{step.type}</span>
        {!step.enabled ? (
          <span className="text-xs text-text-muted">
            {step.disabled_reason ? t("step_disabled_reason", { reason: step.disabled_reason }) : t("step_disabled")}
          </span>
        ) : null}
      </div>
      {config.length > 0 ? (
        <dl className="mt-2 grid grid-cols-[max-content_minmax(0,1fr)] gap-x-4 gap-y-0.5 text-xs">
          {config.map(([key, value]) => (
            <div className="contents" key={key}>
              <dt className="text-text-muted">{key}</dt>
              <dd className="min-w-0 break-words font-mono text-text-primary">{formatValue(value)}</dd>
            </div>
          ))}
        </dl>
      ) : null}
<<<<<<< HEAD
      {monitorId !== undefined ? <StepControls monitorId={monitorId} step={step} /> : null}
=======
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
      <div className="mt-2">
        <h4 className="text-xs font-medium uppercase tracking-wide text-text-muted">{t("section_assertions")}</h4>
        {step.assertions.length === 0 ? (
          <p className="text-xs text-text-muted">{t("no_assertions")}</p>
        ) : (
          <ul aria-label={t("assertions_aria", { step: step.id })} className="mt-1 space-y-0.5 text-xs">
            {step.assertions.map((assertion, index) => (
              <li data-assertion-id={assertion.id} key={assertion.id ?? index}>
                <span className="font-mono text-text-primary">{assertion.type}</span>
                <span className="text-text-muted"> {assertionSummary(assertion)}</span>
              </li>
            ))}
          </ul>
        )}
      </div>
    </li>
  )
}

<<<<<<< HEAD
export function MonitorSteps({ monitorId, steps, teardown }: { monitorId?: number; steps: MonitorStepDefinition[]; teardown: MonitorStepDefinition[] }) {
=======
export function MonitorSteps({ steps, teardown }: { steps: MonitorStepDefinition[]; teardown: MonitorStepDefinition[] }) {
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
  const { t } = useT("monitors")

  return (
    <div className="space-y-4">
      <ol aria-label={t("section_steps")} className="space-y-3">
        {steps.map((step) => (
<<<<<<< HEAD
          <StepDefinition key={step.id} monitorId={monitorId} step={step} />
=======
          <StepDefinition key={step.id} step={step} />
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
        ))}
      </ol>
      {teardown.length > 0 ? (
        <div>
          <h3 className="mb-2 text-sm font-medium text-text-primary">{t("section_teardown")}</h3>
          <ol aria-label={t("section_teardown")} className="space-y-3">
            {teardown.map((step) => (
<<<<<<< HEAD
              <StepDefinition key={step.id} monitorId={monitorId} step={step} />
=======
              <StepDefinition key={step.id} step={step} />
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
            ))}
          </ol>
        </div>
      ) : null}
    </div>
  )
}
