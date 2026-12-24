import { useT } from "@app/hooks/useT"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { monitorArtifactPath, type ArtifactJson, type StepEntry } from "../api/monitors"
import { formatDuration, formatValue } from "./format"
import { OutcomePill } from "./RunStatePill"

const FAILING_OUTCOMES = ["assertion_failed", "timeout", "unreachable", "auth_failed", "script_error", "setup_failed"]

// One step of a run: its outcome and the typed fields the outcome carries
// (the expected and actual values of a failed assertion among them), its
// timing, the request and response, script log lines and other evidence.
export function StepCard({ runId, step }: { runId: number; step: StepEntry }) {
  const { t } = useT("monitors")
  const failing = step.outcome != null && FAILING_OUTCOMES.includes(step.outcome)
  const byKind = (kind: ArtifactJson["kind"]) => step.artifacts.filter((artifact) => artifact.kind === kind)
  const fields = Object.entries(step.fields ?? {})

  return (
    <li className="rounded-[var(--radius-panel)] border border-border bg-surface" data-step-id={step.id} data-outcome={step.outcome ?? "pending"}>
      <details open={failing || step.outcome === null}>
        <summary className="flex cursor-pointer flex-wrap items-center gap-2 px-4 py-3">
          <span className="font-mono text-sm text-text-primary">{step.id}</span>
          <span className="rounded bg-surface-subtle px-1.5 py-0.5 font-mono text-xs text-text-muted">{step.type}</span>
          <OutcomePill outcome={step.outcome} />
          {!step.enabled ? <span className="text-xs text-text-muted">{t("step_disabled")}</span> : null}
          <span className="ml-auto flex items-center gap-3 text-xs text-text-muted">
            {step.started_at ? <RelativeTimestamp value={step.started_at} /> : null}
            <span>{formatDuration(step.duration_ms)}</span>
          </span>
        </summary>

        <div className="space-y-4 border-t border-border px-4 py-3 text-sm">
          {fields.length > 0 ? (
            <section aria-label={t("section_result")}>
              <h4 className="mb-1 text-xs font-medium uppercase tracking-wide text-text-muted">{t("section_result")}</h4>
              <dl className="grid grid-cols-[max-content_minmax(0,1fr)] gap-x-4 gap-y-1">
                {fields.map(([key, value]) => (
                  <div className="contents" key={key}>
                    <dt className="text-text-muted">{t(`field_${key}`, { defaultValue: key })}</dt>
                    <dd className="min-w-0">
                      <pre className="whitespace-pre-wrap break-words font-mono text-xs text-text-primary" data-field={key}>
                        {formatValue(value)}
                      </pre>
                    </dd>
                  </div>
                ))}
              </dl>
            </section>
          ) : null}

          {step.assertions.length > 0 ? (
            <section aria-label={t("section_assertions")}>
              <h4 className="mb-1 text-xs font-medium uppercase tracking-wide text-text-muted">{t("section_assertions")}</h4>
              <ul className="space-y-0.5 font-mono text-xs text-text-primary">
                {step.assertions.map((assertion, index) => (
                  <li key={String(assertion.id ?? index)}>
                    {String(assertion.id ?? index)} · {String(assertion.type ?? "")}
                  </li>
                ))}
              </ul>
            </section>
          ) : null}

          {step.config && Object.keys(step.config).length > 0 ? (
            <EvidenceBlock label={t("section_request")}>
              <pre className="whitespace-pre-wrap break-words font-mono text-xs text-text-primary">{formatValue(step.config)}</pre>
              {byKind("request_body").map((artifact) => (
                <TextArtifact artifact={artifact} key={artifact.id} runId={runId} />
              ))}
            </EvidenceBlock>
          ) : null}

          <ArtifactSection artifacts={byKind("response_body")} label={t("section_response")} runId={runId} />
          <ArtifactSection artifacts={byKind("script_log")} label={t("section_script_log")} lines runId={runId} />
          <ArtifactSection artifacts={byKind("console_log")} label={t("section_console")} runId={runId} />
          <ArtifactSection artifacts={byKind("network_log")} label={t("section_network")} runId={runId} />
          {byKind("screenshot").length > 0 ? (
            <EvidenceBlock label={t("section_screenshots")}>
              <div className="flex flex-wrap gap-3">
                {byKind("screenshot").map((artifact) => (
                  <a href={monitorArtifactPath(runId, artifact.id)} key={artifact.id} rel="noreferrer" target="_blank">
                    <img
                      alt={t("screenshot_alt", { step: step.id })}
                      className="max-h-48 rounded border border-border"
                      src={monitorArtifactPath(runId, artifact.id)}
                    />
                  </a>
                ))}
              </div>
            </EvidenceBlock>
          ) : null}
        </div>
      </details>
    </li>
  )
}

function EvidenceBlock({ children, label }: { children: React.ReactNode; label: string }) {
  return (
    <section aria-label={label}>
      <h4 className="mb-1 text-xs font-medium uppercase tracking-wide text-text-muted">{label}</h4>
      <div className="space-y-2">{children}</div>
    </section>
  )
}

function ArtifactSection({ artifacts, label, lines = false, runId }: { artifacts: ArtifactJson[]; label: string; lines?: boolean; runId: number }) {
  if (artifacts.length === 0) return null

  return (
    <EvidenceBlock label={label}>
      {artifacts.map((artifact) => (
        <TextArtifact artifact={artifact} key={artifact.id} lines={lines} runId={runId} />
      ))}
    </EvidenceBlock>
  )
}

function TextArtifact({ artifact, lines = false, runId }: { artifact: ArtifactJson; lines?: boolean; runId: number }) {
  const { t } = useT("monitors")
  const content = artifact.content ?? ""

  return (
    <div>
      {lines ? (
        <ol className="max-h-72 overflow-auto rounded bg-surface-subtle p-2 font-mono text-xs text-text-primary" data-testid="log-lines">
          {content.split("\n").map((line, index) => (
            <li className="flex gap-3" key={index}>
              <span className="w-8 shrink-0 select-none text-right text-text-muted">{index + 1}</span>
              <span className="min-w-0 whitespace-pre-wrap break-words">{line}</span>
            </li>
          ))}
        </ol>
      ) : (
        <pre className="max-h-72 overflow-auto whitespace-pre-wrap break-words rounded bg-surface-subtle p-2 font-mono text-xs text-text-primary">
          {content}
        </pre>
      )}
      {artifact.truncated ? (
        <p className="mt-1 text-xs text-text-muted">
          {t("artifact_truncated")}{" "}
          <a className="text-brand hover:underline" href={monitorArtifactPath(runId, artifact.id)}>
            {t("artifact_download")}
          </a>
        </p>
      ) : null}
    </div>
  )
}
