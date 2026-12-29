import { toolStatus, type ToolStatus, ToolStatusPill } from "./toolWorkStatus"
import { dependencyModeLabel } from "./proposalDisplay"
import { type ReactNode } from "react"
import type { ToolCardContext } from "../../pluginToolCards"
import { workerCapabilityEntries } from "../../lib/workerCapabilities"
import { MarkdownPreview } from "./toolCardMarkdown"
import { MediaPreviewShell } from "./mediaPreviewShell"
import { Badge, CardShell, displayValue, EntityReference, SectionLabel, StatePill } from "./toolCardUi"
import i18n from "../../i18n"

// Shared parsing/rendering for the core proposal tools (propose_job,
// propose_epic, list_proposals, delete_proposal) — the pending-action tool-card work.
// Lives outside tool_cards/ for the same reason as toolCardUi.tsx: the
// pluginToolCards.tsx directory glob treats every non-test .tsx under
// tool_cards/ as a card module and would warn about a missing default
// export. propose_epic_with_jobs has its own, differently-shaped payload
// (no title, a child_jobs list of proposals rather than a materialized
// result) and is handled by its own tool_cards/propose_epic_with_jobs.tsx.
export type MaterializedOutcome =
  | { kind: "job"; jobId: string; jobTitle: string | null; jobStatus: ToolStatus | null }
  | { kind: "epic"; epicId: string; childJobs: MaterializedChildJob[] }
  | { kind: "rejected"; reason: string }
  | null

type MaterializedChildJob = { jobId: string; title: string | null }

export type ProposalOutcome = {
  slug: string
  title: string | null
  body: string
  kind: string
  state: string
  labels: string[]
  repository: string | null
  repositoryId: string | null
  dependencies: string[]
  jobDependencyIds: string[]
  epicDependencyIds: string[]
  dependencyRequirements: DependencyRequirement[]
  targetEpicId: string | null
  targetEpicLabel: string | null
  insertionText: string | null
  investigation: boolean
  initialJobState: string | null
  providerSetting: string | null
  plannedExecutionText: string | null
  capabilitiesText: string | null
  goalProvenanceText: string | null
  proposerText: string | null
  media: ProposalMedia[]
  materialized: MaterializedOutcome
}

type DependencyRequirement = { jobId: string | null; target: string; mode: string; stage: string | null }
type ProposalMedia = {
  reference: string
  title: string
  detail: string
  kind: "image" | "snapshot" | "preview"
  src: string | null
  previewKind: "image" | "frame" | "metadata"
}

function plannedExecutionCapabilitiesText(plannedExecution: unknown) {
  if (!isPlainObject(plannedExecution)) return null
  const entries = workerCapabilityEntries(plannedExecution.capabilities)
  if (entries.length === 0) return null

  const byDimension = new Map<string, string[]>()
  entries.forEach((entry) => {
    byDimension.set(entry.dimension, [...(byDimension.get(entry.dimension) || []), entry.value])
  })
  return Array.from(byDimension.entries())
    .map(([dimension, values]) => `${dimension}: ${values.join(", ")}`)
    .join(" · ")
}

function parseMaterialized(value: unknown): MaterializedOutcome {
  if (!isPlainObject(value)) return null
  const kind = displayValue(value.kind)

  if (kind === "job") {
    const jobId = displayValue(value.job_id)
    return jobId
      ? { kind: "job", jobId, jobTitle: displayValue(value.job_title), jobStatus: value.job_state ? toolStatus("job", value, value.job_state) : null }
      : null
  }

  if (kind === "epic") {
    const epicId = displayValue(value.epic_id)
    if (!epicId) return null
    return { kind: "epic", epicId, childJobs: materializedChildJobs(value.child_jobs) }
  }

  if (kind === "rejected") {
    const reason = displayValue(value.reason)
    return reason ? { kind: "rejected", reason } : null
  }

  return null
}

function materializedChildJobs(value: unknown): MaterializedChildJob[] {
  if (!Array.isArray(value)) return []

  return value.flatMap((item) => {
    if (!isPlainObject(item)) return []
    const jobId = displayValue(item.job_id)
    if (!jobId) return []
    return [{ jobId, title: displayValue(item.title) }]
  })
}

function stringList(value: unknown): string[] {
  return Array.isArray(value) ? value.map(displayValue).filter((item): item is string => Boolean(item)) : []
}

function uniqueStrings(...values: unknown[]): string[] {
  return Array.from(new Set(values.flatMap(stringList)))
}

function dependencyRequirements(value: unknown): DependencyRequirement[] {
  if (!Array.isArray(value)) return []
  return value.flatMap((item) => {
    if (!isPlainObject(item)) return []
    const jobId = displayValue(item.job_id ?? item.depends_on_job_id)
    const slug = displayValue(item.proposal_slug ?? item.depends_on ?? item.slug)
    const target = jobId ? `JOB-${jobId}` : slug
    if (!target) return []
    return [{ jobId, target, mode: displayValue(item.satisfaction_mode) || "success", stage: displayValue(item.required_deployment_stage_name) }]
  })
}

function objectSummary(value: unknown): string | null {
  if (!isPlainObject(value) || Object.keys(value).length === 0) return null
  return Object.entries(value)
    .map(([key, entry]) => `${key.replace(/_/g, " ")}: ${isPlainObject(entry) ? JSON.stringify(entry) : (displayValue(entry) ?? "—")}`)
    .join(" · ")
}

function proposerText(value: unknown): string | null {
  if (!isPlainObject(value)) return null
  const label = displayValue(value.label)
  if (!label) return null
  const handle = displayValue(value.handle)
  return i18n.t("chat:proposal_authored_by", { name: label, handle: handle ? `@${handle}` : "" })
}

function proposalMedia(references: string[], presentation?: ToolCardContext["presentation"]): ProposalMedia[] {
  return references.map((reference) => {
    const [kind, rawId] = reference.split(":", 2)
    const id = Number(rawId)

    if (kind === "chat_image") {
      const image = presentation?.chatMedia?.chat_images.find((candidate) => candidate.id === id)
      const derivedSrc =
        presentation?.chatId && Number.isFinite(id) ? `/api/v1/app/chats/${encodeURIComponent(String(presentation.chatId))}/media/chat_images/${id}/file` : null
      return {
        reference,
        title: image?.title || image?.filename || reference,
        detail: image?.content_type || i18n.t("chat:chat_image"),
        kind: "image",
        src: image?.image_url || image?.file_path || derivedSrc,
        previewKind: image?.image_url || image?.file_path || derivedSrc ? "image" : "metadata"
      }
    }

    if (kind === "snapshot") {
      const snapshot = presentation?.chatMedia?.snapshots.find((candidate) => candidate.id === id)
      return {
        reference,
        title: snapshot?.name || reference,
        detail: snapshot ? i18n.t("chat:whiteboard_element_count", { count: snapshot.element_count }) : i18n.t("chat:whiteboard_snapshot"),
        kind: "snapshot",
        src: null,
        previewKind: "metadata"
      }
    }

    if (kind === "preview_panel_version") {
      const match = presentation?.previewPanels
        ?.flatMap((panel) => panel.versions.map((version) => ({ panel, version })))
        .find(({ version }) => version.id === id)
      const src = match ? `${match.panel.app_file_base_path}/${encodeURIComponent(match.version.entry_path)}?v=${match.version.id}&raw=1` : null
      return {
        reference,
        title: match?.panel.title || reference,
        detail: match ? i18n.t("chat:preview_path", { path: match.version.entry_path }) : i18n.t("chat:preview_mockup"),
        kind: "preview",
        src,
        previewKind: match?.version.entry_viewer_kind === "image" ? "image" : src ? "frame" : "metadata"
      }
    }

    return { reference, title: reference, detail: i18n.t("chat:media_attachment"), kind: "image", src: null, previewKind: "metadata" }
  })
}

export function parseProposalOutcome(
  value: unknown,
  rawInput?: Record<string, unknown>,
  presentation?: ToolCardContext["presentation"]
): ProposalOutcome | null {
  if (!isPlainObject(value)) return null
  const input = rawInput ?? {}
  const slug = displayValue(value.slug)
  const state = displayValue(value.state)
  if (!slug || !state) return null
  const repository = isPlainObject(value.repository) ? displayValue(value.repository.slug) : displayValue(value.repository ?? value.repository_slug)
  const targetEpic = isPlainObject(value.target_epic) ? value.target_epic : null

  return {
    slug,
    title: displayValue(value.title),
    body: displayValue(value.body) || displayValue(input.description) || "",
    kind: displayValue(value.kind) || "job",
    state,
    labels: stringList(value.labels),
    repository,
    repositoryId: displayValue(value.repository_id) || (isPlainObject(value.repository) ? displayValue(value.repository.id) : null),
    dependencies: uniqueStrings(value.dependencies, value.depends_on_proposal_slugs),
    jobDependencyIds: stringList(value.depends_on_job_ids ?? input.depends_on_job_ids),
    epicDependencyIds: stringList(value.depends_on_epic_ids ?? input.depends_on_epic_ids),
    dependencyRequirements: dependencyRequirements(value.dependency_requirements ?? input.dependency_requirements),
    targetEpicId: targetEpic ? displayValue(targetEpic.id ?? targetEpic.epic_id) : displayValue(value.target_epic_id ?? input.epic_id),
    targetEpicLabel: targetEpic ? displayValue(targetEpic.label ?? targetEpic.title ?? targetEpic.slug) : displayValue(value.target_epic_label),
    insertionText: parseInsertion(value.insertion),
    investigation: value.investigation === true,
    initialJobState: displayValue(value.initial_job_state) || (value.route_to_backlog === true ? "backlog" : null),
    providerSetting: displayValue(value.provider_setting) || displayValue(input.provider),
    plannedExecutionText: objectSummary(value.planned_execution ?? input.planned_execution),
    capabilitiesText: plannedExecutionCapabilitiesText(value.planned_execution ?? input.planned_execution),
    goalProvenanceText: objectSummary(value.goal_provenance),
    proposerText: proposerText(value.proposer),
    media: proposalMedia(stringList(input.media), presentation),
    materialized: parseMaterialized(value.materialized)
  }
}

function parseInsertion(value: unknown): string | null {
  if (!isPlainObject(value)) return null
  const afterId = displayValue(value.insert_after_job_id)
  const after = displayValue(value.insert_after_slug) || (afterId ? `JOB-${afterId}` : null)
  if (!after) return null
  const beforeId = displayValue(value.insert_before_job_id)
  const before = displayValue(value.insert_before_slug) || (beforeId ? `JOB-${beforeId}` : null)
  return before ? i18n.t("chat:insertion_position", { after, before }) : i18n.t("chat:insertion_position_tail", { after })
}

function humanizeKind(kind: string): string {
  return kind.includes("epic") ? i18n.t("chat:epic") : i18n.t("chat:job")
}

export function requirementSummaries(proposal: ProposalOutcome) {
  return proposal.dependencyRequirements.map(({ target, mode, stage }) => [target, dependencyModeLabel(mode), stage].filter(Boolean).join(" · "))
}

export function proposalOutcomeSummary(proposal: ProposalOutcome): string {
  const label = proposal.title || proposal.slug
  return [`${humanizeKind(proposal.kind)} proposal: ${label} (${proposal.state})`, ...requirementSummaries(proposal)].join(" · ")
}

export function MaterializedOutcomeDetail({ materialized }: { materialized: MaterializedOutcome }) {
  if (!materialized) return null

  if (materialized.kind === "job") {
    return (
      <div className="flex flex-wrap items-center gap-2 text-gray-700 dark:text-gray-300">
        <span>
          Materialized as <EntityReference id={materialized.jobId} kind="job" />
          {materialized.jobTitle ? ` · ${materialized.jobTitle}` : ""}
        </span>
        {materialized.jobStatus && <ToolStatusPill status={materialized.jobStatus} />}
      </div>
    )
  }

  if (materialized.kind === "epic") {
    return (
      <div className="min-w-0 text-gray-700 dark:text-gray-300">
        <div>
          Materialized as <EntityReference id={materialized.epicId} kind="epic" />
        </div>
        {materialized.childJobs.length > 0 ? (
          <div className="mt-2">
            <SectionLabel>{i18n.t("chat:child_job_count", { count: materialized.childJobs.length })}</SectionLabel>
            <ul className="mt-1 space-y-1">
              {materialized.childJobs.map((child) => (
                <li className="flex min-w-0 flex-wrap items-baseline gap-x-2 gap-y-1" key={child.jobId}>
                  <EntityReference id={child.jobId} kind="job" />
                  {child.title ? <span className="min-w-0 break-words [overflow-wrap:anywhere]">{child.title}</span> : null}
                </li>
              ))}
            </ul>
          </div>
        ) : null}
      </div>
    )
  }

  return <div className="text-gray-700 dark:text-gray-300">{i18n.t("chat:rejected_with_reason", { reason: materialized.reason.replace(/_/g, " ") })}</div>
}

function DetailValue({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="min-w-0">
      <SectionLabel>{label}</SectionLabel>
      <div className="break-words text-xs [overflow-wrap:anywhere]">{children}</div>
    </div>
  )
}

// Deliberately concise: this renders a tool call's *outcome* (state,
// dependencies, materialized result), not the full interactive proposal
// card (ProposalCards.tsx's ProposalCard), which already renders separately
// for the same chat_proposal item and owns edit/confirm/reject controls.
export function ProposalOutcomeCard({ proposal, onLinkClick }: { proposal: ProposalOutcome; onLinkClick?: ToolCardContext["onLinkClick"] }) {
  const hasDetails =
    proposal.repository ||
    proposal.targetEpicLabel ||
    proposal.targetEpicId ||
    proposal.insertionText ||
    proposal.dependencies.length > 0 ||
    proposal.jobDependencyIds.length > 0 ||
    proposal.epicDependencyIds.length > 0 ||
    proposal.dependencyRequirements.length > 0 ||
    proposal.investigation ||
    proposal.initialJobState ||
    proposal.providerSetting ||
    proposal.plannedExecutionText ||
    proposal.goalProvenanceText ||
    proposal.proposerText
  return (
    <CardShell>
      <div className="flex min-w-0 flex-wrap items-center gap-2">
        <Badge>{humanizeKind(proposal.kind)}</Badge>
        <StatePill state={proposal.state} />
        <EntityReference kind="proposal" slug={proposal.slug} />
      </div>
      {proposal.title ? <div className="min-w-0 break-words text-sm font-medium text-gray-900 dark:text-gray-100">{proposal.title}</div> : null}
      <MarkdownPreview
        emptyState={<div className="text-xs italic text-text-muted">{i18n.t("chat:no_description")}</div>}
        linkifySlugs
        linkifyUrls
        maxChars={960}
        modalLabel={i18n.t("chat:full_description", { kind: humanizeKind(proposal.kind) })}
        onLinkClick={onLinkClick}
        text={proposal.body}
        title={i18n.t("chat:description")}
      />
      {proposal.labels.length > 0 ? (
        <div className="flex flex-wrap gap-1">
          {proposal.labels.map((label) => (
            <Badge key={label}>{label}</Badge>
          ))}
        </div>
      ) : null}
      {hasDetails ? (
        <dl className="grid gap-1 sm:grid-cols-2">
          {proposal.repository ? (
            <DetailValue label={i18n.t("chat:repository")}>
              <EntityReference kind="repository" repositoryId={proposal.repositoryId} repositorySlug={proposal.repository} />
            </DetailValue>
          ) : null}
          {proposal.proposerText ? <DetailValue label={i18n.t("chat:tool_card_proposer")}>{proposal.proposerText}</DetailValue> : null}
          {proposal.targetEpicLabel || proposal.targetEpicId ? (
            <DetailValue label={i18n.t("chat:target_epic")}>
              {proposal.targetEpicId ? (
                <EntityReference id={proposal.targetEpicId} kind="epic" label={proposal.targetEpicLabel} slug={proposal.targetEpicLabel} />
              ) : (
                proposal.targetEpicLabel
              )}
            </DetailValue>
          ) : null}
          {proposal.dependencies.length > 0 ? (
            <DetailValue label={i18n.t("chat:proposal_dependencies")}>
              <span className="flex flex-wrap gap-2">
                {proposal.dependencies.map((slug) => (
                  <EntityReference key={slug} kind="proposal" slug={slug} />
                ))}
              </span>
            </DetailValue>
          ) : null}
          {proposal.insertionText ? <DetailValue label={i18n.t("chat:insertion_label")}>{proposal.insertionText}</DetailValue> : null}
          {proposal.jobDependencyIds.length > 0 ? (
            <DetailValue label={i18n.t("chat:job_dependencies")}>
              <span className="flex flex-wrap gap-2">
                {proposal.jobDependencyIds.map((id) => (
                  <EntityReference id={id} key={id} kind="job" />
                ))}
              </span>
            </DetailValue>
          ) : null}
          {proposal.epicDependencyIds.length > 0 ? (
            <DetailValue label={i18n.t("chat:epic_dependencies")}>
              <span className="flex flex-wrap gap-2">
                {proposal.epicDependencyIds.map((id) => (
                  <EntityReference id={id} key={id} kind="epic" />
                ))}
              </span>
            </DetailValue>
          ) : null}
          {proposal.dependencyRequirements.length > 0 ? (
            <DetailValue label={i18n.t("chat:dependency_requirements")}>
              {proposal.dependencyRequirements.map((requirement) => (
                <div key={`${requirement.target}-${requirement.mode}`}>
                  {requirement.jobId ? <EntityReference id={requirement.jobId} kind="job" /> : <EntityReference kind="proposal" slug={requirement.target} />} ·{" "}
                  {dependencyModeLabel(requirement.mode)}
                  {requirement.stage ? `: ${requirement.stage}` : ""}
                </div>
              ))}
            </DetailValue>
          ) : null}
          {proposal.investigation ? <DetailValue label={i18n.t("chat:work_type")}>{i18n.t("chat:investigation")}</DetailValue> : null}
          {proposal.initialJobState ? <DetailValue label={i18n.t("chat:initial_state")}>{proposal.initialJobState}</DetailValue> : null}
          {proposal.providerSetting ? <DetailValue label={i18n.t("chat:provider")}>{proposal.providerSetting}</DetailValue> : null}
          {proposal.plannedExecutionText ? <DetailValue label={i18n.t("chat:planned_execution")}>{proposal.plannedExecutionText}</DetailValue> : null}
          {proposal.capabilitiesText ? <DetailValue label={i18n.t("chat:capabilities")}>{proposal.capabilitiesText}</DetailValue> : null}
          {proposal.goalProvenanceText ? <DetailValue label={i18n.t("chat:goal_provenance_label")}>{proposal.goalProvenanceText}</DetailValue> : null}
        </dl>
      ) : null}
      {proposal.media.length > 0 ? (
        <div>
          <SectionLabel>{i18n.t("chat:media")}</SectionLabel>
          <div className="grid grid-cols-2 gap-2 sm:grid-cols-3">
            {proposal.media.map((media) => (
              <MediaPreviewShell
                item={{
                  title: media.title,
                  subtitle: media.detail,
                  src: media.previewKind === "image" ? media.src : null,
                  alt: media.title,
                  badge: media.kind,
                  fallbackLabel: media.kind,
                  thumbnailChildren:
                    media.previewKind === "metadata" ? (
                      <MediaMetadataPreview media={media} />
                    ) : media.previewKind === "frame" && media.src ? (
                      <iframe
                        aria-label={`${media.title} thumbnail`}
                        className="pointer-events-none h-full w-full bg-white"
                        src={media.src}
                        title={`${media.title} thumbnail`}
                      />
                    ) : undefined,
                  previewChildren:
                    media.previewKind === "metadata" ? (
                      <MediaMetadataPreview media={media} />
                    ) : media.previewKind === "frame" && media.src ? (
                      <iframe className="h-[60dvh] w-full bg-white" src={media.src} title={media.title} />
                    ) : undefined,
                  actions: [
                    ...(media.src ? [{ label: i18n.t("chat:open"), href: media.src }] : []),
                    { label: i18n.t("chat:copy_reference"), copyValue: media.reference }
                  ]
                }}
                key={media.reference}
                thumbnailClassName="w-full"
              />
            ))}
          </div>
        </div>
      ) : null}
      <MaterializedOutcomeDetail materialized={proposal.materialized} />
    </CardShell>
  )
}

function MediaMetadataPreview({ media }: { media: ProposalMedia }) {
  return (
    <span className="flex h-full w-full flex-col items-center justify-center gap-1 px-2 text-center text-text-muted">
      <span className="text-2xs font-semibold uppercase">{media.kind}</span>
      <span className="max-w-full break-words text-xs text-text-primary">{media.title}</span>
      <span className="text-2xs">{media.detail}</span>
    </span>
  )
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return Object.prototype.toString.call(value) === "[object Object]"
}
