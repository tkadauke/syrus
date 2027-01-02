import { useState, type FormEvent } from "react"
import { createRoot } from "react-dom/client"
import { ApiError, getJson, patchJson } from "@app/api/client"
import type { InsightScheduleConfigRecord } from "@app/api/repositories"
import { Button, Checkbox, Form, Modal } from "@app/components/ui"
import type { ActionInvocation, ActionResult } from "@app/pluginSdk"
import i18n from "@app/i18n"

const t = (key: string) => i18n.t("settings:repository_form.insight_scheduling_" + key)
const stale = () => i18n.t("agent_insights:commands.stale")
type Schedule = InsightScheduleConfigRecord & { schedule_revision: string }

export async function editSchedule(request: ActionInvocation, id: number): Promise<ActionResult> {
  const {
    signal,
    targets: [target],
    context
  } = request
  const path = `/api/v1/app/repositories/${id}/insight_schedule_config`
  const initial = await getJson<Schedule>(path, { signal })
  if (signal.aborted) return { status: "cancelled" }

  return new Promise((resolve) => {
    const root = createRoot(document.createElement("div"))
    const cancel = () => finish({ status: "cancelled" })
    function finish(result: ActionResult) {
      signal.removeEventListener("abort", cancel)
      root.unmount()
      resolve(result)
    }
    async function save(values: InsightScheduleConfigRecord) {
      await patchJson(path, {
        ...values,
        action_account: context.account,
        action_revision: target.revision,
        schedule_revision: initial.schedule_revision
      })
      if (!signal.aborted) finish({ status: "completed", message: t("saved"), invalidate: ["repositories"] })
    }
    signal.addEventListener("abort", cancel, { once: true })
    root.render(<ScheduleDialog repository={target.revision} initial={initial} cancel={cancel} save={save} />)
  })
}

function ScheduleDialog({
  repository,
  initial,
  cancel,
  save
}: {
  repository: string
  initial: Schedule
  cancel: () => void
  save: (values: InsightScheduleConfigRecord) => Promise<void>
}) {
  const [enabled, setEnabled] = useState(initial.enabled)
  const [minimum, setMinimum] = useState(String(initial.min_jobs_since_last_run))
  const [maximum, setMaximum] = useState(String(initial.max_jobs_since_last_run))
  const [pending, setPending] = useState(false)
  const [error, setError] = useState<string | null>(null)

  async function submit(event: FormEvent) {
    event.preventDefault()
    if (pending) return
    const min = enabled ? Number(minimum) : initial.min_jobs_since_last_run
    const max = enabled ? Number(maximum) : initial.max_jobs_since_last_run
    if (min >= max) {
      setError(t("min_max_error"))
      return
    }
    setPending(true)
    setError(null)
    try {
      await save({ enabled, min_jobs_since_last_run: min, max_jobs_since_last_run: max })
    } catch (err) {
      // handled-error-expected: the API reports request failures. Keep the draft open for retry.
      setPending(false)
      setError(err instanceof ApiError && [403, 404, 409].includes(err.status) ? stale() : t("save_error"))
    }
  }

  return (
    <Modal
      open
      labelledBy="insight-schedule-title"
      closeOnBackdropClick={false}
      closeOnEscape={!pending}
      onClose={cancel}
      className="max-h-[90dvh] w-full max-w-lg overflow-y-auto rounded-[var(--radius-panel)] bg-surface p-5 shadow-[var(--shadow-panel)]"
    >
      <form className="space-y-4 text-sm text-text-primary" onSubmit={submit}>
        <div>
          <h2 className="text-base font-semibold" id="insight-schedule-title">
            {i18n.t("agent_insights:commands.schedule")}
          </h2>
          <p className="break-all text-text-secondary">{repository}</p>
        </div>
        <p>{t("description")}</p>
        <fieldset disabled={pending} className="space-y-3">
          <Checkbox
            label={t("enable")}
            checked={enabled}
            onChange={(e) => {
              setEnabled(e.target.checked)
              setError(null)
            }}
          />
          {enabled && (
            <>
              <div className="grid gap-3 sm:grid-cols-2">
                <Form.Field>
                  <Form.Label>{t("min_jobs")}</Form.Label>
                  <Form.Input required type="number" min={1} value={minimum} onChange={(e) => setMinimum(e.target.value)} />
                </Form.Field>
                <Form.Field>
                  <Form.Label>{t("max_jobs")}</Form.Label>
                  <Form.Input required type="number" min={2} value={maximum} onChange={(e) => setMaximum(e.target.value)} />
                </Form.Field>
              </div>
              <p className="text-text-secondary">{t("thresholds_hint")}</p>
            </>
          )}
        </fieldset>
        {error && (
          <p className="text-danger-text" role="alert">
            {error}
          </p>
        )}
        <div className="flex justify-end gap-2">
          <Button type="button" variant="secondary" disabled={pending} onClick={cancel}>
            {i18n.t("agent_insights:cancel")}
          </Button>
          <Button type="submit" variant="primary" disabled={pending}>
            {t(pending ? "saving" : "save")}
          </Button>
        </div>
      </form>
    </Modal>
  )
}
