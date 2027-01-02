import i18n from "../../i18n"
import { GoToIcon } from "../../components/goto/icons"
import { adapter, type Context, type Provider } from "../types"

// The launcher owns these operations. A standalone client with no signed-in
// chrome (or with two competing hosts) cannot operate a palette.
type Host = { account: number; actions: () => void; destinations: () => void }
const hosts = new Set<Host>()
export function bindPalette(host: Host) {
  hosts.add(host)
  return () => {
    hosts.delete(host)
  }
}

function owner(context: Context) {
  const matches = [...hosts].filter((host) => host.account === context.account)
  return matches.length === 1 ? matches[0] : undefined
}

export default {
  source: "browser",
  commands(context) {
    const host = owner(context)
    if (!host) return []
    const t = (key: string) => i18n.t("nav:palette." + key)
    return (
      [
        ["actions", 7, t("workspace"), t("open"), "actions", t("actionAlias")],
        ["destinations", 702, t("title"), t("switch"), "search", t("destinationAlias")]
      ] as const
    ).map(([key, id, group, label, icon, alias]) => ({
      key,
      inventory: [id],
      group,
      label,
      aliases: [alias],
      icon: () => <GoToIcon name={icon} />,
      target: "global" as const,
      flow: "direct" as const,
      eligible: (current: Context) => owner(current) === host,
      prepare: adapter(
        () => null,
        async () => {
          host[key]()
          return { status: "handoff" }
        }
      )
    }))
  }
} satisfies Provider
