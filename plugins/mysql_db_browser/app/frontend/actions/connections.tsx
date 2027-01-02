import i18n from "i18next"
import { actionAdapter, type ActionCommand, type ActionInvocation, type ActionProvider } from "@app/pluginSdk"
import { ApiError } from "@app/api/client"
import { testMysqlConnection } from "../api/mysqlConnections"

function icon({ className }: { className?: string }) {
  return (
    <svg viewBox="0 0 24 24" className={className} fill="none" stroke="currentColor">
      <ellipse cx="12" cy="5" rx="8" ry="3" />
      <path d="M4 5v14a8 3 0 0 0 16 0V5M4 12a8 3 0 0 0 16 0" />
    </svg>
  )
}

export default {
  source: "server",
  commands({ current, focus }) {
    const t = i18n.getFixedT(null, "mysql_db_browser")
    const browsing = current?.type === "mysql" || current?.type === "postgresql"
    const base = { group: t("actions.group"), icon, aliases: ["MySQL", "PostgreSQL"], eligible: () => focus?.type !== "connection_form" }
    const target = browsing ? "current" : "explicit"
    const open =
      (key: string) =>
      async ({ targets: [row] }: ActionInvocation) => {
        const params = new URLSearchParams({ action: key })
        if (row) {
          params.set("id", row.id)
          params.set("engine", row.type)
          params.set("revision", row.revision)
        }
        window.location.assign((browsing ? window.location.pathname + window.location.search : "/db_browser") + "#" + params)
        return { status: "handoff" as const }
      }
    const commands: ActionCommand[] = Object.entries({ create: 593, edit: 594, remove: 595, execute: 600 }).map(([key, inventory]) => ({
      ...base,
      key,
      inventory: [inventory],
      label: t("actions." + key),
      flow: "protected",
      target: key === "create" ? "global" : target,
      handoff: open(key)
    }))
    commands.push({
      ...base,
      key: "test",
      inventory: [596],
      label: t("actions.test"),
      flow: "direct",
      target,
      prepare: actionAdapter(
        () => null,
        async ({ targets: [row], context }) => {
          const id = Number(row.id)
          if (!Number.isSafeInteger(id) || String(id) !== row.id || (row.type !== "mysql" && row.type !== "postgresql"))
            return { status: "cancelled", message: t("actions.stale") }
          try {
            const result = await testMysqlConnection({ id, engine: row.type }, undefined, { account: context.account, revision: row.revision })
            return { status: "completed", message: result.success ? t("test_success") : t("test_failure", { error: result.error ?? t("test_error_fallback") }) }
          } catch (error) {
            // handled-error-expected: the API reports request failures, including access changes during selection.
            return { status: "cancelled", message: t(error instanceof ApiError && error.status === 409 ? "actions.stale" : "test_error_fallback") }
          }
        }
      )
    })
    for (const [index, key] of ["choose_database", "choose_table", "build"].entries()) {
      commands.push({
        ...base,
        key,
        inventory: [597 + index],
        label: t("actions." + key),
        flow: "picker",
        target,
        prepare: actionAdapter(() => null, open(key))
      })
    }
    return commands
  }
} satisfies ActionProvider
