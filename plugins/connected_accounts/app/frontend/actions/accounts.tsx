import { postJson } from "@app/api/client"
import i18n from "@app/i18n"
import type { ActionCommand, ActionProvider, ActionTarget } from "@app/pluginSdk"

function AccountIcon({ className }: { className?: string }) {
  return (
    <svg aria-hidden="true" viewBox="0 0 24 24" fill="none" className={className} stroke="currentColor" strokeWidth="2">
      <circle cx="12" cy="8" r="4" />
      <path d="M4 21a8 8 0 0116 0" />
    </svg>
  )
}

function command(id: number, key: string): ActionCommand {
  const remove = key === "remove_account"
  return {
    key,
    inventory: [id],
    group: i18n.t("connected_accounts:operations.administration"),
    label: i18n.t("connected_accounts:operations." + key),
    aliases: [],
    icon: AccountIcon,
    target: remove ? "explicit" : "global",
    flow: "protected",
    eligible: (context) => context.plugins.includes("connected_accounts"),
    async handoff({ context, targets, signal }) {
      const { account, route, current, focus, selection } = context
      const body = { account, route, current, focus, selection, provider: "connected_accounts.accounts", command: key, query: targets[0]?.id ?? "" }
      const { rows } = await postJson<{ rows: (ActionTarget & { key?: string; disabled?: string })[] }>(
        "/api/v1/app/actions/" + (remove ? "lookup" : "discover"),
        body,
        signal
      )
      const active = remove
        ? rows.some((row) => row.type === targets[0].type && row.id === targets[0].id && row.revision === targets[0].revision)
        : rows.some((row) => row.key === key && !row.disabled)
      if (signal.aborted || !active) return { status: "cancelled" }
      const prefix = route.startsWith("/app-shell/") ? "/app-shell" : ""
      const query = new URLSearchParams({ operation: key })
      if (remove) {
        query.set("account", targets[0].id)
        query.set("revision", targets[0].revision)
      }
      window.location.assign(prefix + "/admin/connected_accounts?" + query)
      return { status: "handoff" }
    }
  }
}
export default {
  source: "server",
  commands: () => [command(643, "add_account"), command(644, "remove_account"), command(645, "edit_provider")]
} satisfies ActionProvider
