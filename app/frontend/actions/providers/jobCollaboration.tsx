import i18n from "../../i18n"
import { PinIcon } from "../../components/PinIcon"
import { type Command, type Flow, type Provider } from "../types"
import { perform, type JobKey } from "../../routes/jobDetail/actions/workflow"

const catalog: readonly [number, JobKey, Flow][] = [
  [121, "discussion", "form"],
  [122, "feedback", "form"],
  [123, "answer", "form"],
  [124, "identifier", "direct"],
  [125, "link", "direct"],
  [126, "failure", "form"],
  [127, "pin", "direct"],
  [128, "unpin", "direct"],
  [129, "priority", "picker"],
  [130, "provider", "picker"],
  [131, "addTag", "form"],
  [132, "removeTag", "picker"],
  [133, "addDependency", "picker"],
  [134, "removeDependency", "form-confirmation"],
  [135, "addEpicDependency", "picker"],
  [136, "removeEpicDependency", "form-confirmation"],
  [137, "stack", "form-confirmation"],
  [138, "valid", "confirmation"],
  [139, "claim", "direct"],
  [140, "release", "confirmation"],
  [141, "owner", "picker"],
  [142, "attach", "form"],
  [143, "detach", "form-confirmation"],
  [144, "plan", "direct"],
  [145, "unland", "protected"],
  [541, "assignEpic", "picker"],
  [542, "removeEpic", "confirmation"],
  [543, "replace", "form-confirmation"],
  [544, "stuck", "direct"],
  [545, "track", "form-confirmation"],
  [546, "move", "protected"]
]

function JobIcon({ className }: { className?: string }) {
  return (
    <svg aria-hidden="true" className={className} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.6">
      <rect x="4" y="3" width="16" height="18" rx="3" />
      <path d="M8 8h8M8 12h8M8 16h5" />
    </svg>
  )
}

export default {
  source: "server",
  commands(context) {
    const current = context.current?.type === "job"
    const t = (key: string) => i18n.t("jobs:collaboration." + key)
    return catalog.map(([id, key, flow]): Command => {
      const presentation = {
        key,
        inventory: [id],
        label: t(key),
        group: i18n.t("jobs:column_job"),
        aliases: ["priority", "feedback", "identifier"].includes(key) ? [t(key + "Aliases")] : [],
        icon: key === "pin" || key === "unpin" ? PinIcon : JobIcon,
        target: current ? ("current" as const) : ("explicit" as const),
        eligible: () => !context.selection.length
      }
      if (flow === "protected")
        return {
          ...presentation,
          flow,
          async handoff(request) {
            const result = await perform(request, key, flow)
            return { ...result, status: result.status === "cancelled" ? "cancelled" : "handoff" }
          }
        }
      return { ...presentation, flow, prepare: (request) => () => perform(request, key, flow) }
    })
  }
} satisfies Provider
