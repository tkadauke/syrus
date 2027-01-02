import { adapter, type Command, type Context, type Invocation, type Provider } from "../types"
import { postJson } from "../../api/client"
import { actionIcon } from "../../routes/dashboard/actionIcons"
import { dashboard, hasJobSelection, table, type Review } from "../../routes/dashboard/actionBindings"

const operations = [
  [199, "retry"],
  [200, "retry_provider", "provider"],
  [201, "close"],
  [202, "approve"],
  [203, "accept_triage"],
  [204, "claim"],
  [205, "release_claim"],
  [206, "release_from_backlog"],
  [207, "move_to_backlog"],
  [208, "assign_owner", "owner_user_id"],
  [209, "set_priority", "priority"],
  [210, "pause"],
  [211, "unpause"],
  [212, "review_approve"],
  [213, "commit_review_approval"],
  [214, "apply_tag", "tag_name"],
  [215, "copy_identifiers"],
  [216, "add_to_epic", "epic_id"],
  [217, "export_selection", "format"]
] as const
type Response = { message: string; review_jobs?: Review[]; options?: string[][]; affected_job_ids?: number[]; skipped_job_ids?: number[] }
export function requestJobs(context: Context, key: string, values: Record<string, unknown>, signal: AbortSignal) {
  return postJson<Response>(
    "/api/v1/app/dashboard/jobs/bulk",
    {
      account: context.account,
      targets: context.selection,
      job_ids: context.selection.map((target) => Number(target.id)),
      bulk_action: key,
      ...values
    },
    signal
  )
}

function commands(context: Context): Command[] {
  const view = dashboard(context)
  const rows = table(context)
  if (!view || view.payload.subject !== "job" || !rows || rows.selected.length < 2) return []
  const { t, cache, review: openReview } = view
  const jobs = rows.selected.filter((row) => row.type === "job")
  const labels = jobs.map((job) => "JOB-" + job.id)
  const invalid = () => new TypeError(t("actions.invalid"))
  const refresh = () => cache.invalidateQueries({ queryKey: ["dashboard"] })
  async function review({ signal }: Invocation) {
    const { review_jobs } = await requestJobs(context, "review_approve", {}, signal)
    const ordered = jobs.map((job) => review_jobs?.find((row) => row.id === job.id))
    if (!ordered.every((row): row is Review => !!row)) throw invalid()
    signal.throwIfAborted()
    if (!(await openReview(ordered, signal))) return { status: "cancelled" as const }
    signal.throwIfAborted()
    const approval_choices = Object.fromEntries(jobs.map((job) => [job.id, "approve"]))
    const review_revisions = Object.fromEntries(ordered.map((job) => [job.id, job.review_revision]))
    const result = await requestJobs(context, "commit_review_approval", { approval_choices, review_revisions }, signal)
    await refresh()
    return { status: "handoff" as const, message: result.message }
  }
  return operations.map(([id, key, field]): Command => {
    const base = {
      key,
      inventory: [id],
      label: t("actions." + key),
      group: t("actions.jobs"),
      aliases: [],
      icon: actionIcon(key, "job"),
      target: "selection" as const,
      eligible: (ctx: Context) =>
        !!dashboard(ctx) && !!table(ctx) && ctx.focus?.revision === context.focus?.revision && ctx.current?.revision === context.current?.revision
    }
    if (key === "commit_review_approval") return { ...base, flow: "protected", handoff: review }
    return {
      ...base,
      flow: key === "copy_identifiers" ? "direct" : key === "export_selection" ? "picker" : field ? "form-confirmation" : "confirmation",
      prepare: adapter(
        (input) => {
          if (!field) return ""
          if (typeof input !== "string" || !input.trim()) throw invalid()
          const value = input.trim()
          if (field === "priority" && !view.payload.controls.priorities?.some((option) => option.value === value)) throw invalid()
          if (field === "owner_user_id" && !view.payload.controls.owners.some((option) => String(option.id) === value)) throw invalid()
          if (field === "epic_id" && !/^[1-9]\d*$/.test(value)) throw invalid()
          if (field === "format" && !["csv", "json"].includes(value)) throw invalid()
          return value
        },
        async (request, value) => {
          if (key === "review_approve") return review(request)
          if (key === "copy_identifiers") await navigator.clipboard.writeText(labels.join(", "))
          else if (key === "export_selection") {
            const records = jobs.map(({ id, title, state, priority, repository }) => ({ id: "JOB-" + id, title, state, priority, repository: repository.slug }))
            const quote = (s: string) => '"' + (/^[\s=+@-]/.test(s) ? "'" : "") + s.replaceAll('"', '""') + '"'
            const content =
              value === "json"
                ? JSON.stringify(records, null, 2)
                : [Object.keys(records[0]), ...records.map((row) => Object.values(row))].map((row) => row.map(quote).join(",")).join("\r\n")
            const a = document.createElement("a")
            a.href = URL.createObjectURL(new Blob([content], { type: value === "json" ? "application/json" : "text/csv;charset=utf-8" }))
            a.download = "jobs." + value
            a.click()
            setTimeout(() => URL.revokeObjectURL(a.href), 0)
          } else {
            const action = field === "provider" ? "retry:" + value : key
            const values = field && field !== "provider" ? { [field]: value } : {}
            try {
              const result = await requestJobs(context, action, values, request.signal)
              return { status: "completed", message: result.message }
            } finally {
              await refresh()
            }
          }
          return { status: "completed" }
        }
      )
    }
  })
}

export default {
  // Skip server discovery when no dashboard owns a multi-Job selection.
  get source(): Provider["source"] {
    return hasJobSelection() ? "server" : "browser"
  },
  commands
} satisfies Provider
