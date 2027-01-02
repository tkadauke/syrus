import { postJson } from "@app/api/client"
import i18n from "@app/i18n"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { actionAdapter, type ActionCommand, type ActionInvocation, type ActionProvider, type ActionResult } from "@app/pluginSdk"
import { base, preview, reviewPath, type CheckAction, type Preview } from "../api/checkActions"
import { monitorArtifactPath, type DisableBody, type SaveOutcome } from "../api/monitors"

function Pulse({ className }: { className?: string }) {
  return (
    <svg aria-hidden="true" className={className} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={2}>
      <path d="M2 12h5l3-8 4 16 3-8h5" />
    </svg>
  )
}

const t = (key: string) => i18n.t("monitors:actions." + key)
// A palette may already have collected a reason before review. Otherwise
// hand off to the owner form, which also supports a timed disable.
function formValues(key: string, input: unknown): DisableBody | undefined {
  if (input == null) return
  if (typeof input !== "object" || Array.isArray(input)) throw new TypeError(t("stale"))
  const values = input as Record<string, unknown>
  if (!Object.keys(values).length) return
  const disable = key === "disable_monitor" || key === "disable_step"
  if (!disable && key !== "acknowledge" && key !== "reject_version") throw new TypeError(t("stale"))
  if (Object.keys(values).some((field) => field !== "reason" && !(disable && field === "until"))) throw new TypeError(t("stale"))
  if (typeof values.reason !== "string" || (!values.reason.trim() && key !== "reject_version")) throw new TypeError(t("stale"))
  if (values.until == null) return { reason: values.reason }
  if (typeof values.until !== "string" || !Number.isFinite(Date.parse(values.until))) throw new TypeError(t("stale"))
  return { reason: values.reason, until: values.until }
}

const reasoned: Record<string, (p: Preview) => string> = {
  disable_monitor: (p) => p.monitor_id + "/disable",
  disable_step: (p) => p.monitor_id + "/steps/" + p.child + "/disable",
  acknowledge: (p) => p.monitor_id + "/failures/" + p.child + "/acknowledge"
}
const writes: Record<string, (p: Preview) => string> = {
  run_now: (p) => p.monitor_id + "/run_now",
  enable_monitor: (p) => p.monitor_id + "/enable",
  repeat_run: (p) => "runs/" + p.child + "/run_again",
  approve_version: (p) => p.monitor_id + "/versions/" + p.child + "/approve",
  reject_version: (p) => p.monitor_id + "/versions/" + p.child + "/reject",
  accept_investigation: (p) => p.monitor_id + "/failures/" + p.child + "/investigation/accept",
  reject_investigation: (p) => p.monitor_id + "/failures/" + p.child + "/investigation/reject"
}

function actionFor(key: string, request: ActionInvocation): CheckAction {
  const target = request.targets[0]
  return { key, account: request.context.account, target: target && { type: target.type, id: target.id, revision: target.revision } }
}

async function openReview(action: CheckAction, request: ActionInvocation) {
  const path = action.key === "new_monitor" ? "/monitors/new" : reviewPath(action)
  request.signal.throwIfAborted()
  window.location.assign(withRoutePrefix(path, routePrefix(request.context.route)))
  return { status: "handoff" as const }
}

async function execute(key: string, request: ActionInvocation, values?: DisableBody): Promise<ActionResult> {
  const action = actionFor(key, request)
  try {
    const p = await preview(action, request.signal)
    request.signal.throwIfAborted()
    if (key === "download_artifact") {
      if (!p.run_id || !p.child) throw new Error(t("stale"))
      const link = document.createElement("a")
      link.href = monitorArtifactPath(p.run_id, p.child)
      link.download = ""
      link.click()
      return { status: "handoff" }
    }
    const path = writes[key] ?? (values && reasoned[key])
    if (!path) return openReview(action, request)
    const result = await postJson<Partial<SaveOutcome>>(base + "/" + path(p), { ...values, monitor_action: action }, request.signal)
    const message = result.held_for_approval ? i18n.t("monitors:held_body") : key === "acknowledge" ? i18n.t("monitors:failure_acknowledged") : t(key + "_done")
    return { status: "completed", invalidate: key === "acknowledge" ? ["monitors", "bootstrap"] : ["monitors"], message }
  } catch (error) {
    // handled-error-expected: the API client reports request failures. Surface refusals to the operator and retire this preparation.
    if (request.signal.aborted) return { status: "cancelled" }
    return { status: "cancelled", message: error instanceof Error ? error.message : t("stale"), invalidate: ["monitors"] }
  }
}

export default {
  source: "server",
  commands(context) {
    const monitor = context.current?.type === "monitor" ? "current" : "explicit"
    const run = context.focus?.type === "monitor_run" ? "focus" : "explicit"
    const alert = context.focus?.type === "monitor_alert" ? "focus" : "explicit"
    function command(id: number, key: string, target: ActionCommand["target"] = monitor, flow: ActionCommand["flow"] = "form"): ActionCommand {
      const group = id >= 330 ? "alert" : "monitor"
      const row = {
        key,
        inventory: [id],
        label: t(key),
        group: t(group),
        target,
        icon: Pulse,
        aliases: [t("monitors"), ...(group === "alert" ? [t("failure")] : [])],
        eligible: () => true
      }
      if (flow === "protected")
        return {
          ...row,
          flow,
          async handoff(request) {
            const result = await execute(key, request)
            return result.status === "handoff" ? { status: "handoff" } : { status: "cancelled", message: result.message }
          }
        }
      return {
        ...row,
        flow,
        prepare: actionAdapter(
          (input) => formValues(key, input),
          (request, values) => execute(key, request, values)
        )
      }
    }
    return [
      command(310, "new_monitor", "global"),
      command(311, "edit_monitor"),
      command(312, "dry_run"),
      command(313, "run_now", monitor, "confirmation"),
      command(314, "disable_monitor", monitor, "form-confirmation"),
      command(315, "enable_monitor", monitor, "confirmation"),
      command(316, "disable_step", "explicit", "form-confirmation"),
      command(317, "enable_step", "explicit", "form-confirmation"),
      command(318, "repeat_run", run, "confirmation"),
      command(319, "download_artifact", "explicit", "picker"),
      command(320, "compare_versions", monitor, "picker"),
      command(321, "approve_version", "explicit", "confirmation"),
      command(322, "reject_version", "explicit", "confirmation"),
      command(323, "deploy", monitor, "protected"),
      command(324, "new_module"),
      command(325, "edit_module", "explicit", "picker"),
      command(326, "new_target"),
      command(327, "edit_target"),
      command(328, "new_template"),
      command(329, "edit_template"),
      command(330, "acknowledge", alert, "form"),
      command(331, "investigate", alert, "picker"),
      command(332, "accept_investigation", alert, "confirmation"),
      command(333, "reject_investigation", alert, "confirmation")
    ]
  }
} satisfies ActionProvider
