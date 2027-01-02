import { postJson } from "@app/api/client"
import { EnqueueIcon } from "@app/components/EnqueueIcon"
import i18n from "@app/i18n"
import type { ActionProvider, ActionTarget } from "@app/pluginSdk"

export default {
  source: "server",
  commands(context) {
    return [
      {
        key: "resume",
        inventory: [243],
        group: i18n.t("main_branch_health:actions.repository"),
        label: i18n.t("main_branch_health:actions.resume"),
        aliases: [],
        icon: EnqueueIcon,
        flow: "confirmation",
        target: context.current?.type === "repository" ? "current" : "explicit",
        eligible: (ctx) => ctx.plugins.includes("main_branch_health"),
        prepare:
          ({ context, targets, signal }) =>
          async () => {
            const { account, current, route, focus, selection } = context
            const [target] = targets
            const lookup = await postJson<{ rows: ActionTarget[]; failed: boolean }>(
              "/api/v1/app/actions/lookup",
              {
                provider: "main_branch_health.landing",
                command: "resume",
                query: "#" + target.id,
                account,
                current,
                route,
                focus,
                selection
              },
              signal
            )
            const repo = lookup.rows.find((row) => row.type === "repository" && row.id === target.id && row.revision === target.revision.split("|")[0])
            if (!repo || lookup.failed || signal.aborted) return { status: "cancelled", message: i18n.t("main_branch_health:actions.stale") }
            const result = await postJson<{ message: string }>(
              `/api/v1/app/repositories/${repo.id}/resume_landing`,
              { account, action_revision: repo.revision },
              signal
            )
            return { status: "completed", message: result.message, invalidate: ["repositories", "dashboard"] }
          }
      }
    ]
  }
} satisfies ActionProvider
