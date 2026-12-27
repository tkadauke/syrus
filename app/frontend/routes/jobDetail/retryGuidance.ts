import type { JobDetailPayload } from "../../api/jobs"

type Translate = (key: string, options?: Record<string, unknown>) => string

export function retryGuidanceConfig(payload: JobDetailPayload, t: Translate) {
  const decision = payload.actions.recovery_decision
  const failures = decision?.measured_failures ?? []

  return {
    required: decision?.guidance === "required" || decision?.recommended_action === "answer_question",
    initialFeedback: [
      decision?.guidance && decision.guidance !== "required" && decision.guidance !== "optional" ? decision.guidance : null,
      failures.length ? t("recovery_guidance_failures", { failures: failures.join(", ") }) : null
    ]
      .filter(Boolean)
      .join("\n\n")
  }
}

export function failedStepRetryRequiresGuidance(payload: JobDetailPayload) {
  const decision = payload.actions.recovery_decision
  return decision?.mode === "failed_step" && decision.guidance === "required"
}
