import { reportHandledError } from "@app/lib/handledErrorReporting"
import i18n from "@app/i18n"
import { ApiError, patchJson } from "@app/api/client"
import { actionAdapter, type ActionCommand, type ActionProvider, type ActionInvocation } from "@app/pluginSdk"
import { previewFor } from "@app/routes/chat/previewSession"
import { previewTabId } from "@app/routes/chat/workspaceTabs"

const t = (key: string) => i18n.t("mockups:actions." + key)
function PreviewIcon({ className }: { className?: string }) {
  return (
    <svg className={className} viewBox="0 0 24 24" stroke="currentColor" fill="none" aria-hidden="true">
      <rect x="2" y="4" width="20" height="16" rx="2" />
      <path d="M2 9h20M5 6.5h2m2 0h2" />
    </svg>
  )
}

export default {
  source: "server",
  commands({ focus, account }) {
    const session = previewFor(focus)
    if (!session) return []
    const { chat, panel, version, revision, versions, refresh, mount } = session
    const identity = { account, version, revision }
    const alternatives = session.history === "success" ? versions.some((id) => id !== version) || t("one") : t(session.history)
    function command(
      n: number,
      key: string,
      flow: "form" | "picker" | "direct",
      run: (request: ActionInvocation, value: string) => void | Promise<void>,
      available: string | boolean = true
    ): ActionCommand {
      return {
        key,
        inventory: [n],
        group: t("group"),
        label: t(key),
        icon: PreviewIcon,
        aliases: [],
        flow,
        target: flow === "picker" ? "explicit" : "focus",
        eligible: (ctx) => ctx.focus?.revision === revision && previewFor(ctx.focus)?.mount === mount && available,
        prepare: actionAdapter(
          (input) => (typeof input === "string" ? input.trim() : ""),
          async (request, value) => {
            if (flow === "form" && (!value || value.length > 200)) return { status: "cancelled", message: t("invalid") }
            try {
              await run(request, value)
              return { status: "completed" }
            } catch (error) {
              if (!(error instanceof ApiError))
                reportHandledError(error, { surface: "actions", operation: key.toLowerCase(), stage: "execute", recoverability: "retryable" })
              return { status: "cancelled", message: t("failed") }
            }
          }
        )
      }
    }
    function other({ targets }: ActionInvocation) {
      const target = targets[0]
      const id = Number(target.id)
      if (target.type !== "preview_version" || target.revision !== revision || id === version || !versions.includes(id)) throw new Error()
      return id
    }
    const path = "/api/v1/app/mockups/panels/" + panel
    return [
      command(302, "export", "direct", () => {
        const a = document.createElement("a")
        a.href = session.exportUrl
        a.download = ""
        a.click()
      }),
      command(303, "rename", "form", async (_, title) => {
        await patchJson(path + "/rename", { ...identity, title })
        await refresh()
      }),
      command(304, "close", "direct", async () => {
        await patchJson(path + "/close", identity)
        await refresh()
      }),
      command(305, "copy", "direct", () => {
        const url = new URL("/chats/" + chat, window.location.origin)
        url.searchParams.set("workspace", previewTabId(panel))
        url.searchParams.set("version", String(version))
        return navigator.clipboard.writeText(url.href)
      }),
      command(306, "switch", "picker", (request) => session.select(other(request)), alternatives),
      command(307, "attach", "picker", async ({ targets }) => {
        const proposal = targets[0]
        if (proposal.type !== "proposal") throw new Error()
        await patchJson("/api/v1/app/chats/" + chat + "/proposals/" + proposal.id, {
          attach_preview: { ...identity, panel, proposal_revision: proposal.revision }
        })
        await refresh()
      }),
      command(308, "mobile", "direct", session.toggleMobile),
      command(309, "compare", "picker", (request) => session.compare(other(request)), alternatives)
    ]
  }
} satisfies ActionProvider
