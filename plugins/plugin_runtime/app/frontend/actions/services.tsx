import { ApiError } from "@app/api/client"
import i18n from "i18next"
import { actionAdapter, type ActionCommand, type ActionProvider } from "@app/pluginSdk"
import { fetchPluginServices, runPluginServiceAction } from "../api/pluginServices"

function icon({ className }: { className?: string }) {
  return (
    <svg className={className} viewBox="0 0 24 24" stroke="currentColor" fill="none">
      <rect x="3" y="3" width="18" height="7" rx="2" />
      <rect x="3" y="14" width="18" height="7" rx="2" />
      <path d="M6 6.5h3m-3 11h3" />
    </svg>
  )
}

export default {
  source: "server",
  commands({ current }) {
    const t = i18n.getFixedT(null, "plugin_runtime")
    const base = { group: t("actions.group"), aliases: [t("heading")], icon, eligible: () => true }
    const target = current?.type === "service" ? "current" : "explicit"
    const commands: ActionCommand[] = (["start", "stop", "restart"] as const).map((key, index) => ({
      ...base,
      key,
      inventory: [602 + index],
      label: t("actions." + key),
      target,
      flow: "confirmation",
      prepare: actionAdapter(
        () => null,
        async ({ targets: [service], context }) => {
          try {
            await runPluginServiceAction(service.id, key, { account: context.account, revision: service.revision })
            return { status: "completed", invalidate: ["admin", "plugin_services"] }
          } catch (error) {
            // handled-error-expected: the API reports request failures. A conflict retires the confirmed target.
            return { status: "cancelled", message: t(error instanceof ApiError && error.status === 409 ? "actions.stale" : "action_failed") }
          }
        }
      )
    }))
    commands.push(
      {
        ...base,
        key: "logs",
        inventory: [605],
        label: t("actions.logs"),
        target,
        flow: "direct",
        prepare: actionAdapter(
          () => null,
          async ({ targets: [service], signal }) => {
            const payload = await fetchPluginServices().catch(() => {
              // handled-error-expected: the API reports request failures. Withdraw the stale logs target.
              return null
            })
            if (
              signal.aborted ||
              !payload ||
              payload.manager_error ||
              !payload.services.some((row) => row.service === service.id && row.action_revision === service.revision && row.actions.includes("logs"))
            )
              return { status: "cancelled", message: t("actions.stale") }
            window.location.assign("/admin/plugin_services#" + new URLSearchParams({ logs: service.id, revision: service.revision }))
            return { status: "handoff" }
          }
        )
      },
      {
        ...base,
        key: "remove",
        inventory: [606],
        label: t("actions.remove"),
        target: "explicit",
        flow: "protected",
        async handoff({ targets: [volume], context }) {
          window.location.assign(
            "/admin/plugin_services#" + new URLSearchParams({ remove: volume.id, revision: volume.revision, account: String(context.account) })
          )
          return { status: "handoff" }
        }
      }
    )
    return commands
  }
} satisfies ActionProvider
