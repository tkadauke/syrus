import { editSchedule } from "../components/ScheduleDialog"
import { createRoot } from "react-dom/client"
import { ConfirmDialog } from "@app/components/ConfirmDialog"
import i18n from "@app/i18n"
import { postJson } from "@app/api/client"
import { actionAdapter, type ActionCommand, type ActionInvocation, type ActionProvider, type ActionResult } from "@app/pluginSdk"
import { ownerWorkflow } from "@app/actions/ownerWorkflow"
import { GearIcon as Icon } from "@app/components/GearIcon"
import { discussInsightSuggestion, fetchInsightSuggestion, fetchInsightPreview, promoteInsightMemory } from "../api/insights"

const t = (key: string) => i18n.t("agent_insights:commands." + key)

const { available, open } = ownerWorkflow("agent_insights.insights")

function guard(request: ActionInvocation) {
  return { action_account: request.context.account, action_revision: request.targets[0].revision }
}

async function promote(request: ActionInvocation, id: number): Promise<ActionResult> {
  const { suggestion } = await fetchInsightSuggestion(id)
  if (request.signal.aborted || suggestion.id !== id || !suggestion.memory_suggestion || suggestion.action_revision !== request.targets[0].revision) {
    return { status: "cancelled", message: t("stale") }
  }
  const confirmed = await new Promise<boolean>((resolve) => {
    const root = createRoot(document.createElement("div"))
    const cancel = () => finish(false)
    function finish(value: boolean) {
      request.signal.removeEventListener("abort", cancel)
      root.unmount()
      resolve(value)
    }
    request.signal.addEventListener("abort", cancel, { once: true })
    const label = i18n.t("agent_insights:promote_to_repository")
    root.render(
      <ConfirmDialog
        open
        message={[label, suggestion.slug, suggestion.memory_suggestion].join("\n\n")}
        confirmLabel={label}
        onCancel={cancel}
        onConfirm={() => finish(true)}
      />
    )
  })
  if (!confirmed) return { status: "cancelled" }
  if (!(await available(request, "promote"))) return { status: "cancelled", message: t("stale") }
  const result = await promoteInsightMemory(id, guard(request))
  return { status: "completed", message: result.message, invalidate: ["memories", "admin_insights"] }
}

type Run = (request: ActionInvocation, id: number) => Promise<ActionResult>

function command(id: number, key: string, target: ActionCommand["target"], flow: "confirmation" | "picker" | "direct" | "form", run: Run): ActionCommand {
  return {
    key,
    inventory: [id],
    group: t("group"),
    label: t(key),
    aliases: [],
    icon: Icon,
    target,
    flow,
    eligible: () => true,
    prepare: actionAdapter(
      () => null,
      async (request) => {
        if (!(await available(request, key))) return { status: "cancelled", message: t("stale") }
        return run(request, Number(request.targets[0].id))
      }
    )
  }
}

export default {
  source: "server",
  commands({ current, focus }) {
    const repository = current?.type === "insight_repository" ? "current" : "explicit"
    const suggestion = focus?.type === "insight" ? "focus" : current?.type === "insight" ? "current" : "explicit"
    return [
      command(396, "run", repository, "confirmation", async (request, id) => {
        const result = await postJson<{ message: string; started: boolean }>(`/api/v1/app/repositories/${id}/run_insight_analysis`, guard(request))
        return { status: result.started ? "completed" : "cancelled", message: result.message, invalidate: ["repositories"] }
      }),
      command(397, "review", suggestion, "form", async (request, id) => {
        const { insight } = await fetchInsightPreview(id)
        if (!insight.accessible || insight.id !== id || !insight.web_path.startsWith("/repositories/") || request.signal.aborted)
          return { status: "cancelled", message: t("stale") }
        return open(request, insight.web_path)
      }),
      command(398, "discuss", suggestion, "picker", async (request, id) => {
        const chat = await discussInsightSuggestion(id, guard(request))
        return request.signal.aborted ? { status: "cancelled" } : open(request, chat.redirect_to)
      }),
      command(399, "preview", suggestion, "direct", async (request, id) => {
        const { insight } = await fetchInsightPreview(id)
        if (!insight.accessible || insight.id !== id || request.signal.aborted) return { status: "cancelled", message: t("stale") }
        return { status: "completed", message: [insight.display_id, insight.title, insight.summary].filter(Boolean).join(" · ") }
      }),
      command(400, "promote", suggestion, "form", promote),
      command(401, "schedule", repository, "form", editSchedule)
    ]
  }
} satisfies ActionProvider
