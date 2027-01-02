import { bindingsFor, mounted } from "../accessOwners"
import { postJson } from "../../api/client"
import { GearIcon } from "../../components/GearIcon"
import i18n from "../../i18n"
import type { Command, Context, Flow, Invocation, Provider, Target } from "../types"

const inventory: [number, string, Flow][] = [
  [444, "approveOnce", "confirmation"],
  [445, "deny", "confirmation"],
  [446, "similar", "protected"],
  [447, "review", "protected"],
  [448, "dismiss", "direct"],
  [449, "draft", "form"],
  [450, "previewRule", "form"],
  [451, "applyRule", "protected"],
  [452, "newRule", "protected"],
  [453, "editRule", "protected"],
  [454, "revokeRule", "protected"],
  [455, "previewProfile", "form"],
  [456, "applyProfile", "protected"],
  [457, "startingProfile", "protected"],
  [458, "preset", "protected"],
  [459, "previewBulk", "form"],
  [460, "applyBulk", "protected"],
  [461, "preferences", "form"],
  [462, "delegate", "protected"],
  [463, "revokeDelegation", "protected"],
  [464, "explain", "form"],
  [465, "addRouting", "form"],
  [466, "editRouting", "form"],
  [467, "deleteRouting", "confirmation"],
  [468, "reorder", "form"],
  [469, "addAccount", "protected"],
  [470, "editAccount", "protected"],
  [471, "removeAccount", "protected"],
  [472, "testAccount", "direct"]
]

function same(a?: Target, b?: Target) {
  return a?.type === b?.type && a?.id === b?.id && a?.revision === b?.revision
}

async function fresh({ context, targets, signal }: Invocation, key: string, targeted: boolean) {
  const { account, current, focus, route, selection } = context
  const body = { account, current, focus, route, selection, provider: "core.access" }
  if (targeted) {
    const [target] = targets
    const reply = await postJson<{ rows: Target[]; failed: boolean }>("/api/v1/app/actions/lookup", { ...body, command: key, query: "#" + target.id }, signal)
    return !reply.failed && reply.rows.some((row) => same(row, target))
  }
  const reply = await postJson<{ rows: { key: string; disabled?: string }[]; failed: boolean }>("/api/v1/app/actions/discover", body, signal)
  return !reply.failed && reply.rows.some((row) => row.key === key && !row.disabled)
}

function commands(context: Context): Command[] {
  const bindings = bindingsFor(context)
  return inventory.flatMap<Command>(([id, key, flow]) => {
    const options = bindings.filter((binding) => binding.key === key && (!binding.target || binding.target.revision))
    if (!options.length) return []
    const type = options[0].target?.type
    const current = type && context.current?.type === type
    if (current && !options.some((option) => same(option.target, context.current))) return []
    const applicable = current ? options.filter((option) => same(option.target, context.current)) : options
    const target = key === "review" ? "selection" : current ? "current" : type ? "explicit" : "global"
    const group = id < 452 ? "permission" : id < 464 ? "rules" : "routing"
    const t = (name: string) => i18n.t("settings:access_actions." + name)
    const shared = {
      key,
      inventory: [id],
      group: t(group),
      label: t(key),
      icon: GearIcon,
      aliases: [],
      target,
      eligible: () => (applicable.every((option) => option.blocked) ? applicable[0].blocked! : true)
    } as const
    async function run(request: Invocation) {
      if (!(await fresh(request, key, !!type)) || request.signal.aborted) return { status: "cancelled", message: t("changed") } as const
      const owners = bindingsFor(request.context).filter((option) => option.key === key)
      const selected = type ? request.targets[0] : undefined
      const matches = owners.filter((option) => same(option.target, selected))
      if (target === "explicit" && selected?.type === "permission_request" && !owners.some((option) => option.target?.id === selected.id)) {
        if (!Number.isSafeInteger(Number(selected.id)) || String(Number(selected.id)) !== selected.id)
          return { status: "cancelled", message: t("changed") } as const
        const open = owners.find((option) => !option.blocked && option.openRequest)?.openRequest
        if (await open?.(selected, request.context.account, request.signal)) return { status: "handoff" } as const
      }
      if (matches.length !== 1 || matches[0].blocked) {
        return { status: "cancelled", message: t("changed") } as const
      }
      await matches[0].run(request.context.account)
      return { status: "handoff" } as const
    }
    if (flow === "protected") return [{ ...shared, flow, handoff: run }]
    return [
      {
        ...shared,
        flow,
        prepare: (request) => async () => {
          const result = await run(request)
          if (result.status === "cancelled" || flow === "form") return result
          return { status: "completed" }
        }
      }
    ]
  })
}

export default {
  // No screen owns a command until it mounts. Avoid an unrelated server
  // discovery request on every keystroke elsewhere in the application.
  get source() {
    return mounted() ? ("server" as const) : ("browser" as const)
  },
  commands
} satisfies Provider
