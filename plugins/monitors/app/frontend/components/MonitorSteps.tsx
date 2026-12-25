import { useState } from "react"
import { useMutation, useQueryClient } from "@tanstack/react-query"
import { Button } from "@app/components/Button"
import { Notice } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { disableStep, enableStep, refusalsOf, type ChangeOutcome, type MonitorStepDefinition, type Refusal } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { DisableForm } from "./DisableForm"
import { RefusalList } from "./editor/RefusalList"
import { formatValue } from "./format"

// One assertion as a single readable line: its type, then every other field.
// The definition holds only structured values, so nothing here is parsed.
function assertionSummary(assertion: Record<string, unknown>) {
  return Object.entries(assertion)
    .filter(([key]) => key !== "id" && key !== "type")
    .map(([key, value]) => `${key}: ${typeof value === "object" ? JSON.stringify(value) : String(value)}`)
    .join(" · ")
}

function StepDefinition({ step, monitorId }: { step: MonitorStepDefinition; monitorId?: number }) {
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
      {monitorId !== undefined ? <StepControls monitorId={monitorId} step={step} /> : null}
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

// `monitorId` turns on the per-step controls: pass it only for an operator.
export function MonitorSteps({ steps, teardown, monitorId }: { steps: MonitorStepDefinition[]; teardown: MonitorStepDefinition[]; monitorId?: number }) {
  const { t } = useT("monitors")

  return (
    <div className="space-y-4">
      <ol aria-label={t("section_steps")} className="space-y-3">
        {steps.map((step) => (
          <StepDefinition key={step.id} monitorId={monitorId} step={step} />
        ))}
      </ol>
      {teardown.length > 0 ? (
        <div>
          <h3 className="mb-2 text-sm font-medium text-text-primary">{t("section_teardown")}</h3>
          <ol aria-label={t("section_teardown")} className="space-y-3">
            {teardown.map((step) => (
              <StepDefinition key={step.id} monitorId={monitorId} step={step} />
            ))}
          </ol>
        </div>
      ) : null}
    </div>
  )
}

// Disable or enable one step. Disabling without an expiry loosens the check,
// so the rule service saves it as a pending version; the notice says so.
function StepControls({ monitorId, step }: { monitorId: number; step: MonitorStepDefinition }) {
  const { t } = useT("monitors")
  const queryClient = useQueryClient()
  const [disabling, setDisabling] = useState(false)
  const [refusals, setRefusals] = useState<Refusal[]>([])
  const [outcome, setOutcome] = useState<ChangeOutcome | null>(null)
  const done = async (result: ChangeOutcome) => {
    setOutcome(result)
    setDisabling(false)
    await queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY })
  }
  const disable = useMutation({
    mutationFn: (input: { reason: string; until?: string | null }) => disableStep(monitorId, step.id, input),
    onMutate: () => setRefusals([]),
    onSuccess: done,
    onError: (error) => setRefusals(refusalsOf(error))
  })
  const enable = useMutation({
    mutationFn: () => enableStep(monitorId, step.id),
    onMutate: () => setRefusals([]),
    onSuccess: done,
    onError: (error) => setRefusals(refusalsOf(error))
  })

  return (
    <div className="mt-2 space-y-2">
      {step.enabled ? (
        <Button disabled={disabling} onClick={() => setDisabling(true)} size="sm" variant="secondary">
          {t("controls_disable_step", { step: step.id })}
        </Button>
      ) : (
        <Button disabled={enable.isPending} onClick={() => enable.mutate()} size="sm" variant="secondary">
          {t("controls_enable_step", { step: step.id })}
        </Button>
      )}
      {disabling ? (
        <DisableForm
          idPrefix={`step-${step.id}-disable`}
          onCancel={() => setDisabling(false)}
          onSubmit={(input) => disable.mutate(input)}
          pending={disable.isPending}
        />
      ) : null}
      <RefusalList refusals={refusals} />
      {outcome?.held_for_approval ? <Notice tone="warning">{t("controls_step_pending", { number: outcome.version?.number })}</Notice> : null}
    </div>
  )
}
