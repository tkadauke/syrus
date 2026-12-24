import { Notice } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { refusalsOf, type Refusal } from "../api/monitors"
import type { LocalError } from "./editorDraft"

// What a save, dry run or decision was refused for: each typed refusal at its
// path in the definition, in the server's wording.
export function RefusalList({ error, fallback }: { error: unknown; fallback: string }) {
  const refusals = refusalsOf(error)

  if (refusals.length === 0) {
    return (
      <Notice role="alert" tone="danger">
        {error instanceof Error && error.message ? error.message : fallback}
      </Notice>
    )
  }
  return <RefusalNotice refusals={refusals} />
}

export function RefusalNotice({ refusals }: { refusals: Refusal[] }) {
  const { t } = useT("monitors")
  return (
    <Notice role="alert" title={t("refused_heading", { count: refusals.length })} tone="danger">
      <ul aria-label={t("refusals_aria")} className="list-disc space-y-1 pl-5">
        {refusals.map((refusal, index) => (
          <li data-refusal-code={refusal.code} key={`${refusal.code}-${refusal.path.join(".")}-${index}`}>
            {refusal.message}
          </li>
        ))}
      </ul>
    </Notice>
  )
}

// A part of the draft that is not valid JSON never reaches the server.
export function LocalErrors({ errors }: { errors: LocalError[] }) {
  const { t } = useT("monitors")
  if (errors.length === 0) return null

  return (
    <Notice role="alert" tone="danger">
      <ul aria-label={t("local_errors_aria")} className="list-disc space-y-1 pl-5">
        {errors.map((error, index) => (
          <li data-local-error={error.part} key={`${error.part}-${error.stepId ?? ""}-${error.index ?? ""}-${index}`}>
            {t(`local_error_${error.part}`, { step: error.stepId ?? "", number: (error.index ?? 0) + 1 })}
          </li>
        ))}
      </ul>
    </Notice>
  )
}
