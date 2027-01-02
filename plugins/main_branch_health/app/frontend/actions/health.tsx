import i18n from "@app/i18n"
import { postJson } from "@app/api/client"
import { actionAdapter, type ActionCommand, type ActionProvider } from "@app/pluginSdk"
import { ownerWorkflow } from "@app/actions/ownerWorkflow"
import { EnqueueIcon as Icon } from "@app/components/EnqueueIcon"

const t = (key: string) => i18n.t("main_branch_health:commands." + key)

const { available, open } = ownerWorkflow("main_branch_health.health")

export default {
  source: "server",
  commands({ current }) {
    const target = current?.type === "health" ? "current" : "explicit"
    const base = (id: number, key: string) =>
      ({
        key,
        inventory: [id],
        group: t("group"),
        label: t(key),
        aliases: [],
        icon: Icon,
        target,
        eligible: () => true
      }) as const
    function enqueue(id: number, key: string, flow: "direct" | "confirmation", operation: string): ActionCommand {
      return {
        ...base(id, key),
        flow,
        prepare: actionAdapter(
          () => null,
          async (request) => {
            if (!(await available(request, key))) return { status: "cancelled", message: t("stale") }
            const { id, revision } = request.targets[0]
            const result = await postJson<{ message: string }>(`/api/v1/app/repositories/${id}/${operation}`, {
              action_account: request.context.account,
              action_revision: revision
            })
            return { status: "completed", message: result.message, invalidate: ["repositories"] }
          }
        )
      }
    }
    return [
      enqueue(412, "graders", "confirmation", "run_main_branch_graders"),
      {
        ...base(413, "repair"),
        flow: "protected",
        async handoff(request) {
          if (!(await available(request, "repair"))) return { status: "cancelled", message: t("stale") }
          return open(request, `/repositories/${request.targets[0].id}/plugin/health`)
        }
      },
      enqueue(414, "ci", "direct", "check_ci_now")
    ]
  }
} satisfies ActionProvider
