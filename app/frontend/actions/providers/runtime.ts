import i18n from "../../i18n"
import { getJson, postJson } from "../../api/client"
import type { RuntimeSession, RuntimeSessionLogs } from "../../api/chats"
import { ColumnsIcon } from "../../components/ColumnsIcon"
import { runtimePanel, runtimeTarget } from "../../routes/runtimeActions"
import { adapter, type Command, type Provider, type Result } from "../types"

async function downloadLogs(path: string, id: string, params: URLSearchParams, signal: AbortSignal): Promise<Result> {
  const lines: string[] = []
  const seen = new Set<string>()
  let cursor = "0"
  // Bound a download even when a busy provider keeps appending output.
  while (!seen.has(cursor) && seen.size < 100) {
    seen.add(cursor)
    params.set("cursor", cursor)
    const page = await getJson<RuntimeSessionLogs>(path + "?" + params, { signal })
    signal.throwIfAborted()
    if (!page.entries.length) break
    lines.push(...page.entries)
    cursor = String(page.cursor)
  }
  if (!lines.length) return { status: "cancelled", message: i18n.t("chat:runtime_logs_empty") }
  const url = URL.createObjectURL(new Blob([lines.join("\n") + "\n"], { type: "text/plain;charset=utf-8" }))
  const link = document.createElement("a")
  link.download = `runtime-${id}.log`
  link.href = url
  link.click()
  setTimeout(() => URL.revokeObjectURL(url), 1000)
  return { status: "completed", message: seen.size === 100 ? i18n.t("chat:runtime_download_limit") : undefined }
}

export default {
  // The shared client asks for source before commands. Outside the panel
  // this provider contributes nothing and needs no discovery request.
  get source(): Provider["source"] {
    return runtimePanel() ? "server" : "browser"
  },
  commands() {
    if (!runtimePanel()) return []
    const t = i18n.getFixedT(null, "chat")
    function command(key: string, inventory: number, flow: "confirmation" | "direct"): Command {
      return {
        key,
        inventory: [inventory],
        group: t("tab_runtime"),
        label: t("runtime_actions." + key),
        aliases: [],
        icon: ColumnsIcon,
        target: "focus",
        flow,
        eligible({ focus }) {
          const panel = runtimePanel()
          if (!panel || focus?.type !== "runtime") return false
          const target = runtimeTarget(panel.chatId, panel.session)
          return target.id === focus.id && target.revision === focus.revision
        },
        prepare: adapter(
          () => null,
          async ({ context, targets, signal }) => {
            const panel = runtimePanel()
            if (!panel) return { status: "cancelled" }
            const { id, revision } = targets[0]
            const path = `/api/v1/app/chats/${encodeURIComponent(panel.chatId)}/runtime_sessions/${id}/${key}`
            const guard = { action_account: String(context.account), action_revision: revision }
            if (key === "logs") return downloadLogs(path, id, new URLSearchParams(guard), signal)
            const body = key === "take_control" ? { ...guard, duration_seconds: 60, reason: t("runtime_take_control_reason") } : guard
            const result = await postJson<{ runtime_session: RuntimeSession }>(path, body, signal)
            if (signal.aborted) return { status: "cancelled" }
            panel.update(result.runtime_session)
            return { status: "completed" }
          }
        )
      }
    }
    return [
      command("take_control", 438, "confirmation"),
      command("release_control", 439, "direct"),
      command("capture", 440, "direct"),
      command("logs", 441, "direct")
    ]
  }
} satisfies Provider
