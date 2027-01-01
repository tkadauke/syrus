import type { FormEvent, KeyboardEvent } from "react"
import { useRef, useState } from "react"
import { createPortal } from "react-dom"
import { Link } from "react-router-dom"
import type { PluginLink } from "../../components/PluginBacklinks"
import { useT } from "../../hooks/useT"
import { Button } from "../../components/Button"
import { Select } from "../../components/Select"
import { CloseIcon } from "../../components/CloseIcon"
import { Modal } from "../../components/Modal"
import { buttonClass, type ButtonTone } from "../../lib/buttonClasses"
import { useDismissiblePopup } from "../../lib/useDismissiblePopup"
import { useShortcut } from "../../contexts/ShortcutsContext"
import { type JobDetailPayload } from "../../api/jobs"
import { errorMessage } from "../../lib/errorMessage"
import { CommandButton, useJobCommand, type CommandInput } from "./command"
import { actionMenuClass, menuButtonClass } from "./formatting"
import { failedStepHeaderAction, failedStepRetryRequiresGuidance, retryGuidanceConfig } from "./retryGuidance"

type HeaderAction = {
  key: string
  label: string
  input: HeaderCommandInput
  tone: ButtonTone
}

type HeaderCommandInput = CommandInput
type RetryPostInput = Extract<CommandInput, { method: "post" }>

// A non-command overflow-menu entry, for actions like "Give feedback" that
// toggle an inline panel rather than firing a CommandInput.
type OverflowExtraItem = {
  key: string
  label: string
  onSelect: () => void
  tone: ButtonTone
}

const HEADER_ACTION_ORDER: Record<string, number> = {
  open_in_coding_mode: 100,
  open_in_local_mode: 110,
  cancel_local_mode: 120,

  poll_feedback: 200,
  recheck_pr_checks: 210,
  check_mergeability: 220,
  rebase: 230,
  send_job_upstream: 240,
  retry_pr_ingestion: 250,

  run_visual_review: 300,
  run_visual_diff: 310,

  retry_failed_step: 400,
  rerun_graders: 404,
  retry_from_source: 405,
  retry_with: 410,
  restart: 500,
  reset_job: 505,
  unapprove: 510,
  reopen: 520,
  mark_valid: 530,
  release_from_backlog: 540,
  accept_triage: 550,
  reject_triage: 560,
  start: 570,
  approve: 580,
  close_investigation: 585,
  move_to_backlog: 900,
  pin: 910,
  stop_landing: 990,
  cancel: 1000,
  abandon: 1010
}

// Job detail header extracted from JobDetail.tsx: the header action bar
// (HeaderActions + its overflow menu + retry-feedback dialog), the inline
// feedback panel, and the chat-bubble icon. Entry points rendered by the
// route. Depends only on leaf modules and shared UI imports.

// Shared with JobDetail.tsx so the header button and the panel it opens
// gate the "submit feedback directly" action on the exact same condition.
export function canSubmitFeedbackDirectly(payload: JobDetailPayload) {
  return (
    payload.actions.can_submit_feedback ?? (payload.actions.can_write !== false && ["implemented", "failed", "no_change_needed"].includes(payload.job.state))
  )
}

export function ChatBubbleIcon() {
  return (
    <svg
      aria-hidden="true"
      className="h-3.5 w-3.5"
      fill="none"
      stroke="currentColor"
      strokeLinecap="round"
      strokeLinejoin="round"
      strokeWidth="2"
      viewBox="0 0 24 24"
    >
      <path d="M21 11.5a8.4 8.4 0 0 1-.9 3.8 8.5 8.5 0 0 1-7.6 4.7 8.4 8.4 0 0 1-3.8-.9L3 21l1.9-5.7a8.4 8.4 0 0 1-.9-3.8 8.5 8.5 0 0 1 17 0Z" />
    </svg>
  )
}

export function HeaderActions({
  pluginActions = [],
  payload,
  command,
  onToggleFeedbackPanel,
  onApprove
}: {
  payload: JobDetailPayload
  command: ReturnType<typeof useJobCommand>
  onToggleFeedbackPanel: () => void
  pluginActions?: PluginLink[]
  onApprove?: () => void
}) {
  const { t } = useT("jobs")
  const [retryDialog, setRetryDialog] = useState<HeaderAction | null>(null)
  const fromSource = retryDialog?.key === "retry_from_source"
  const guidanceRequired = fromSource && payload.actions.retry_from_source_action?.guidance_required === true
  const [placementConfirmationOpen, setPlacementConfirmationOpen] = useState(false)
  const [placementOverrideOpen, setPlacementOverrideOpen] = useState(false)
  const actions = headerActions(payload, t)
  const [primaryKey] = primaryHeaderActionKeys(payload, actions)
  const primaryAction = actions.find((action) => action.key === primaryKey)
  const overflowActions = orderOverflowHeaderActions(actions.filter((action) => action.key !== primaryKey))
  const guidance = retryGuidanceConfig(payload, t)
  // "Give feedback" covers both giving feedback directly (canSubmitFeedbackDirectly)
  // and opening the Job in Coding Mode with that feedback (can_open_in_coding_mode)
  // -- the panel itself offers whichever of those two actions currently apply.
  const canGiveFeedback = canSubmitFeedbackDirectly(payload) || payload.actions.can_open_in_coding_mode

  // "Give feedback" toggles an inline panel rather than firing a command, so
  // it's folded into the "..." overflow menu as an ad hoc item instead of a
  // HeaderAction command entry -- only the single most important action
  // (primaryAction, above) stays on the header itself.
  const overflowExtraItems: OverflowExtraItem[] = []
  if (canGiveFeedback) overflowExtraItems.push({ key: "give_feedback", label: t("give_feedback"), onSelect: onToggleFeedbackPanel, tone: "secondary" })
  if (payload.actions.can_write && payload.job.planned_execution_override)
    overflowExtraItems.push({ key: "override_placement", label: t("override_placement"), onSelect: () => setPlacementOverrideOpen(true), tone: "secondary" })

  // Keyboard shortcuts mirror the availability check of the button each one
  // stands in for -- found via the same `actions` list, so a shortcut can
  // never fire when its button wouldn't even be rendered. "approve" and
  // "reopen" pushed by headerActions() carry no `confirm:` (their mouse-click
  // path executes immediately), so the shortcut path adds one on top rather
  // than reusing the raw input -- that click behavior must stay untouched.
  const shortcutGroup = t("shortcuts.group")
  const approveAction = actions.find((action) => action.key === "approve")
  const unapproveAction = actions.find((action) => action.key === "unapprove")
  const retryAction = actions.find((action) => action.key === "retry_failed_step") ?? actions.find((action) => action.key === "retry_with")
  const cancelAction = actions.find((action) => action.key === "cancel")
  const stopLandingAction = actions.find((action) => action.key === "stop_landing")
  const reopenAction = actions.find((action) => action.key === "reopen")
  const pinAction = actions.find((action) => action.key === "pin")

  // Approve's own click path is `onApprove` (JobDetail.tsx), not a plain
  // `command.mutate` -- it first runs the withPreviewStop check that offers
  // to stop an active preview before approving. The shortcut must confirm,
  // then fall through to that exact same path, or it would silently skip
  // the preview-stop prompt the button always shows.
  async function triggerApproveShortcut() {
    if (!(await command.confirm({ message: t("confirm_approve_shortcut"), destructive: true }))) return
    if (onApprove) onApprove()
    else if (approveAction) command.mutate(approveAction.input)
  }

  function handleActionClick(action: HeaderAction) {
    if (action.key === "approve" && onApprove) {
      onApprove()
    } else if (action.key === "accept_triage" && payload.job.triaging_reason === "placement_confirmation") {
      setPlacementConfirmationOpen(true)
    } else if (usesRetryDialog(action)) {
      setRetryDialog(action)
    } else {
      command.mutate(action.input)
    }
  }

  function usesRetryDialog(action: HeaderAction) {
    return action.key === "retry_with" || action.key === "retry_from_source" || (action.key === "retry_failed_step" && failedStepRetryRequiresGuidance(payload))
  }

  return (
    <>
      <div className="flex min-w-0 max-w-full flex-1 flex-col items-end gap-1 sm:flex-none">
        <div className="flex flex-wrap items-center justify-end gap-2" data-tour="job-approve">
          {primaryAction ? (
            primaryAction.key === "approve" && onApprove ? (
              <button className={buttonClass(primaryAction.tone)} data-tour="job-approve" disabled={command.isPending} onClick={onApprove} type="button">
                {primaryAction.label}
              </button>
            ) : primaryAction.key === "accept_triage" && payload.job.triaging_reason === "placement_confirmation" ? (
              <button className={buttonClass(primaryAction.tone)} disabled={command.isPending} onClick={() => setPlacementConfirmationOpen(true)} type="button">
                {primaryAction.label}
              </button>
            ) : usesRetryDialog(primaryAction) ? (
              <button className={buttonClass(primaryAction.tone)} disabled={command.isPending} onClick={() => setRetryDialog(primaryAction)} type="button">
                {primaryAction.label}
              </button>
            ) : (
              <CommandButton command={command} input={primaryAction.input} tone={primaryAction.tone}>
                {primaryAction.label}
              </CommandButton>
            )
          ) : null}
          {overflowExtraItems.length > 0 || overflowActions.length > 0 || pluginActions.length > 0 ? (
            <HeaderActionsMenu
              actions={overflowActions}
              command={command}
              dataTourFeedback={canGiveFeedback}
              extraItems={overflowExtraItems}
              pluginActions={pluginActions}
              onActionClick={handleActionClick}
            />
          ) : null}
        </div>
      </div>
      {approveAction ? <JobShortcut description={approveAction.label} group={shortcutGroup} keys="alt+a" onTrigger={triggerApproveShortcut} /> : null}
      {unapproveAction ? (
        <JobShortcut description={unapproveAction.label} group={shortcutGroup} keys="alt+u" onTrigger={() => command.mutate(unapproveAction.input)} />
      ) : null}
      {retryAction ? (
        <JobShortcut
          description={retryAction.label}
          group={shortcutGroup}
          keys="alt+r"
          onTrigger={() => {
            if (usesRetryDialog(retryAction)) setRetryDialog(retryAction)
            else command.mutate({ ...retryAction.input, confirm: t("confirm_retry_shortcut") })
          }}
        />
      ) : null}
      {cancelAction ? (
        <JobShortcut description={cancelAction.label} group={shortcutGroup} keys="alt+x" onTrigger={() => command.mutate(cancelAction.input)} />
      ) : null}
      {stopLandingAction ? (
        <JobShortcut description={stopLandingAction.label} group={shortcutGroup} keys="alt+s" onTrigger={() => command.mutate(stopLandingAction.input)} />
      ) : null}
      {reopenAction ? (
        <JobShortcut
          description={reopenAction.label}
          group={shortcutGroup}
          keys="alt+o"
          onTrigger={() => command.mutate({ ...reopenAction.input, confirm: t("confirm_reopen_shortcut") })}
        />
      ) : null}
      {pinAction ? <JobShortcut description={pinAction.label} group={shortcutGroup} keys="alt+p" onTrigger={() => command.mutate(pinAction.input)} /> : null}
      {retryDialog ? (
        <RetryFeedbackDialog
          command={command}
          initialFeedback={fromSource ? "" : guidance.initialFeedback}
          input={retryDialog.input as RetryPostInput}
          onClose={() => setRetryDialog(null)}
          payload={payload}
          showProvider={!fromSource}
          required={fromSource ? guidanceRequired : guidance.required}
          description={fromSource ? t(guidanceRequired ? "retry_source_required" : "retry_source_description") : undefined}
          submitLabel={fromSource ? retryDialog.label : undefined}
        />
      ) : null}
      {placementConfirmationOpen && payload.job.placement_recommendation ? (
        <PlacementConfirmationModal
          command={command}
          onClose={() => setPlacementConfirmationOpen(false)}
          path={payload.paths.app_accept_triage_path!}
          recommendation={payload.job.placement_recommendation}
        />
      ) : null}
      {placementOverrideOpen && payload.job.planned_execution_override && payload.paths.app_override_planned_execution_path ? (
        <PlacementOverrideModal
          command={command}
          job={payload.job}
          onClose={() => setPlacementOverrideOpen(false)}
          path={payload.paths.app_override_planned_execution_path}
        />
      ) : null}
    </>
  )
}

export function PlacementOverrideModal({
  command,
  job,
  onClose,
  path
}: {
  command: ReturnType<typeof useJobCommand>
  job: JobDetailPayload["job"]
  onClose: () => void
  path: string
}) {
  const { t } = useT("jobs")
  const details = job.planned_execution_override!
  const [profile, setProfile] = useState(details.current_profile || details.profiles[0]?.name || "linux")
  const [reason, setReason] = useState("")
  const selected = details.profiles.find((item) => item.name === profile)
  const current = Object.entries(job.planned_execution?.capabilities || {})
    .map(([key, values]) => `${key}: ${values?.join(", ")}`)
    .join(" · ")
  const replacement = Object.entries(selected?.capabilities || {})
    .map(([key, values]) => `${key}: ${values.join(", ")}`)
    .join(" · ")
  const available = details.worker_availability[profile]

  return (
    <Modal label={t("override_placement")} onClose={onClose} open>
      <form
        className="space-y-4 p-5"
        onSubmit={(event) => {
          event.preventDefault()
          command.mutate({ method: "post", path, body: { profile, reason: reason.trim(), entity_revision: job.entity_revision } }, { onSuccess: onClose })
        }}
      >
        <h2 className="text-base font-semibold text-text-primary">{t("override_placement")}</h2>
        <p className="text-sm text-text-secondary">{t("placement_before_after", { before: current, after: replacement })}</p>
        <p className="text-xs text-text-secondary">{t("placement_current_provenance", { source: job.planned_execution?.source || "unknown" })}</p>
        <Select
          aria-label={t("placement_profile")}
          disabled={!details.eligible || command.isPending}
          onChange={(event) => setProfile(event.target.value)}
          value={profile}
        >
          {details.profiles.map((item) => (
            <option key={item.name} value={item.name}>
              {item.label}
            </option>
          ))}
        </Select>
        <p className="text-xs text-text-secondary">
          {available == null ? t("placement_worker_unknown") : available ? t("placement_worker_available") : t("placement_worker_unavailable")}
        </p>
        {details.latest_audit ? <p className="text-xs text-text-secondary">{t("placement_latest_audit", details.latest_audit)}</p> : null}
        {!details.eligible ? (
          <p className="text-sm text-red-700 dark:text-red-300" role="alert">
            {details.refusal_reason}
          </p>
        ) : null}
        <textarea
          aria-label={t("placement_audit_reason")}
          className="w-full rounded border border-border bg-surface px-3 py-2 text-sm text-text-primary"
          disabled={!details.eligible || command.isPending}
          onChange={(event) => setReason(event.target.value)}
          placeholder={t("placement_audit_reason")}
          rows={2}
          value={reason}
        />
        <div className="flex justify-end gap-2">
          <Button onClick={onClose} variant="secondary">
            {t("cancel")}
          </Button>
          <Button disabled={!details.eligible || !reason.trim() || command.isPending} type="submit" variant="primary">
            {t("confirm_placement_override")}
          </Button>
        </div>
      </form>
    </Modal>
  )
}

export function PlacementConfirmationModal({
  command,
  onClose,
  path,
  recommendation
}: {
  command: ReturnType<typeof useJobCommand>
  onClose: () => void
  path: string
  recommendation: NonNullable<JobDetailPayload["job"]["placement_recommendation"]>
}) {
  const { t } = useT("jobs")
  const capabilities = Object.entries(recommendation.capabilities)
    .map(([dimension, values]) => `${dimension}: ${values.join(", ")}`)
    .join(" · ")
  const availability =
    recommendation.compatible_worker_available == null
      ? t("placement_worker_unknown")
      : recommendation.compatible_worker_available
        ? t("placement_worker_available")
        : t("placement_worker_unavailable")

  function accept(decision: "suggested" | "linux") {
    command.mutate({ method: "post", path, body: { placement_decision: decision } }, { onSuccess: () => onClose() })
  }

  return (
    <Modal label={t("placement_confirmation_title")} onClose={onClose} open>
      <div className="space-y-4 p-5">
        <div>
          <h2 className="text-base font-semibold text-gray-900 dark:text-gray-100">{t("placement_confirmation_title")}</h2>
          <p className="mt-2 text-sm text-gray-700 dark:text-gray-300">{recommendation.label}</p>
          <p className="mt-1 font-mono text-xs text-gray-600 dark:text-gray-400">{capabilities}</p>
        </div>
        {recommendation.explanation ? <p className="text-sm text-gray-700 dark:text-gray-300">{recommendation.explanation}</p> : null}
        <p className="text-sm text-gray-700 dark:text-gray-300">{availability}</p>
        <div className="flex flex-wrap justify-end gap-2">
          <Button disabled={command.isPending} onClick={onClose} variant="secondary">
            {t("cancel")}
          </Button>
          <Button disabled={command.isPending} onClick={() => accept("linux")} variant="secondary">
            {t("accept_using_linux")}
          </Button>
          <Button disabled={command.isPending} onClick={() => accept("suggested")} variant="primary">
            {t("accept_suggested_placement")}
          </Button>
        </div>
      </div>
    </Modal>
  )
}

// Registers one header-action keyboard shortcut for as long as the caller
// mounts it. Defined at module scope (not inline in HeaderActions) so it
// keeps a stable component identity across HeaderActions re-renders --
// otherwise every re-render would remount it and needlessly re-register the
// shortcut. Rendering it conditionally (only when the corresponding action
// is available) is what makes an unavailable shortcut a true no-op: it is
// never registered in the first place, not merely gated inside the handler.
function JobShortcut({ description, group, keys, onTrigger }: { description: string; group: string; keys: string; onTrigger: () => void }) {
  useShortcut(keys, onTrigger, { description, group })
  return null
}

// Combined "Give feedback" panel: offers submitting feedback directly and/or
// opening the Job in Coding Mode with that same feedback as the first prompt,
// whichever of the two the current Job state actually allows -- plus Cancel.
export function JobFeedbackPanel({
  canGiveFeedback,
  canOpenInCodingMode,
  codingModeBlockedReason,
  codingModeError,
  feedbackError,
  isCodingModePending,
  isFeedbackPending,
  onCancel,
  onSubmitFeedback,
  onSubmitToCodingMode
}: {
  canGiveFeedback: boolean
  canOpenInCodingMode: boolean
  codingModeBlockedReason?: string | null
  codingModeError: Error | null
  feedbackError: Error | null
  isCodingModePending: boolean
  isFeedbackPending: boolean
  onCancel: () => void
  onSubmitFeedback: (body: string) => void
  onSubmitToCodingMode: (body: string) => void
}) {
  const { t } = useT("jobs")
  const [body, setBody] = useState("")
  const trimmedBody = body.trim()
  const isPending = isFeedbackPending || isCodingModePending

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (!trimmedBody || isPending || !canGiveFeedback) return

    onSubmitFeedback(trimmedBody)
  }

  function submitOnShortcut(event: KeyboardEvent<HTMLFormElement>) {
    if (isPending || event.key !== "Enter" || (!event.metaKey && !event.ctrlKey)) return

    event.preventDefault()
    event.currentTarget.requestSubmit()
  }

  return (
    <section aria-labelledby="job-feedback-title" className="rounded border border-brand/30 bg-brand/10 p-4">
      <form className="space-y-3" onKeyDown={submitOnShortcut} onSubmit={submit}>
        <h2 className="text-sm font-semibold text-gray-900 dark:text-gray-100" id="job-feedback-title">
          {t("feedback_panel_title")}
        </h2>
        <textarea
          className="w-full rounded border border-gray-300 bg-white px-3 py-2 text-sm text-gray-900 shadow-sm focus:outline-brand dark:border-gray-700 dark:bg-gray-950 dark:text-gray-100"
          disabled={isPending}
          onChange={(event) => setBody(event.target.value)}
          placeholder={t("feedback_placeholder")}
          rows={4}
          value={body}
        />
        {canOpenInCodingMode ? <p className="text-sm text-gray-600 dark:text-gray-300">{t("request_changes_coding_mode_panel_description")}</p> : null}
        {!canOpenInCodingMode && codingModeBlockedReason ? <p className="text-xs text-gray-600 dark:text-gray-400">{codingModeBlockedReason}</p> : null}
        {feedbackError ? (
          <p className="text-sm text-red-700 dark:text-red-300" role="alert">
            {errorMessage(feedbackError, t("feedback_error"))}
          </p>
        ) : null}
        {codingModeError ? (
          <p className="text-sm text-red-700 dark:text-red-300" role="alert">
            {errorMessage(codingModeError, t("request_changes_error"))}
          </p>
        ) : null}
        <div className="flex flex-wrap justify-end gap-2">
          <Button disabled={isPending} onClick={onCancel} variant="secondary">
            {t("cancel")}
          </Button>
          {canOpenInCodingMode ? (
            <Button disabled={isPending || !trimmedBody} onClick={() => onSubmitToCodingMode(trimmedBody)} variant="secondary">
              {isCodingModePending ? t("submitting") : t("submit_request_changes_in_coding_mode")}
            </Button>
          ) : null}
          {canGiveFeedback ? (
            <Button disabled={isPending || !trimmedBody} type="submit" variant="primary">
              {isFeedbackPending ? t("submitting") : t("submit_feedback")}
            </Button>
          ) : null}
        </div>
      </form>
    </section>
  )
}

export function headerActions(payload: JobDetailPayload, t: ReturnType<typeof useT>["t"]): HeaderAction[] {
  const actions = payload.actions
  const paths = payload.paths
  const available: HeaderAction[] = []
  const failedStepAction = failedStepHeaderAction(payload)

  if (actions.can_start) available.push({ key: "start", label: t("start_run"), input: { method: "post", path: paths.app_start_path }, tone: "primary" })
  if (actions.can_release_from_backlog)
    available.push({
      key: "release_from_backlog",
      label: t("release_from_backlog"),
      input: { method: "post", path: paths.app_release_from_backlog_path },
      tone: "primary"
    })
  if (actions.can_move_to_backlog && paths.app_move_to_backlog_path)
    available.push({ key: "move_to_backlog", label: t("move_to_backlog"), input: { method: "post", path: paths.app_move_to_backlog_path }, tone: "secondary" })
  // Shown only while the classifier could not place the Job, which is the one
  // triage state that waits on a person rather than on Syrus.
  if (actions.can_accept_triage && paths.app_accept_triage_path)
    available.push({ key: "accept_triage", label: t("accept_triage"), input: { method: "post", path: paths.app_accept_triage_path }, tone: "success" })
  if (actions.can_reject_triage && paths.app_reject_triage_path)
    available.push({
      key: "reject_triage",
      label: t("reject_triage"),
      input: { method: "post", path: paths.app_reject_triage_path, confirm: t("confirm_reject_triage") },
      tone: "danger"
    })
  if (actions.can_poll_feedback)
    available.push({ key: "poll_feedback", label: t("check_feedback"), input: { method: "post", path: paths.app_poll_feedback_path }, tone: "secondary" })
  if (actions.can_recheck_pr_checks && paths.app_recheck_pr_checks_path)
    available.push({
      key: "recheck_pr_checks",
      label: t("recheck_pr_checks"),
      input: { method: "post", path: paths.app_recheck_pr_checks_path },
      tone: "secondary"
    })
  if (actions.can_rebase) {
    available.push({
      key: "rebase",
      label: t("rebase_now"),
      input: {
        method: "post",
        path: paths.app_rebase_path,
        confirm: payload.job.any_active_run ? t("confirm_rebase_cancels_running") : undefined
      },
      tone: "secondary"
    })
  }
  if (actions.can_check_mergeability)
    available.push({
      key: "check_mergeability",
      label: t("check_mergeability"),
      input: { method: "post", path: paths.app_check_mergeability_path },
      tone: "secondary"
    })
  if (actions.can_send_job_upstream) {
    available.push({
      key: "send_job_upstream",
      label: t("send_upstream"),
      input: { method: "post", path: paths.app_ref_movement_actions_path, body: { action_name: "send_job_upstream" } },
      tone: "secondary"
    })
  }
  if (actions.can_retry_pr_ingestion)
    available.push({
      key: "retry_pr_ingestion",
      label: t("retry_pr_ingestion"),
      input: { method: "post", path: paths.app_retry_pr_ingestion_path, confirm: t("confirm_retry_pr_ingestion") },
      tone: "primary"
    })
  if (actions.can_run_visual_review)
    available.push({
      key: "run_visual_review",
      label: t("run_visual_review"),
      input: { method: "post", path: paths.app_visual_review_path },
      tone: "secondary"
    })
  if (actions.can_run_visual_diff)
    available.push({ key: "run_visual_diff", label: t("run_visual_diff"), input: { method: "post", path: paths.app_visual_diff_path }, tone: "secondary" })
  if (failedStepAction)
    available.push({
      key: "retry_failed_step",
      label: failedStepAction.label,
      input: { method: "post", path: failedStepAction.path, body: failedStepAction.body },
      tone: "primary"
    })
  if (actions.can_write) {
    for (const option of actions.agent_retries ?? []) {
      available.push({ key: option.choice, label: option.label, input: { method: "post", path: option.path }, tone: "secondary" })
    }
  }
  if (actions.rerun_graders_action)
    available.push({
      key: "rerun_graders",
      label: actions.rerun_graders_action.label,
      input: { method: "post", path: actions.rerun_graders_action.path },
      tone: "secondary"
    })
  if (actions.retry_from_source_action)
    available.push({
      key: "retry_from_source",
      label: actions.retry_from_source_action.label,
      input: { method: "post", path: actions.retry_from_source_action.path },
      tone: "secondary"
    })
  if (actions.retry_implementation_action)
    available.push({
      key: "retry_with",
      label: t("retry_with"),
      input: { method: "post", path: actions.retry_implementation_action.path, body: actions.retry_implementation_action.body },
      tone: actions.retry_failed_step_action ? "secondary" : "primary"
    })
  if (actions.can_restart)
    available.push({
      key: "restart",
      label: t("start_over"),
      input: { method: "post", path: paths.app_restart_path, confirm: t("confirm_start_over") },
      tone: "secondary"
    })
  if (actions.reset_job_action) {
    const destroys = actions.reset_job_action.destroys || {}
    const discards = [
      destroys.open_pr_number ? t("reset_job_pr", { number: destroys.open_pr_number }) : null,
      destroys.branch ? t("reset_job_branch", { branch: destroys.branch }) : null,
      destroys.checkpoints ? t("reset_job_checkpoints", { count: destroys.checkpoints }) : null,
      destroys.active_workflows?.length ? t("reset_job_workflows", { count: destroys.active_workflows.length }) : null
    ].filter(Boolean)
    available.push({
      key: "reset_job",
      label: t("reset_job"),
      input: {
        method: "post",
        path: actions.reset_job_action.path,
        confirm: [t("confirm_reset_job"), discards.length ? discards.map((discard) => `• ${discard}`).join("\n") : null, t("confirm_reset_job_kept")]
          .filter(Boolean)
          .join("\n\n")
      },
      tone: "secondary"
    })
  }
  if (actions.can_approve && payload.job.summary_state.toLowerCase() === "implemented")
    available.push({
      key: "approve",
      label: payload.job.landing_failure_reason ? t("reapprove") : t("approve"),
      input: { method: "post", path: paths.app_approve_path, body: { expected_revision: payload.job.entity_revision } },
      tone: "success"
    })
  if (actions.can_unapprove)
    available.push({
      key: "unapprove",
      label: t("unapprove"),
      input: { method: "post", path: paths.app_unapprove_path, confirm: t("confirm_unapprove") },
      tone: "secondary"
    })
  if (actions.can_close_investigation)
    available.push({
      key: "close_investigation",
      label: t("close_investigation"),
      input: { method: "post", path: paths.app_close_investigation_path, confirm: t("confirm_close_investigation") },
      tone: "success"
    })
  if (actions.can_open_in_local_mode)
    available.push({
      key: "open_in_local_mode",
      label: t("open_in_local_mode"),
      input: { method: "post", path: paths.app_open_in_local_mode_path },
      tone: "secondary"
    })
  if (actions.can_cancel_local_mode)
    available.push({
      key: "cancel_local_mode",
      label: t("cancel_local_mode"),
      input: { method: "post", path: paths.app_cancel_local_mode_path, confirm: t("confirm_cancel_local_mode") },
      tone: "danger"
    })
  if (actions.can_stop_landing)
    available.push({
      key: "stop_landing",
      label: t("stop_landing"),
      input: { method: "post", path: paths.app_stop_landing_path, confirm: t("confirm_stop_landing") },
      tone: "danger"
    })
  if (actions.can_cancel) {
    const backlogged = payload.job.state === "backlog"
    available.push({
      key: "cancel",
      label: backlogged ? t("remove_from_backlog") : t("cancel"),
      input: { method: "post", path: paths.app_cancel_path, confirm: backlogged ? t("confirm_remove_from_backlog") : t("confirm_cancel") },
      tone: "danger"
    })
  }
  if (actions.can_manage_execution && actions.recovery_decision && actions.repair_availability?.abandon?.available)
    available.push({
      key: "abandon",
      label: t("repair_abandon"),
      input: { method: "post", path: `/api/v1/app/jobs/${payload.job.id}/repair`, body: { operation: "abandon" }, confirm: t("repair_abandon_confirm") },
      tone: "danger"
    })
  if (actions.can_reopen) available.push({ key: "reopen", label: t("reopen"), input: { method: "post", path: paths.app_reopen_path }, tone: "success" })
  if (actions.can_mark_valid)
    available.push({ key: "mark_valid", label: t("mark_valid"), input: { method: "post", path: paths.app_mark_valid_path }, tone: "secondary" })
  if (actions.can_open_in_coding_mode)
    available.push({
      key: "open_in_coding_mode",
      label: t("open_in_coding_mode"),
      input: { method: "post", path: paths.app_open_in_coding_mode_path },
      tone: "secondary"
    })
  available.push({
    key: "pin",
    label: payload.pinned ? t("unpin") : t("pin"),
    input: payload.pinned ? { method: "delete", path: paths.app_pin_path } : { method: "post", path: paths.app_pin_path },
    tone: "secondary"
  })

  return available
}

function orderOverflowHeaderActions(actions: HeaderAction[]) {
  return actions
    .map((action, index) => ({ action, index }))
    .sort((left, right) => {
      const leftRank = headerActionRank(left.action.key)
      const rightRank = headerActionRank(right.action.key)
      if (leftRank !== rightRank) return leftRank - rightRank
      return left.index - right.index
    })
    .map(({ action }) => action)
}

function headerActionRank(key: string) {
  return HEADER_ACTION_ORDER[key] ?? 800
}

function primaryHeaderActionKeys(payload: JobDetailPayload, actions: HeaderAction[]) {
  const availableKeys = new Set(actions.map((action) => action.key))
  const jobState = payload.job.summary_state.toLowerCase()
  const keys: string[] = []

  // Only one action stays on the header itself -- the single most important
  // one for this Job's current state -- everything else moves into the
  // "..." overflow menu. Each branch below is a priority-ordered candidate
  // list; add() stops taking once a key lands, so it doubles as "pick the
  // first available of these" fallback selection.
  function add(key: string) {
    if (availableKeys.has(key) && keys.length < 1) keys.push(key)
  }

  if (jobState === "landing") {
    add("stop_landing")
  } else if (payload.job.any_active_run || jobState === "running") {
    add("cancel")
  } else if (jobState === "coding") {
    add("cancel_local_mode")
  } else if (availableKeys.has("retry_failed_step")) {
    add("retry_failed_step")
  } else if (availableKeys.has("rerun_graders")) {
    add("rerun_graders")
  } else if (availableKeys.has("retry_from_source")) {
    add("retry_from_source")
  } else if (availableKeys.has("approve")) {
    add("approve")
  } else if (availableKeys.has("close_investigation")) {
    add("close_investigation")
  } else if (jobState === "failed" && payload.job.kind === "external_pr") {
    add("retry_pr_ingestion")
    add("restart")
  } else if (jobState === "failed") {
    add("retry_failed_step")
    add("retry_with")
    add("restart")
  } else if (jobState === "no_change_needed") {
    add("cancel")
  } else if (availableKeys.has("restart")) {
    // Closed infrastructure Jobs (main_grader/agent_insight) have no Reopen
    // path, so Start Over is their only recovery action once can_restart is
    // true outside the "failed" branches above.
    add("restart")
  } else if (availableKeys.has("reopen")) {
    add("reopen")
  } else if (availableKeys.has("retry_with")) {
    add("retry_with")
  } else if (availableKeys.has("accept_triage")) {
    // The only decision this Job is waiting on. reject_triage falls back
    // into the overflow menu alongside it.
    add("accept_triage")
  } else {
    add("release_from_backlog")
    add("move_to_backlog")
    add("start")
    add("mark_valid")
  }

  return keys
}

// w-56 in the menu's own className
const MENU_WIDTH_PX = 224

type MenuPosition = { top: number; left?: number; right?: number }

function HeaderActionsMenu({
  actions,
  command,
  dataTourFeedback,
  extraItems,
  pluginActions,
  onActionClick
}: {
  actions: HeaderAction[]
  command: ReturnType<typeof useJobCommand>
  dataTourFeedback?: boolean
  extraItems: OverflowExtraItem[]
  pluginActions: PluginLink[]
  onActionClick: (action: HeaderAction) => void
}) {
  const { t } = useT("jobs")
  const [open, setOpen] = useState(false)
  const [menuPosition, setMenuPosition] = useState<MenuPosition | null>(null)
  const buttonRef = useRef<HTMLButtonElement>(null)
  // The menu portals to document.body (see below), so its trigger button no
  // longer contains it in the DOM: exempt the button explicitly, or every
  // click on it would first register as an "outside" click and close it.
  const menuRef = useDismissiblePopup<HTMLDivElement>(open, () => closeMenu(), [buttonRef])

  function closeMenu() {
    setOpen(false)
    setMenuPosition(null)
  }

  function handleToggle() {
    if (open) {
      closeMenu()
      return
    }

    const rect = buttonRef.current?.getBoundingClientRect()
    if (rect) {
      setMenuPosition(
        rect.right - MENU_WIDTH_PX >= 0 ? { top: rect.bottom + 4, right: window.innerWidth - rect.right } : { top: rect.bottom + 4, left: rect.left }
      )
    }
    setOpen(true)
  }

  return (
    <>
      <Button
        aria-expanded={open}
        aria-haspopup="menu"
        aria-label={t("more_actions")}
        data-tour={dataTourFeedback ? "job-feedback" : undefined}
        disabled={command.isPending}
        onClick={handleToggle}
        ref={buttonRef}
        variant="secondary"
      >
        ⋯
      </Button>
      {open && menuPosition
        ? createPortal(
            // Rendered through a portal at a fixed viewport position (rather than
            // absolutely inside the header) so it always paints above ordinary
            // page content — like the review sidebar's sticky column, which
            // otherwise forms its own stacking context that can sit in front of
            // an absolutely-positioned descendant of the header. z-20 keeps it
            // consistent with other in-page dropdown menus, still under the
            // z-30+ modal/backdrop layers.
            <div className={actionMenuClass()} ref={menuRef} role="menu" style={menuPosition}>
              {extraItems.map((item) => (
                <button
                  className={menuButtonClass(item.tone)}
                  key={item.key}
                  onClick={() => {
                    closeMenu()
                    item.onSelect()
                  }}
                  role="menuitem"
                  type="button"
                >
                  {item.label}
                </button>
              ))}
              {pluginActions.map(({ label, path }) => (
                <Link className={menuButtonClass("secondary")} key={path} onClick={closeMenu} role="menuitem" to={path}>
                  {label}
                </Link>
              ))}
              {actions.map((action) => (
                <button
                  className={menuButtonClass(action.tone)}
                  disabled={command.isPending}
                  key={action.key}
                  onClick={() => {
                    closeMenu()
                    onActionClick(action)
                  }}
                  role="menuitem"
                  type="button"
                >
                  {action.label}
                </button>
              ))}
            </div>,
            document.body
          )
        : null}
    </>
  )
}

export function RetryFeedbackDialog({
  command,
  description,
  initialFeedback = "",
  input,
  onClose,
  payload,
  showProvider = true,
  required = false,
  submitLabel
}: {
  command: ReturnType<typeof useJobCommand>
  description?: string
  initialFeedback?: string
  input: RetryPostInput
  onClose: () => void
  payload: JobDetailPayload
  showProvider?: boolean
  required?: boolean
  submitLabel?: string
}) {
  const { t } = useT("jobs")
  const defaultProvider = payload.job.agent_provider || ""
  const [provider, setProvider] = useState(defaultProvider)
  const [feedback, setFeedback] = useState(initialFeedback)
  const trimmedFeedback = feedback.trim()
  const providerOptions = retryProviderOptions(payload)

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (required && !trimmedFeedback) return

    const body = { ...(input.body as Record<string, unknown> | undefined) }
    if (body.answer_question) {
      delete body.answer_question
      body.answers = [trimmedFeedback]
    }
    if (provider && provider !== defaultProvider) body.agent_provider = provider
    if (trimmedFeedback && !body.answers) body.retry_context = trimmedFeedback
    command.mutate({ ...input, method: "post", body }, { onSuccess: onClose })
  }

  function submitOnShortcut(event: KeyboardEvent<HTMLFormElement>) {
    if (command.isPending || event.key !== "Enter" || (!event.metaKey && !event.ctrlKey)) return

    event.preventDefault()
    event.currentTarget.requestSubmit()
  }

  return (
    <div className="fixed inset-0 z-30 flex items-center justify-center bg-gray-900/40 p-4" role="presentation">
      <section
        aria-labelledby="retry-feedback-title"
        className="w-full max-w-lg rounded border border-gray-200 bg-white p-4 shadow-xl dark:border-gray-700 dark:bg-gray-900"
        role="dialog"
        aria-modal="true"
      >
        <div className="flex items-start justify-between gap-3">
          <div>
            <h2 className="text-base font-semibold text-gray-900 dark:text-gray-100" id="retry-feedback-title">
              {t("retry_feedback_title")}
            </h2>
            <p className="mt-1 text-sm text-gray-500 dark:text-gray-400">
              {description ?? t(required ? "retry_feedback_description_required" : "retry_feedback_description")}
            </p>
          </div>
          <button
            aria-label={t("close_retry_feedback")}
            className="inline-flex h-8 w-8 items-center justify-center rounded text-gray-500 hover:bg-gray-100 hover:text-gray-700 dark:text-gray-400 dark:hover:bg-gray-800 dark:hover:text-gray-200"
            disabled={command.isPending}
            onClick={onClose}
            type="button"
          >
            <CloseIcon className="h-4 w-4" />
          </button>
        </div>
        <form className="mt-4 space-y-3" onKeyDown={submitOnShortcut} onSubmit={submit}>
          {showProvider ? (
            <>
              <label className="block text-sm font-medium text-text-secondary" htmlFor="retry-provider">
                {t("retry_provider_label")}
              </label>
              <Select disabled={command.isPending} id="retry-provider" onChange={(event) => setProvider(event.target.value)} value={provider}>
                {providerOptions.map((option) => (
                  <option key={option.value} value={option.value}>
                    {option.label}
                  </option>
                ))}
              </Select>
            </>
          ) : null}
          <label className="block text-sm font-medium text-text-secondary" htmlFor="retry-feedback-text">
            {t("retry_feedback_label")}
          </label>
          <textarea
            autoFocus
            className="min-h-36 w-full rounded border border-border bg-surface px-3 py-2 text-sm text-text-primary shadow-sm focus:outline-brand"
            id="retry-feedback-text"
            onChange={(event) => setFeedback(event.target.value)}
            placeholder={t("retry_feedback_placeholder")}
            required={required}
            value={feedback}
          />
          <div className="flex flex-wrap justify-end gap-2">
            <Button disabled={command.isPending} onClick={onClose} variant="secondary">
              {t("cancel")}
            </Button>
            <Button disabled={command.isPending || (required && !trimmedFeedback)} type="submit" variant="primary">
              {command.isPending ? t("retrying") : submitLabel || t("retry")}
            </Button>
          </div>
        </form>
      </section>
    </div>
  )
}

function agentProviderLabel(payload: JobDetailPayload, provider: string) {
  return payload.job.job_provider_setting_options?.find((option) => option.value === provider)?.label || provider
}

function retryProviderOptions(payload: JobDetailPayload) {
  const providers = [payload.job.agent_provider, ...payload.actions.retry_agent_options].filter((provider): provider is string => Boolean(provider))
  return Array.from(new Set(providers)).map((provider) => ({
    value: provider,
    label: agentProviderLabel(payload, provider)
  }))
}
