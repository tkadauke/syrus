import { toolStatus, type ToolStatus, ToolStatusPill, toolStatusLabel } from "./toolWorkStatus"
import { isPlainObject, type ToolCardContext } from "@app/pluginToolCards"
import { MarkdownPreview } from "./toolCardMarkdown"
import { CardShell, displayValue, EmptyState, EntityReference, Row } from "./toolCardUi"
import { useT } from "../../hooks/useT"
import i18n from "../../i18n"

// Shared presentation for the Local Mode job-lifecycle tool family
// (open_in_local_mode, open_in_coding_mode, cancel_local_mode,
// create_coding_job). All four return a `job_id`/`job_state`/`message` outcome,
// with `branch_name`/`repository_slug` present only where the underlying
// tool actually resolves them; `tool_cards/<name>.tsx` files are thin
// re-exports. Lives outside `tool_cards/` for the same reason as
// toolCardUi.tsx / pendingActionToolCard.tsx.
export type LocalModeJobOutcome = {
  jobId: string
  status: ToolStatus
  message: string | null
  branchName: string | null
  checkoutBranch: string | null
  repositorySlug: string | null
}

export type LocalModeJobOutcomeModel = {
  result: LocalModeJobOutcome | null
  requestedJobId: string | null
  error: string | null
}

export type CreateCodingJobRequest = {
  title: string | null
  body: string | null
  repositoryId: string | null
}

export type CodingCheckoutSnapshot = Record<string, unknown>

export type CancelCodingCheckoutOutcome = {
  canceled: boolean
  repositoryId: string | null
  repositorySlug: string
  releasedJob: {
    id: string
    slug: string | null
    status: ToolStatus
    branchName: string | null
  } | null
  before: CodingCheckoutSnapshot | null
  after: CodingCheckoutSnapshot | null
  message: string | null
}

export function parseLocalModeJobOutcome(value: unknown): LocalModeJobOutcome | null {
  if (!isPlainObject(value)) return null

  const releasedJob = isPlainObject(value.released_job) ? value.released_job : null
  const jobId = displayValue(value.job_id) || displayValue(releasedJob?.id)
  const jobState = displayValue(value.job_state) || displayValue(releasedJob?.state)
  if (!jobId || !jobState) return null

  return {
    jobId,
    status: toolStatus("job", value.job_state ? value : (releasedJob ?? value), jobState),
    message: displayValue(value.message),
    branchName: displayValue(value.branch_name) || displayValue(releasedJob?.branch_name),
    checkoutBranch: displayValue(value.checkout_branch),
    repositorySlug: displayValue(value.repository_slug)
  }
}

export function parseCancelCodingCheckoutOutcome(value: unknown): CancelCodingCheckoutOutcome | null {
  if (!isPlainObject(value) || value.canceled !== true) return null

  const repositorySlug = displayValue(value.repository_slug)
  if (!repositorySlug) return null

  const releasedJobValue = isPlainObject(value.released_job) ? value.released_job : null
  const releasedJobId = displayValue(releasedJobValue?.id)
  const releasedJobState = displayValue(releasedJobValue?.state)
  const releasedJob =
    releasedJobId && releasedJobState
      ? {
          id: releasedJobId,
          slug: displayValue(releasedJobValue?.slug),
          status: toolStatus("job", releasedJobValue!, releasedJobState),
          branchName: displayValue(releasedJobValue?.branch_name)
        }
      : null

  return {
    canceled: true,
    repositoryId: displayValue(value.repository_id),
    repositorySlug,
    releasedJob,
    before: isPlainObject(value.before) ? value.before : null,
    after: isPlainObject(value.after) ? value.after : null,
    message: displayValue(value.message)
  }
}

export function localModeJobOutcomeSummary(result: LocalModeJobOutcome): string {
  return result.message || `JOB-${result.jobId} (${toolStatusLabel(result.status)})`
}

export function localModeJobOutcomeModel(context: ToolCardContext): LocalModeJobOutcomeModel {
  const result = parseLocalModeJobOutcome(context.parsedResult)
  const requestedJobId = displayValue(context.input?.job_id)
  return {
    result,
    requestedJobId,
    error: context.resultError ? displayValue(context.resultBody) || i18n.t("chat:shared.job_operation_failed") : null
  }
}

export function createCodingJobRequest(context: ToolCardContext): CreateCodingJobRequest {
  return {
    title: displayValue(context.input?.title),
    body: displayValue(context.input?.body),
    repositoryId: displayValue(context.input?.repository_id)
  }
}

export function LocalModeJobOutcomeEmptyCard({ jobId }: { jobId: string | null }) {
  const { t } = useT("chat")
  return (
    <EmptyState>
      {t("shared.no_job_outcome")}
      {jobId ? (
        <>
          {" "}
          for <EntityReference id={jobId} kind="job" />
        </>
      ) : null}
      .
    </EmptyState>
  )
}

function LocalModeJobOutcomeDetails({ result, showRepository = true }: { result: LocalModeJobOutcome; showRepository?: boolean }) {
  const { t } = useT("chat")
  return (
    <>
      <div className="flex flex-wrap items-center gap-2">
        <EntityReference id={result.jobId} kind="job" />
        <ToolStatusPill status={result.status} />
        {showRepository && result.repositorySlug ? (
          <EntityReference
            href={`https://github.com/${result.repositorySlug}`}
            kind="repository"
            repositorySlug={result.repositorySlug}
            slug={result.repositorySlug}
          />
        ) : null}
      </div>
      {result.branchName || result.checkoutBranch ? (
        <dl className="grid gap-1 sm:grid-cols-2">
          {result.branchName ? <Row copyable label={t("shared.branch")} value={result.branchName} wrap /> : null}
          {result.checkoutBranch ? <Row copyable label={t("shared.checkout_branch")} value={result.checkoutBranch} wrap /> : null}
        </dl>
      ) : null}
      {result.message ? <MarkdownPreview text={result.message} title={t("shared.outcome")} /> : null}
    </>
  )
}

export function LocalModeJobOutcomeCard({ result }: { result: LocalModeJobOutcome }) {
  return (
    <CardShell>
      <LocalModeJobOutcomeDetails result={result} />
    </CardShell>
  )
}

export function CreateCodingJobOutcomeCard({ context }: { context: ToolCardContext }) {
  const { t } = useT("chat")
  const model = localModeJobOutcomeModel(context)
  const request = createCodingJobRequest(context)
  const repositorySlug = model.result?.repositorySlug

  return (
    <CardShell>
      {request.title ? <h3 className="break-words text-sm font-semibold text-text-primary">{request.title}</h3> : null}
      {request.repositoryId || repositorySlug ? (
        <div className="grid min-w-0 gap-1 sm:grid-cols-2">
          <div className="min-w-0">
            <div className="text-xs font-medium text-text-muted">{t("shared.repository")}</div>
            <EntityReference
              href={!request.repositoryId && repositorySlug ? `https://github.com/${repositorySlug}` : null}
              kind="repository"
              label={repositorySlug || (request.repositoryId ? t("shared.repository_with_id", { id: request.repositoryId }) : null)}
              repositoryId={request.repositoryId}
              repositorySlug={repositorySlug}
            />
          </div>
          {request.repositoryId ? <Row label={t("shared.repository_id")} value={request.repositoryId} /> : null}
        </div>
      ) : null}
      {request.body ? <MarkdownPreview text={request.body} title={t("shared.description")} /> : null}
      {model.error ? <EmptyState>{model.error}</EmptyState> : null}
      {model.result ? <LocalModeJobOutcomeDetails result={model.result} showRepository={false} /> : null}
      {!model.error && !model.result ? <LocalModeJobOutcomeEmptyCard jobId={null} /> : null}
    </CardShell>
  )
}

export function LocalModeJobOutcomeToolCard({ context }: { context: ToolCardContext }) {
  const model = localModeJobOutcomeModel(context)
  if (model.error) return <EmptyState>{model.error}</EmptyState>
  if (!model.result) return <LocalModeJobOutcomeEmptyCard jobId={model.requestedJobId} />
  return <LocalModeJobOutcomeCard result={model.result} />
}
