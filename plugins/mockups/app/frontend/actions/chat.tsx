import i18n from "i18next"
import type { ActionProvider, ActionTarget } from "@app/pluginSdk"

function previews(target?: ActionTarget, tab?: string) {
  let items: { id: string; label: string }[] = []
  if (target?.type === "chat")
    window.dispatchEvent(
      new CustomEvent("syrus:chat-workspace", {
        detail: {
          target,
          tab,
          receive: (tabs: string[], labels: Record<string, string>) => {
            items = tabs.filter((item) => item.startsWith("preview:")).map((id) => ({ id, label: labels[id] || id }))
          }
        }
      })
    )
  return items
}

export default {
  source: "browser",
  commands(context) {
    const panels = previews(context.current)
    return [
      {
        key: "open",
        inventory: [60],
        group: i18n.t("chat:title"),
        label: i18n.t("mockups:open_action"),
        aliases: [],
        icon: ({ className }) => (
          <svg className={className} viewBox="0 0 24 24" stroke="currentColor" fill="none" aria-hidden>
            <path d="M2 12Q12 -4 22 12Q12 28 2 12Z" />
            <circle cx="12" cy="12" r="3" />
          </svg>
        ),
        target: panels.length > 1 ? "explicit" : "current",
        flow: panels.length > 1 ? "picker" : "direct",
        eligible: (ctx) => ctx.plugins.includes("mockups") && panels.length > 0 && JSON.stringify(panels) === JSON.stringify(previews(ctx.current)),
        prepare:
          ({ targets, context }) =>
          async () => {
            const tab = panels.length === 1 ? panels[0].id : targets[0].id
            return {
              status: panels.some((item) => item.id === tab) && previews(context.current, tab).some((item) => item.id === tab) ? "completed" : "cancelled"
            }
          }
      }
    ]
  },
  async lookup(_key, query, context) {
    return previews(context.current)
      .filter(({ label }) => label.toLocaleLowerCase().includes(query.toLocaleLowerCase()))
      .map(({ id, label }) => ({
        type: "preview",
        id,
        revision: context.current!.revision,
        label
      }))
  }
} satisfies ActionProvider
