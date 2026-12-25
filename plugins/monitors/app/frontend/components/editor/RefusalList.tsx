import { useT } from "@app/hooks/useT"
import { Notice } from "@app/components/ui"
import type { DraftProblem } from "./definitionDraft"
import type { Refusal } from "../../api/monitors"

// What the rule service refused, one entry per typed refusal. The message is
// the server's translation of the code and its fields; the code and the path
// into the definition are shown beside it and are what tests read.
export function RefusalList({ refusals }: { refusals: Refusal[] }) {
  const { t } = useT("monitors")
  if (refusals.length === 0) return null
  return (
    <Notice tone="danger">
      <p className="font-medium">{t("editor_refused")}</p>
      <ul aria-label={t("editor_refusals_aria")} className="mt-1 list-disc space-y-1 pl-5">
        {refusals.map((refusal, index) => (
          <li data-refusal-code={refusal.code} key={`${refusal.code}-${refusal.path.join(".")}-${index}`}>
            {refusal.message}
            {refusal.path.length > 0 ? <span className="ml-2 font-mono text-xs opacity-80">{refusal.path.join(".")}</span> : null}
          </li>
        ))}
      </ul>
    </Notice>
  )
}

// What could not even be sent: a JSON field that does not parse.
export function ProblemList({ problems }: { problems: DraftProblem[] }) {
  const { t } = useT("monitors")
  if (problems.length === 0) return null
  return (
    <Notice tone="warning">
      <ul aria-label={t("editor_problems_aria")} className="list-disc space-y-1 pl-5">
        {problems.map((problem, index) => (
          <li data-problem={`${problem.kind}:${problem.where}`} key={index}>
            {t(`editor_problem_${problem.kind}_${problem.where}`, { step: problem.stepId ?? "", assertion: problem.assertionId ?? "" })}
          </li>
        ))}
      </ul>
    </Notice>
  )
}
