import i18n from "i18next"
import type { ActionProvider } from "@app/pluginSdk"

export default {
  source: "server",
  commands({ current }) {
    const t = i18n.getFixedT(null, "admin_mysql")
    return [
      {
        key: "terminate",
        inventory: [601],
        label: t("actions.terminate"),
        group: t("actions.group"),
        aliases: ["MySQL", t("kill_query")],
        target: current?.type === "mysql_thread" ? "current" : "explicit",
        flow: "protected",
        icon: ({ className }) => (
          <svg className={className} viewBox="0 0 24 24" fill="none" stroke="currentColor">
            <circle cx="12" cy="12" r="9" />
            <path d="M8 8l8 8m0-8-8 8" />
          </svg>
        ),
        eligible: () => true,
        async handoff({ targets: [target] }) {
          if (target.type !== "mysql_thread") return { status: "cancelled" }
          window.location.assign("/admin/mysql#" + new URLSearchParams({ terminate: target.id, revision: target.revision }))
          return { status: "handoff" }
        }
      }
    ]
  }
} satisfies ActionProvider
