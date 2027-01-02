import i18n from "@app/i18n"
import { actionAdapter, type ActionCommand, type ActionInvocation, type ActionProvider, type ActionResult } from "@app/pluginSdk"
import { ownerWorkflow } from "@app/actions/ownerWorkflow"
import { SendIcon as Icon } from "@app/components/SendIcon"
import { confirmBriefingSourcePreference, regenerateBriefing } from "../api/briefing"

const t = (key: string) => i18n.t("operator_briefing:commands." + key)

const { available, open } = ownerWorkflow("operator_briefing.briefings")

function guard(request: ActionInvocation) {
  return { action_account: request.context.account, action_revision: request.targets[0].revision }
}

type Run = (request: ActionInvocation) => ActionResult | Promise<ActionResult>

export default {
  source: "server",
  commands({ current, focus }) {
    function command(id: number, key: string, target: ActionCommand["target"], flow: "confirmation" | "form", run: Run): ActionCommand {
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
            return run(request)
          }
        )
      }
    }
    function reading(id: number, key: string) {
      return command(id, key, focus?.type === "briefing" ? "focus" : "explicit", "form", (request) => {
        const { id, revision } = request.targets[0]
        return open(request, "/briefing?" + new URLSearchParams({ reading: id, revision, account: String(request.context.account), action: key }) + "#" + key)
      })
    }
    return [
      command(402, "regenerate", current?.type === "briefing_repository" ? "current" : "explicit", "confirmation", async (request) => {
        const result = await regenerateBriefing(Number(request.targets[0].id), guard(request))
        return result.status === "created" ? { status: "completed", invalidate: ["operator_briefing"] } : { status: "cancelled", message: t("stale") }
      }),
      reading(403, "dive"),
      reading(404, "discuss"),
      reading(405, "feedback"),
      command(406, "sources", "global", "form", (r) => open(r, "/briefing#sources")),
      command(407, "confirm", "explicit", "confirmation", async (request) => {
        await confirmBriefingSourcePreference(Number(request.targets[0].id), guard(request))
        return { status: "completed", invalidate: ["operator_briefing"] }
      }),
      command(408, "subscription", "global", "form", (r) => open(r, "/briefing?settings=subscription"))
    ]
  }
} satisfies ActionProvider
