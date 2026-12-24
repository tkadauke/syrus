import { useT } from "@app/hooks/useT"
import type { MonitorStepDefinition } from "../api/monitors"
import { formatValue } from "./format"

// One assertion as a single readable line: its type, then every other field.
// The definition holds only structured values, so nothing here is parsed.
function assertionSummary(assertion: Record<string, unknown>) {
  return Object.entries(assertion)
    .filter(([key]) => key !== "id" && key !== "type")
    .map(([key, value]) => `${key}: ${typeof value === "object" ? JSON.stringify(value) : String(value)}`)
    .join(" · ")
}

function StepDefinition({ step }: { step: MonitorStepDefinition }) {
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

export function MonitorSteps({ steps, teardown }: { steps: MonitorStepDefinition[]; teardown: MonitorStepDefinition[] }) {
  const { t } = useT("monitors")

  return (
    <div className="space-y-4">
      <ol aria-label={t("section_steps")} className="space-y-3">
        {steps.map((step) => (
          <StepDefinition key={step.id} step={step} />
        ))}
      </ol>
      {teardown.length > 0 ? (
        <div>
          <h3 className="mb-2 text-sm font-medium text-text-primary">{t("section_teardown")}</h3>
          <ol aria-label={t("section_teardown")} className="space-y-3">
            {teardown.map((step) => (
              <StepDefinition key={step.id} step={step} />
            ))}
          </ol>
        </div>
      ) : null}
    </div>
  )
}
