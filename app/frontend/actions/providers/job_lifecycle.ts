import { EnqueueIcon } from "../../components/EnqueueIcon"
import i18n from "../../i18n"
import { routePrefix } from "../../lib/routing"
import { lifecycleCommands } from "../../routes/jobDetail/lifecycleCommands"
import type { Command, Provider } from "../types"

// The Job page owns consequence review, including live reset impact, placement
// decisions, retry guidance, and the running-preview interlock. A handoff
// must never submit an operation just because a URL was opened.
export default {
  source: "server",
  commands(context) {
    const current = context.current?.type === "job"
    const t = i18n.getFixedT(null, "jobs")
    const aliases: Record<string, string[]> = {
      new_job: [t("direct_job_title")],
      start: [t("start_run")],
      restart: [t("start_over")],
      override_planned_execution: [t("override_placement")],
      retry_implementation: [t("retry_with")],
      unapprove: [t("unapprove")],
      unpause: [t("repair_unpause")],
      cancel_local_mode: [t("cancel_local_mode")]
    }
    const entries = { new_job: 95, use_prompt_template: 96, ...lifecycleCommands }
    return Object.entries(entries).map(([key, inventory]): Command => {
      const create = key === "new_job" || key === "use_prompt_template"
      return {
        key,
        inventory: [inventory],
        label: t(`lifecycle.labels.${key}`),
        aliases: aliases[key] ?? [],
        group: t("lifecycle.group"),
        icon: EnqueueIcon,
        target: create ? "global" : current ? "current" : "explicit",
        flow: "protected",
        eligible: () => true,
        async handoff({ context, targets, signal }) {
          signal.throwIfAborted()
          const prefix = routePrefix(context.route)
          if (create) {
            window.location.assign(prefix + "/jobs/new" + (key === "use_prompt_template" ? "#templates" : ""))
          } else {
            const [job] = targets
            if (job?.type !== "job" || !/^\d+$/.test(job.id) || !/^\d+$/.test(job.revision)) return { status: "cancelled" }
            const query = new URLSearchParams({ job_action: key, action_account: String(context.account), expected_revision: job.revision })
            window.location.assign(`${prefix}/jobs/${job.id}?${query}`)
          }
          return { status: "handoff" }
        }
      }
    })
  }
} satisfies Provider
