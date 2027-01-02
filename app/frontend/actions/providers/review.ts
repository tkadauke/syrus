import { EnqueueIcon } from "../../components/EnqueueIcon"
import i18n from "../../i18n"
import { adapter, type Command, type Flow, type Provider } from "../types"

const inventory = [
  [146, "poll_feedback", "direct"],
  [147, "check_mergeability", "direct"],
  [148, "recheck_pr_checks", "direct"],
  [149, "rebase", "confirmation"],
  [150, "retry_pr_ingestion", "confirmation"],
  [153, "rerun_graders", "form-confirmation"],
  [154, "push_commits", "confirmation"],
  [155, "force_push_branch", "protected"],
  [156, "discard_branch_output", "protected"],
  [157, "override_landing_blocker", "protected"],
  [158, "copy_pr_link", "direct"],
  [159, "edit_diff_preferences", "form"],
  [160, "stop_run", "confirmation"],
  [161, "resume", "confirmation"],
  [162, "retry_step", "confirmation"],
  [163, "diagnose", "form"],
  [164, "copy_transcript", "direct"],
  [165, "copy_run_identifier", "direct"],
  [166, "download_artifact", "picker"],
  [167, "explain_failure", "form"],
  [168, "override_outcome", "protected"],
  [169, "apply", "confirmation"],
  [170, "ignore", "confirmation"],
  [171, "replace", "form"],
  [172, "retry", "confirmation"]
] as const satisfies readonly (readonly [number, string, Flow])[]

export type ReviewKey = (typeof inventory)[number][1]
export const copy = (key: string) => i18n.t("jobs:review_actions." + key)

export default {
  source: "server",
  commands(context) {
    return inventory.map(([id, key, flow]): Command => {
      const type = id < 160 ? "job" : id < 169 ? "run" : "feedback"
      const target = context.focus?.type === type ? "focus" : context.current?.type === type ? "current" : "explicit"
      const presentation = {
        key,
        inventory: [id],
        group: copy(type),
        label: copy(key),
        aliases: [key.replaceAll("_", " ")],
        icon: EnqueueIcon,
        target,
        eligible: () => true
      } as const
      if (flow === "protected") {
        return {
          ...presentation,
          flow,
          async handoff(request) {
            return (await import("../review/workflow")).protectedAction(key, request)
          }
        }
      }
      return {
        ...presentation,
        flow,
        prepare: adapter(
          () => null,
          async (request) => (await import("../review/workflow")).execute(key, request)
        )
      }
    })
  }
} satisfies Provider
