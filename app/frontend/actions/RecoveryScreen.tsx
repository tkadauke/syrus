import { reportHandledError } from "../lib/handledErrorReporting"
import { useState, type FormEvent } from "react"
import { createRoot } from "react-dom/client"
import { postJson } from "../api/client"
import { Modal } from "../components/Modal"
import { Button, Input, Select } from "../components/ui"
import { useT } from "../hooks/useT"
import type { Invocation } from "./types"

type Outcome = { status: "cancelled" | "handoff" }
type Preview = { token: string; details: Record<string, unknown> }
type Review = Preview & { fields: Record<string, FormDataEntryValue> }
type Props = { request: Invocation; command: string; names: string[]; finish: (chat?: number) => void }
const choices: Record<string, string[]> = {
  mode: ["auto", "mark_implemented_from_ready_pr", "mark_failed", "mark_queued"],
  repair_status: ["false_positive", "inconclusive", "transient"],
  event: [
    "retry_after_failure",
    "queue_reopened_retry",
    "mark_implemented",
    "mark_failed",
    "mark_no_change_needed",
    "force_fail",
    "approve",
    "unapprove",
    "start_landing",
    "defer_landing",
    "fail_landing",
    "close",
    "reopen"
  ]
}

// Show the reviewed identities and revisions. Internal payload flags and
// duplicate representations of train membership stay with the handler.
const reviewKeys = new Set([
  "job_id",
  "state",
  "branch",
  "pr_number",
  "train_id",
  "heads",
  "eject",
  "head_sha",
  "observed_blocker",
  "pr_checks_state",
  "mergeability_head_sha",
  "target_state",
  "operation",
  "user_id",
  "provider",
  "queue_name",
  "workflow_id",
  "workflow_ids",
  "run_ids",
  "run_id",
  "job_ids",
  "auto_retry_attempt_ids",
  "remote_sha",
  "workflow_local_sha",
  "base_sha",
  "observed_head_sha",
  "checkpoint_id",
  "work_unit_id",
  "lock_ids",
  "evidence_id",
  "default_branch",
  "classification"
])

function reviewLines(details: object): [string, string][] {
  return Object.entries(details).flatMap(([key, value]): [string, string][] => {
    if (value == null) return []
    if (key === "heads") return Object.entries(value).map(([id, sha]) => ["heads", "JOB-" + id + " · " + sha])
    if (typeof value === "object" && !Array.isArray(value)) return reviewLines(value)
    if (!reviewKeys.has(key)) return []
    return [[key, Array.isArray(value) ? value.join(", ") || "—" : String(value)]]
  })
}

export function openRecovery(request: Invocation, command: string, names: string[]) {
  return new Promise<Outcome>((resolve) => {
    const root = createRoot(document.createElement("div"))
    function cancel() {
      finish()
    }
    function finish(chat?: number) {
      request.signal.removeEventListener("abort", cancel)
      root.unmount()
      resolve({ status: chat ? "handoff" : "cancelled" })
      if (chat) window.location.assign("/chats/" + chat)
    }
    if (request.signal.aborted) return cancel()
    request.signal.addEventListener("abort", cancel, { once: true })
    root.render(<RecoveryScreen {...{ request, command, names, finish }} />)
  })
}

function RecoveryScreen({ request, command, names, finish }: Props) {
  const { t } = useT("admin")
  const text = (key: string) => t("recovery." + key)
  const [review, setReview] = useState<Review>()
  const [error, setError] = useState("")
  const [busy, setBusy] = useState(false)
  const target = request.targets[0]
  const reset = command === "reset_workspace"
  const [workTarget, setWorkTarget] = useState("run_id")
  const reenqueue = command === "reenqueue_work"
  const title = text(command)
  const lines = review
    ? reviewLines(review.details).filter(([key, value]) => {
        if (key === "operation" && value === command) return false
        return key !== "job_ids" || target?.type !== "job" || value !== target.id
      })
    : []
  const cancel = () => {
    if (!busy) finish()
  }

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (busy) return
    const fields = review?.fields ?? Object.fromEntries(new FormData(event.currentTarget))
    const body = { fields, target, command, account: request.context.account }
    setBusy(true)
    setError("")
    try {
      if (review) {
        const result = await postJson<{ chat_id: number }>("/api/v1/app/admin/recovery/submit", { ...body, token: review.token }, request.signal)
        if (!request.signal.aborted) finish(result.chat_id)
      } else {
        const preview = await postJson<Preview>("/api/v1/app/admin/recovery/preview", body, request.signal)
        setReview({ ...preview, fields })
      }
    } catch (failure) {
      if (request.signal.aborted) return
      reportHandledError(failure, { surface: "actions", operation: command, stage: "provider", recoverability: "retryable" })
      setError(failure instanceof Error ? failure.message : text("unavailable"))
      setReview(undefined)
    } finally {
      setBusy(false)
    }
  }

  return (
    <Modal
      open
      onClose={cancel}
      label={title}
      className="max-h-[90dvh] w-full max-w-xl overflow-y-auto rounded-[var(--radius-panel)] bg-surface p-5 shadow-[var(--shadow-panel)]"
    >
      <form onSubmit={submit} className="space-y-4 text-sm text-text-primary">
        <h2 className="text-lg font-semibold">{title}</h2>
        {target && (
          <p className="wrap-anywhere">
            {target.type.toUpperCase()}-{target.id}
          </p>
        )}
        <p>{text(reset ? "discard" : command === "emergency_land" ? "emergency" : "instructions")}</p>
        {command === "replace_pr_branch_with_workflow_output" && <p className="text-danger">{text("replace")}</p>}
        {command === "cancel_stale_work" && <p className="text-danger">{text("cancel_work")}</p>}
        <fieldset className="space-y-3" disabled={busy || !!review}>
          {reenqueue && (
            <label className="block space-y-1">
              <span>{text("work_target")}</span>
              <Select value={workTarget} onChange={(event) => setWorkTarget(event.target.value)}>
                <option value="run_id">{text("run_id")}</option>
                <option value="workflow_id">{text("waiting_workflow")}</option>
              </Select>
            </label>
          )}
          {[...(reenqueue ? [workTarget] : names), "reason"].map((name) => (
            <label key={name} className="block space-y-1">
              <span>
                {text(reenqueue && name === "workflow_id" ? "waiting_workflow" : name)}{" "}
                {name === "confirmation" && (reset ? "RESET WORKSPACE" : "REPLACE PR BRANCH")}
              </span>
              {choices[name] ? (
                <Select name={name} required defaultValue="">
                  <option value="" disabled>
                    {text("select")}
                  </option>
                  {choices[name].map((value) => (
                    <option key={value} value={value}>
                      {text(value)}
                    </option>
                  ))}
                </Select>
              ) : (
                <Input
                  name={name}
                  required
                  maxLength={2000}
                  pattern={name.endsWith("_id") ? "[1-9][0-9]*" : name === "head_sha" ? "[0-9a-f]{40}" : undefined}
                />
              )}
            </label>
          ))}
        </fieldset>
        {lines.length > 0 && (
          <dl className="space-y-2 rounded-[var(--radius-control)] bg-surface-raised p-3">
            {lines.map(([key, value], index) => (
              <div key={key + index} className="grid min-w-0 grid-cols-[minmax(0,2fr)_minmax(0,3fr)] gap-2">
                <dt className="wrap-anywhere text-text-secondary">{text(key === "workflow_id" && reenqueue ? "waiting_workflow" : key)}</dt>
                <dd className="whitespace-pre-wrap wrap-anywhere font-mono">{value}</dd>
              </div>
            ))}
          </dl>
        )}
        {error && (
          <p role="alert" className="wrap-anywhere text-danger">
            {error}
          </p>
        )}
        <div className="sticky -bottom-5 flex flex-wrap justify-end gap-2 border-t border-border bg-surface py-3">
          <Button type="button" variant="secondary" disabled={busy} onClick={cancel}>
            {text("cancel")}
          </Button>
          {review && (
            <Button type="button" variant="secondary" disabled={busy} onClick={() => setReview(undefined)}>
              {text("edit")}
            </Button>
          )}
          <Button type="submit" variant={review ? "danger" : "primary"} disabled={busy}>
            {text(review ? (reset ? "reset" : "continue") : "preview")}
          </Button>
        </div>
      </form>
    </Modal>
  )
}
