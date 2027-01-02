import i18n from "@app/i18n"
import { ApiError, deleteJson, postJson } from "@app/api/client"
import { actionAdapter, type ActionCommand, type ActionInvocation, type ActionProvider, type ActionResult } from "@app/pluginSdk"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { PinIcon as Icon } from "@app/components/PinIcon"

const t = (key: string) => i18n.t("agent_memory:commands." + key)

async function available({ context, targets, signal }: ActionInvocation, key: string) {
  const { account, route } = context
  try {
    const response = await postJson<{ rows: { key: string; disabled: string | null }[]; failed: boolean }>(
      "/api/v1/app/actions/discover",
      { account, route, provider: "agent_memory.memories", current: targets[0], selection: [] },
      signal
    )
    return !signal.aborted && !response.failed && response.rows.some((row) => row.key === key && !row.disabled)
  } catch (error) {
    if (signal.aborted || (error instanceof ApiError && [403, 404, 409].includes(error.status))) return false
    throw error
  }
}

function open(request: ActionInvocation, path: string) {
  window.location.assign(withRoutePrefix(path, routePrefix(request.context.route)))
  return { status: "handoff" } as const
}

type Run = (request: ActionInvocation, input: unknown) => ActionResult | Promise<ActionResult>

function command(id: number, key: string, target: ActionCommand["target"], flow: "form" | "confirmation", run: Run): ActionCommand {
  return {
    key,
    inventory: [id],
    label: t(key),
    group: t(id === 707 ? "searchGroup" : "group"),
    aliases: [],
    icon: Icon,
    target,
    flow,
    eligible: () => true,
    prepare: actionAdapter(
      (input) => input,
      async (request, input) => {
        if (!(await available(request, key))) return { status: "cancelled", message: t("stale") }
        return run(request, input)
      }
    )
  }
}

function change(key: "delete" | "publish" | "unpublish"): Run {
  return async ({ context, targets: [record] }) => {
    const query = new URLSearchParams({ action_account: String(context.account), action_revision: record.revision })
    const path = "/api/v1/app/memories/" + record.id + (key === "delete" ? "" : "/publish") + "?" + query
    const result = key === "publish" ? await postJson<{ message: string }>(path) : await deleteJson<{ message: string }>(path)
    return { status: "completed", message: result.message, invalidate: ["memories"] }
  }
}

export default {
  source: "server",
  commands({ current }) {
    const target = current?.type === "memory" ? "current" : "explicit"
    return [
      command(389, "new", "global", "form", (r) => open(r, "/memories?compose=new")),
      command(390, "edit", target, "form", (r) => {
        const { id, revision } = r.targets[0]
        return open(r, "/memories?" + new URLSearchParams({ compose: id, revision }))
      }),
      command(391, "delete", target, "confirmation", change("delete")),
      command(392, "publish", target, "confirmation", change("publish")),
      command(393, "unpublish", target, "confirmation", change("unpublish")),
      command(394, "preview", "global", "form", (r) => open(r, "/memories?tab=backup#backup-file")),
      command(395, "backup", "global", "confirmation", () => {
        window.location.assign("/api/v1/app/memories/backup")
        return { status: "handoff" }
      }),
      command(707, "search", "global", "form", (r, input) => {
        const search = typeof input === "string" ? input.trim() : ""
        return open(r, "/memories?" + new URLSearchParams({ search }))
      })
    ]
  }
} satisfies ActionProvider
