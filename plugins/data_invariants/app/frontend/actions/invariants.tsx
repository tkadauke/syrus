import { postJson } from "@app/api/client"
import i18n from "@app/i18n"
import { actionAdapter, type ActionCommand, type ActionInvocation, type ActionProvider } from "@app/pluginSdk"
import { DatabaseIcon } from "@app/routes/appChromeV2/icons"

const root = "/data_invariants"
const inventory = [
  [415, "create_target", "global", "form"],
  [416, "update_target", "target", "form"],
  [417, "create_rule", "target", "form"],
  [418, "preview", "target", "form"],
  [419, "test", "rule", "form"],
  [420, "publish", "rule", "confirmation"],
  [421, "activate", "rule", "confirmation"],
  [422, "disable", "rule", "confirmation"],
  [423, "run", "rule", "confirmation"],
  [424, "cancel_check", "check", "confirmation"],
  [425, "recheck", "violation", "confirmation"],
  [426, "disposition", "violation", "form"],
  [427, "file_job", "violation", "form"],
  [428, "job_policy", "rule", "protected"],
  [429, "schedule", "rule", "form"]
] as const

const mutations: Partial<Record<string, string>> = { disable: "disable", run: "checks", cancel_check: "cancel", recheck: "recheck" }

export default {
  source: "server",
  commands(context) {
    const t = i18n.getFixedT(null, "data_invariants")
    return inventory.map(([id, key, kind, flow]): ActionCommand => {
      const type = "invariant_" + kind
      const target = kind === "global" ? "global" : context.current?.type === type ? "current" : "explicit"
      const base = {
        key,
        inventory: [id],
        group: t("commands.group"),
        label: t("commands." + key),
        aliases: [t("title")],
        icon: DatabaseIcon,
        target,
        eligible: () => true
      } as const

      function destination({ context, targets, signal }: ActionInvocation) {
        signal.throwIfAborted()
        const item = targets[0]
        const params = new URLSearchParams({ intent: key, actor: String(context.account) })
        if (kind === "global") return { path: root + "/targets", params }
        if (targets.length !== 1 || item.type !== type || !/^[1-9]\d*$/.test(item.id)) throw new Error(t("error"))
        params.set("revision", item.revision)
        return { path: root + "/" + kind + "s/" + item.id, params }
      }

      // SQL, connection selection, review and cursor decisions stay in the
      // owner form. Opening a form never submits it.
      async function handoff(request: ActionInvocation) {
        const { path, params } = destination(request)
        const prefix = request.context.route.startsWith("/app-shell/") ? "/app-shell" : ""
        window.location.assign(prefix + path + "?" + params)
        return { status: "handoff" } as const
      }

      if (flow === "protected") return { ...base, flow, handoff }
      return {
        ...base,
        flow,
        prepare: actionAdapter(
          () => null,
          async (request) => {
            const operation = mutations[key]
            if (!operation) {
              const { openForm } = await import("../routes/ActionForm")
              const { path, params } = destination(request)
              return openForm(path + "?" + params, base.label, request.signal)
            }
            const { path, params } = destination(request)
            const result = await postJson<{ state?: string; status?: string }>("/api/v1/app" + path + "/" + operation + "?" + params, {}, request.signal)
            const expected = { disable: "disabled", run: "queued", cancel_check: "cancelling", recheck: "queued" }
            if (result.status || result.state !== expected[key as keyof typeof expected]) throw new Error(t("error"))
            return { status: "completed", message: t(result.state), invalidate: [root] }
          }
        )
      }
    })
  }
} satisfies ActionProvider
