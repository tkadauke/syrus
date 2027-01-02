import type { ActionCommand, ActionInvocation, ActionProvider, ActionTarget } from "@app/pluginSdk"
import { deleteJson, patchJson, postJson } from "@app/api/client"
import { GearIcon } from "@app/components/GearIcon"
import { routePrefix } from "@app/lib/routing"
import i18n from "i18next"

const t = (key: string) => i18n.t("connected_accounts:actions." + key)
const cancel = () => ({ status: "cancelled" as const, message: t("unavailable") })

function command(current: boolean, n: number, key: string, flow: "protected" | "picker" | "confirmation" | "form"): ActionCommand {
  const row = {
    key,
    inventory: [n],
    group: t("group"),
    label: t(key),
    aliases: [],
    icon: GearIcon,
    target: current ? ("current" as const) : ("explicit" as const),
    eligible: () => true
  }
  const available = async ({ context, targets: [target], signal }: ActionInvocation) => {
    const { account, route } = context
    const { rows } = await postJson<{ rows: ActionTarget[] }>(
      "/api/v1/app/actions/lookup",
      {
        account,
        route,
        current: context.current,
        selection: [],
        provider: "connected_accounts.connections",
        command: key,
        query: "@" + target.id
      },
      signal
    )
    return !signal.aborted && rows.some((r) => r.id === target.id && r.type === target.type && r.revision === target.revision)
  }
  const run = async (request: ActionInvocation) => {
    try {
      if (!(await available(request))) return cancel()
      const {
        context: { route },
        targets: [target]
      } = request
      const params = new URLSearchParams({ action: key, target: target.id })
      if (key === "edit" || key === "rotatePersonal") {
        params.set("action_account", String(request.context.account))
        params.set("action_revision", target.revision)
      }
      window.location.assign(routePrefix(route) + "/settings/connected_accounts?" + params)
      return { status: "handoff" as const }
    } catch {
      // handled-error-expected: show a safe failure without forwarding credential or provider diagnostics.
      return cancel()
    }
  }
  if (flow === "protected") return { ...row, flow, handoff: run }
  return {
    ...row,
    flow,
    prepare: (request) => async () => {
      if (key === "edit") return run(request)
      const {
        context,
        targets: [target]
      } = request
      try {
        if (!(await available(request))) return cancel()
        if (key === "disconnect") {
          const params = new URLSearchParams({ action_account: String(context.account), action_revision: target.revision })
          await deleteJson("/api/v1/app/connected_accounts/accounts/" + encodeURIComponent(target.id) + "?" + params)
        } else {
          await patchJson("/api/v1/app/connected_accounts/memory_store", { action_account: context.account, memory_store: { provider: target.id } })
        }
        return { status: "completed", invalidate: ["connected_accounts"] }
      } catch {
        // handled-error-expected: show a safe failure without forwarding credential or provider diagnostics.
        return cancel()
      }
    }
  }
}

export default {
  source: "server",
  commands: ({ current }) => [
    command(false, 504, "connect", "protected"),
    command(false, 505, "memory", "picker"),
    command(current?.type === "connection", 506, "edit", "form"),
    command(current?.type === "connection", 507, "disconnect", "confirmation"),
    command(false, 508, "createPersonal", "protected"),
    command(current?.type === "connection", 509, "rotatePersonal", "protected")
  ]
} satisfies ActionProvider
