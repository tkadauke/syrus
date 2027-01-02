import i18n from "i18next"
import { actionAdapter, type ActionProvider } from "@app/pluginSdk"
import { GoToIcon } from "@app/components/goto/icons"

export default {
  source: "browser",
  commands: () => [
    {
      key: "focus",
      inventory: [8],
      group: i18n.t("global_search:workspace"),
      label: i18n.t("global_search:focus_sidebar"),
      aliases: ["/"],
      icon: ({ className }) => <GoToIcon name="search" className={className} />,
      target: "global",
      flow: "direct",
      eligible: (context) => context.plugins.includes("global_search") && !!document.querySelector("[data-sidebar-search-available=true]"),
      prepare: actionAdapter(
        () => null,
        async () => {
          const handled = !window.dispatchEvent(new Event("syrus:focus-sidebar-search", { cancelable: true }))
          return { status: handled ? "completed" : "cancelled" }
        }
      )
    }
  ]
} satisfies ActionProvider
