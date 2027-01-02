import i18n from "@app/i18n"
import { postJson } from "@app/api/client"
import { SendIcon } from "@app/components/SendIcon"
import { walkthroughComposer } from "@app/routes/chat/walkthroughActions"
import { adapter, type Provider } from "@app/actions/types"

export default {
  source: "server",
  commands({ current }) {
    const owner = walkthroughComposer()
    if (!owner || !current) return []
    const failed = current.type === "walkthrough"
    if (
      failed
        ? String(owner.failed?.id) !== current.id || owner.failed?.action_revision !== current.revision
        : current.type !== "chat" || current.id !== String(owner.chatId)
    )
      return []
    const t = i18n.getFixedT(null, "video_walkthroughs")
    const common = { group: t("walkthrough"), aliases: [], icon: SendIcon }
    const composer = () => {
      const active = walkthroughComposer()
      return active?.chatId === owner.chatId ? active : undefined
    }
    return [
      {
        ...common,
        key: "record",
        inventory: [442],
        label: t("record"),
        target: "current",
        flow: "form-confirmation",
        eligible: () => {
          const active = composer()
          if (failed || !active) return false
          if (active.busy) return t("busy")
          return (
            (typeof navigator.mediaDevices?.getDisplayMedia === "function" && typeof MediaRecorder !== "undefined") ||
            i18n.t("chat:walkthrough_browser_recording_error")
          )
        },
        prepare: adapter(
          () => null,
          async () => {
            const active = composer()
            if (!active || active.busy) return { status: "cancelled" }
            // Keep the browser's user gesture for the native source picker.
            active.start()
            return { status: "handoff" }
          }
        )
      },
      {
        ...common,
        key: "retry",
        inventory: [443],
        label: t("retry"),
        target: failed ? "current" : "explicit",
        flow: "confirmation",
        eligible: () => !!composer()?.retryPath && (failed || !composer()?.busy || t("busy")),
        prepare: adapter(
          () => null,
          async ({ targets, context, signal }) => {
            const active = composer()
            const target = targets[0]
            if (!active?.retryPath || target.type !== "walkthrough") return { status: "cancelled" }
            await postJson(
              active.retryPath.replace(":id", encodeURIComponent(target.id)),
              {
                action_account: context.account,
                chat_id: active.chatId,
                action_revision: target.revision
              },
              signal
            )
            if (signal.aborted) return { status: "cancelled" }
            active.retried(Number(target.id))
            return { status: "completed" }
          }
        )
      }
    ]
  }
} satisfies Provider
