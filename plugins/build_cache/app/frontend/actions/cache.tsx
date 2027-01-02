import { GearIcon } from "@app/components/GearIcon"
import i18n from "@app/i18n"
import { actionAdapter, type ActionInvocation, type ActionProvider } from "@app/pluginSdk"
import { cancelBuildCacheClearRequest } from "../api/adminBuildCache"

function open(operation: string, type?: string) {
  return async ({ context, targets }: ActionInvocation) => {
    const params = new URLSearchParams({ operation, account: String(context.account) })
    if (type) {
      const target = targets[0]
      if (target.type !== type || !/^[1-9]\d*$/.test(target.id)) return { status: "cancelled" } as const
      params.set("target", target.id)
      params.set("revision", target.revision)
    }
    window.location.assign("/admin/build_cache?" + params)
    return { status: "handoff" } as const
  }
}

export default {
  source: "server",
  commands(context) {
    const t = i18n.getFixedT(null, "build_cache", "commands")
    const target = context.current?.type === "cache_clear" ? "current" : "explicit"
    const base = (key: string, id: number) => ({ key, inventory: [id], label: t(key), group: t("group"), icon: GearIcon, aliases: [], eligible: () => true })
    return [
      { ...base("request", 580), target: "global", flow: "form", prepare: actionAdapter(() => null, open("request")) },
      { ...base("confirm", 581), target, flow: "protected", handoff: open("confirm", "cache_clear") },
      {
        ...base("cancel", 582),
        target,
        flow: "confirmation",
        prepare: actionAdapter(
          () => null,
          async ({ context, targets }) => {
            const request = targets[0]
            if (request.type !== "cache_clear" || !/^[1-9]\d*$/.test(request.id)) return { status: "cancelled" }
            await cancelBuildCacheClearRequest(Number(request.id), { account: context.account, revision: request.revision })
            return { status: "completed", message: t("cancelled"), invalidate: ["build_cache"] }
          }
        )
      },
      {
        ...base("settings", 583),
        target: context.current?.type === "cache_repository" ? "current" : "explicit",
        flow: "form",
        prepare: actionAdapter(() => null, open("settings", "cache_repository"))
      }
    ]
  }
} satisfies ActionProvider
