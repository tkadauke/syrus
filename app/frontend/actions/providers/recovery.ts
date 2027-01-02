import { GearIcon } from "../../components/GearIcon"
import i18n from "../../i18n"
import type { Provider } from "../types"
import { openRecovery } from "../RecoveryScreen"

const operations: [number, string, string, ...string[]][] = [
  [686, "rebuild_merge_train", "job", "train_id"],
  [687, "eject_train_member", "job", "train_id"],
  [688, "emergency_land", "job", "chat_id"],
  [689, "force_landing_recheck", "job"],
  [690, "wake_landing_queue", "global"],
  [691, "reconcile_job_state", "job", "mode"],
  [692, "hold_job_relaunches", "job"],
  [693, "retry_from_current_pr_branch", "job", "workflow_id"],
  [694, "clear_provider_circuit", "user", "provider", "positive_evidence"],
  [695, "repair_queue_affinity", "job", "run_id"],
  [696, "wake_provider_admission", "user", "provider"],
  [733, "adopt_current_pr_head", "job", "workflow_id"],
  [734, "replace_pr_branch_with_workflow_output", "job", "workflow_id", "confirmation"],
  [735, "rerun_ci_repair", "job"],
  [736, "reset_workspace", "chat", "head_sha", "confirmation"],
  [737, "cancel_stale_work", "job"],
  [738, "base_refresh_retry_job", "job", "workflow_id"],
  [739, "retire_terminal_work_unit", "work_unit"],
  [740, "reenqueue_work", "job", "run_id"],
  [741, "force_state_transition", "job", "event"],
  [742, "repair_provider_circuit_evidence", "evidence", "repair_status"]
]

export default {
  source: "server",
  commands: ({ current }) =>
    operations.map(([id, key, type, ...fields]) => ({
      key,
      inventory: [id],
      group: i18n.t("admin:recovery.group"),
      label: i18n.t("admin:recovery." + key),
      aliases: [i18n.t("admin:title")],
      icon: GearIcon,
      flow: "protected",
      target: type === "global" ? "global" : current?.type === type ? "current" : "explicit",
      eligible: (context) => context.selection.length === 0,
      handoff: (request) => openRecovery(request, key, fields)
    }))
} satisfies Provider
