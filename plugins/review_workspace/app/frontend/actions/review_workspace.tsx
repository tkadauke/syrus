import { ColumnsIcon } from "@app/components/ColumnsIcon"
import { reviewerChoices, reviewWorkspace } from "../lib/reviewActions"
import { adapter, type Command, type Provider } from "@app/actions/types"

export default {
  source: "browser",
  commands(context) {
    const workspace = reviewWorkspace(context)
    if (!workspace) return []
    return workspace.controls.map((control): Command => ({
      key: control.key,
      inventory: [control.inventory],
      label: control.label,
      group: workspace.group,
      aliases: [],
      icon: ColumnsIcon,
      target: control.reviewers ? "explicit" : (control.target ?? "focus"),
      flow: control.reviewers ? "picker" : "direct",
      eligible(current) {
        if (current.current?.revision !== context.current?.revision || current.focus?.revision !== context.focus?.revision) return false
        const live = reviewWorkspace(current)?.controls.find((item) => item.key === control.key)
        return live ? (live.disabled ?? true) : false
      },
      prepare: adapter(
        () => null,
        async ({ context, targets, signal }) => {
          const live = reviewWorkspace(context)?.controls.find((item) => item.key === control.key)
          if (!live || live.disabled || signal.aborted) return { status: "cancelled" }
          if (!live.reviewers) return live.run()
          const target = targets[0]
          const choice = reviewerChoices(live, context).find((item) => item.id === target?.id && item.revision === target.revision && item.type === target.type)
          return choice ? live.run(choice.id) : { status: "cancelled" }
        }
      )
    }))
  },
  async lookup(key, query, context) {
    const control = reviewWorkspace(context)?.controls.find((item) => item.key === key)
    if (!control || control.disabled) return []
    return reviewerChoices(control, context).filter((choice) => choice.label.toLocaleLowerCase().includes(query.trim().toLocaleLowerCase()))
  }
} satisfies Provider
