import { ApiError } from "../../api/client"
import { errorMessage } from "../../lib/errorMessage"

type Translate = (key: string, options?: Record<string, unknown>) => string

// The source-diff endpoint reports an unresolvable ref as the structured
// `unknown_revision` error code with the requested refs; the message text is
// never read.
export function staleRangeErrorMessage(error: unknown, t: Translate) {
  if (error instanceof ApiError && error.code === "unknown_revision") {
    const refs = (error.payload as { error?: { refs?: unknown } } | undefined)?.error?.refs
    const ref = Array.isArray(refs) ? refs.filter((value): value is string => typeof value === "string").join(", ") : ""
    if (ref) return t("source_diff_stale_ref_error", { ref })
  }

  return error instanceof Error ? error.message : errorMessage(error, t("source_diff_error"))
}
