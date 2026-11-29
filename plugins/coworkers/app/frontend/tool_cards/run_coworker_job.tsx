import i18n from "@app/i18n"
import { isPlainObject, type ToolCardExample, type ToolCardRenderer } from "@app/pluginToolCards"
import { CardShell, displayValue, EmptyState, Row, StatePill } from "@app/routes/chat/toolCardUi"

const card: ToolCardRenderer = {
  toolName: "run_coworker_job",
  argumentSummary: (input) => displayValue(input?.label) || displayValue(input?.prompt) || "",
  collapsedSummary(context) {
    const result = isPlainObject(context.parsedResult) ? context.parsedResult : null
    return result ? i18n.t("coworkers:tool_card.run_job_receipt", { job: displayValue(result.job_slug), chat: displayValue(result.chat_slug) }) : null
  },
  renderExpanded(context) {
    const result = isPlainObject(context.parsedResult) ? context.parsedResult : null
    if (!result) return <EmptyState>{context.resultBody || i18n.t("coworkers:tool_card.run_job_failed")}</EmptyState>
    return (
      <CardShell>
        <Row label={i18n.t("coworkers:tool_card.run_job_state")} value={<StatePill state={i18n.t("coworkers:tool_card.run_job_started")} tone="success" />} />
        <Row label={i18n.t("coworkers:tool_card.run_job_job")} value={displayValue(result.job_slug)} />
        <Row label={i18n.t("coworkers:tool_card.run_job_workflow")} value={displayValue(result.workflow_slug)} />
        <Row label={i18n.t("coworkers:tool_card.run_job_destination")} value={displayValue(result.chat_slug)} />
      </CardShell>
    )
  }
}

export const examples: ToolCardExample[] = [
  {
    id: "coworker_one_off_started",
    label: i18n.t("coworkers:tool_card.run_job_started"),
    input: { prompt: "Prepare the launch brief", label: "Launch brief" },
    parsedResult: { job_slug: "JOB-42", workflow_slug: "WF-84", chat_slug: "CHAT-21" }
  }
]

export default card
