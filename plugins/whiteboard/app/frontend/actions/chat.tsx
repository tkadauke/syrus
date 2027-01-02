import i18n from "i18next"
import type { ActionProvider, ActionTarget } from "@app/pluginSdk"

const tab = "plugin:whiteboard.canvas"
function available(target?: ActionTarget, open = false) {
  if (target?.type !== "chat") return false
  let found = false
  window.dispatchEvent(
    new CustomEvent("syrus:chat-workspace", {
      detail: {
        target,
        tab: open ? tab : undefined,
        receive: (tabs: string[]) => {
          found = tabs.includes(tab)
        }
      }
    })
  )
  return found
}

export default {
  source: "browser",
  commands: () => [
    {
      key: "open",
      inventory: [59],
      group: i18n.t("chat:title"),
      label: i18n.t("whiteboard:open_action"),
      aliases: [],
      icon: ({ className }) => (
        <svg className={className} viewBox="0 0 24 24" fill="none" stroke="currentColor" aria-hidden>
          <rect x="2" y="3" width="20" height="15" rx="2" />
          <path d="M12 18v4M6 13l4-5 3 4 4-5" />
        </svg>
      ),
      target: "current",
      flow: "direct",
      eligible: (context) => context.plugins.includes("whiteboard") && available(context.current),
      prepare:
        ({ targets }) =>
        async () => ({ status: available(targets[0], true) ? "completed" : "cancelled" })
    }
  ]
} satisfies ActionProvider
