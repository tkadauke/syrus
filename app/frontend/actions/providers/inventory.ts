import { ColumnsIcon } from "../../components/ColumnsIcon"
import i18n from "../../i18n"
import { openInventory } from "../inventory/entry"
import { adapter, type Provider } from "../types"

export default {
  source: "browser",
  commands: () => [
    {
      key: "browse",
      inventory: [701],
      group: i18n.t("nav:inventory.actions"),
      label: i18n.t("nav:inventory.browse"),
      availability: i18n.t("nav:inventory.preferences"),
      aliases: [i18n.t("nav:inventory.preferences")],
      icon: ColumnsIcon,
      target: "global",
      flow: "direct",
      eligible: ({ account }) => account > 0,
      prepare: adapter(
        () => null,
        async () => ({ status: openInventory() ? "completed" : "cancelled" })
      )
    }
  ]
} satisfies Provider
