import type { ActionProvider } from "@app/pluginSdk"
import { GearIcon } from "@app/components/GearIcon"
import i18n from "@app/i18n"
import { ApiError, postJson } from "@app/api/client"

export default {
  source: "server",
  commands: () => [
    {
      key: "reset_permission_factory",
      inventory: [697],
      group: i18n.t("syrus_dev:recovery_group"),
      label: i18n.t("syrus_dev:reset_permission_factory"),
      aliases: [i18n.t("admin:title")],
      icon: GearIcon,
      target: "global",
      flow: "protected",
      eligible: () => true,
      async handoff({ context, signal }) {
        const { account, route, selection } = context
        try {
          const { rows } = await postJson<{ rows: { key: string; disabled: string | null }[] }>(
            "/api/v1/app/actions/discover",
            { provider: "syrus_dev.recovery", account, route, selection },
            signal
          )
          if (signal.aborted || !rows.some((row) => row.key === "reset_permission_factory" && !row.disabled)) return { status: "cancelled" }
          window.location.assign("/admin/permission_model")
          return { status: "handoff" }
        } catch (error) {
          if (signal.aborted || (error instanceof ApiError && [403, 404, 409].includes(error.status))) return { status: "cancelled" }
          throw error
        }
      }
    }
  ]
} satisfies ActionProvider
