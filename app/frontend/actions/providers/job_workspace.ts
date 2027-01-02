import i18n from "../../i18n"
import { ColumnsIcon } from "../../components/ColumnsIcon"
import { SendIcon } from "../../components/SendIcon"
import { hasJobOwner, inventory, jobOwner, runOperation } from "../../routes/jobDetail/jobActions"
import { adapter, type Command, type Provider } from "../types"

function inputText(input: unknown) {
  if (typeof input !== "string" || !input.trim()) throw new TypeError(i18n.t("jobs:workspaceActions.required"))
  return input.trim()
}

export default {
  // The shared client consults source before calling commands. With no mounted
  // owner this provider has no commands and needs no discovery request.
  get source(): Provider["source"] {
    return hasJobOwner() ? "server" : "browser"
  },
  commands(context) {
    const owner = jobOwner(context)
    if (!owner) return []
    const { group, operations } = owner
    const t = i18n.getFixedT(null, "jobs", "workspaceActions")
    const commands: Command[] = []
    for (const [key, [id, flow]] of Object.entries(inventory[group])) {
      const operation = operations[key]
      if (!operation || operation.choices) continue
      const presentation = {
        key,
        inventory: [id],
        group: t(group),
        label: t(key),
        aliases: [],
        target: operation.explicit ? ("explicit" as const) : ("focus" as const),
        icon: group === "source" || group === "diff" ? ColumnsIcon : SendIcon,
        eligible: () => (jobOwner(context)?.operations[key] ? operation.disabled || true : false)
      }
      if (flow === "protected") {
        commands.push({
          ...presentation,
          flow,
          handoff: async (request) => {
            request.signal.throwIfAborted()
            return { status: (await operation.run("", request)) === false ? "cancelled" : "handoff" }
          }
        })
      } else {
        const parse =
          flow === "direct" || flow === "confirmation"
            ? () => ""
            : flow === "form-confirmation" && key === "submitReview"
              ? (value: unknown) => (value == null ? "" : inputText(value))
              : inputText
        commands.push({ ...presentation, flow, prepare: adapter(parse, (request, value) => runOperation(operation, value, request)) })
      }
    }
    return commands
  }
} satisfies Provider
