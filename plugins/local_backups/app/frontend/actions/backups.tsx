import { GearIcon } from "@app/components/GearIcon"
import i18n from "@app/i18n"
import { actionAdapter, type ActionCommand, type ActionInvocation, type ActionProvider } from "@app/pluginSdk"
import { createLocalBackup, pinLocalBackup, unpinLocalBackup, validateLocalBackup } from "../api/adminLocalBackups"

const completed = { status: "completed", invalidate: ["local_backups"] } as const

export default {
  source: "server",
  commands(context) {
    const t = i18n.getFixedT(null, "local_backups", "commands")
    const target = context.current?.type === "backup" ? "current" : "explicit"
    const base = (key: string, id: number) => ({
      key,
      inventory: [id],
      group: t("group"),
      label: t(key),
      icon: GearIcon,
      aliases: [],
      eligible: () => true
    })
    function direct(key: string, id: number, run: typeof pinLocalBackup): ActionCommand {
      return {
        ...base(key, id),
        target,
        flow: "direct",
        prepare: actionAdapter(
          () => null,
          async ({ targets, context }) => {
            const backup = targets[0]
            if (backup.type !== "backup") return { status: "cancelled" }
            await run(backup.id, new URLSearchParams({ account: String(context.account), revision: backup.revision }))
            return { ...completed, message: t(key + "_done") }
          }
        )
      }
    }
    function protectedAction(key: string, id: number): ActionCommand {
      return {
        ...base(key, id),
        target,
        flow: "protected",
        async handoff({ targets, context }: ActionInvocation) {
          const backup = targets[0]
          if (backup.type !== "backup") return { status: "cancelled" }
          const params = new URLSearchParams({ backup: backup.id, revision: backup.revision, operation: key, account: String(context.account) })
          window.location.assign("/admin/local_backups?" + params)
          return { status: "handoff" }
        }
      }
    }
    return [
      {
        ...base("create", 574),
        target: "global",
        flow: "confirmation",
        prepare: actionAdapter(
          () => null,
          async ({ context }) => {
            await createLocalBackup(context.account)
            return { ...completed, message: t("queued") }
          }
        )
      },
      direct("validate", 575, validateLocalBackup),
      direct("pin", 576, pinLocalBackup),
      direct("unpin", 577, unpinLocalBackup),
      protectedAction("delete", 578),
      protectedAction("download", 579)
    ]
  }
} satisfies ActionProvider
