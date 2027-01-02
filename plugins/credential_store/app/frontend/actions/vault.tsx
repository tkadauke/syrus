import i18n from "i18next"
import { actionAdapter, type ActionCommand, type ActionInvocation, type ActionProvider } from "@app/pluginSdk"

function icon({ className }: { className?: string }) {
  return (
    <svg viewBox="0 0 24 24" className={className} fill="none" stroke="currentColor">
      <rect x="4" y="10" width="16" height="12" rx="2" />
      <path d="M7 10V7a5 5 0 0110 0v3M12 14v4" />
    </svg>
  )
}

export default {
  source: "server",
  commands({ focus, current }) {
    const t = i18n.getFixedT(null, "credential_store")
    const base = { group: t("palette.group"), aliases: [t("heading")], icon, eligible: () => true }
    const enrollment = focus?.type === "ssh_enrollment"
    const open =
      (key: string) =>
      async ({ targets: [row], context }: ActionInvocation) => {
        if (row?.type === "ssh_enrollment") {
          const event = new CustomEvent("credential_store:enrollment", { detail: { key, target: row }, cancelable: true })
          return window.dispatchEvent(event) ? { status: "cancelled" as const, message: t("palette.stale") } : { status: "handoff" as const }
        }
        const params = new URLSearchParams({ action: key, account: String(context.account) })
        if (row) {
          params.set("id", row.id)
          params.set("revision", row.revision)
        }
        window.location.assign("/credential_store#" + params)
        return { status: "handoff" as const }
      }
    const commands: ActionCommand[] = (["probe", "inspect"] as const).map((key, index) => ({
      ...base,
      key,
      inventory: [607 + index],
      label: t("palette." + key),
      flow: "form",
      eligible: () => enrollment || current?.type !== "credential_form",
      target: enrollment ? "focus" : "global",
      prepare: actionAdapter(() => null, open(key))
    }))
    commands.push({
      ...base,
      key: "confirm",
      inventory: [609],
      label: t("palette.confirm"),
      flow: "protected",
      target: enrollment ? "focus" : "global",
      eligible: () => (enrollment && focus.revision !== "draft") || t("palette.candidate"),
      handoff: open("confirm")
    })
    for (const [index, key] of ["create", "edit", "rotate", "revoke"].entries()) {
      commands.push({
        ...base,
        key,
        inventory: [610 + index],
        label: t("palette." + key),
        flow: "protected",
        eligible: () => current?.type !== "credential_form",
        target: key === "create" ? "global" : "explicit",
        handoff: open(key)
      })
    }
    return commands
  }
} satisfies ActionProvider
