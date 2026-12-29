// Proposal editing/display types + helpers extracted from Chat.tsx.
//
// The editable-proposal view model and dependency pill type used by the
// proposal edit modal and dependency picker, plus the pure helpers that seed
// the initial dependency pills, adapt a child proposal into the editable
// shape, and pick the confirm-button label. Lifting the types here lets the
// proposal components move out of the 6k-line Chat.tsx next.
import type { ChatProposal, ChatProposalChild, ChatProposalDependency, ChatProposalDependencyRequirement } from "../../api/chats"
import i18n from "../../i18n"
import { jobSlug } from "../jobDetail/formatting"

export type EditableProposal = Pick<ChatProposal, "id" | "kind" | "title" | "slug" | "body" | "proposed" | "epic_bundle" | "app_update_path"> & {
  dependency_slugs?: string[]
  dependencies?: ChatProposalDependency[]
  depends_on_job_ids?: number[]
  dependency_requirements?: ChatProposal["dependency_requirements"]
  depends_on_epic_ids?: number[]
  media_ids?: string[]
  target_epic_id?: number | null
  target_epic_label?: string | null
  route_to_backlog?: boolean
}

export type DependencyPill = {
  key: string
  label: string
  detail?: string
  requirement?: ChatProposalDependencyRequirement
}

export function initialJobDependencyPills(proposal: EditableProposal): DependencyPill[] {
  return (proposal.depends_on_job_ids || []).map((id) => ({
    key: String(id),
    label: jobSlug(id),
    requirement: proposal.dependency_requirements?.find((entry) => entry.job_id === id) || { job_id: id, satisfaction_mode: "success" }
  }))
}

export function initialProposalDependencyPills(proposal: EditableProposal): DependencyPill[] {
  const details = new Map(
    (proposal.dependencies || []).filter((dependency) => dependency.epic_id == null).map((dependency) => [dependency.slug, dependency.title])
  )
  return (proposal.dependency_slugs || []).map((slug) => ({
    key: slug,
    label: slug,
    detail: details.get(slug),
    requirement:
      proposal.dependency_requirements?.find((entry) => entry.proposal_slug === slug) ||
      (proposal.epic_bundle || proposal.kind === "github_issue" ? undefined : { proposal_slug: slug, satisfaction_mode: "success" })
  }))
}

export function editableChildProposal(child: ChatProposalChild): EditableProposal {
  return {
    id: child.id,
    title: child.title,
    kind: "child_job",
    slug: child.slug,
    body: child.body,
    proposed: child.proposed,
    epic_bundle: false,
    app_update_path: child.app_update_path,
    dependency_slugs: child.dependencies,
    dependencies: (child.dependency_details || []).map((dependency) => ({
      slug: dependency.slug,
      title: dependency.title,
      state: "",
      confirmed: dependency.confirmed,
      materialized_label: dependency.materialized_label,
      materialized_path: dependency.materialized_path
    })),
    depends_on_job_ids: child.depends_on_job_ids || [],
    dependency_requirements: child.dependency_requirements || [],
    depends_on_epic_ids: child.depends_on_epic_ids || [],
    media_ids: child.media_ids || []
  }
}

export function proposalConfirmLabel(proposal: ChatProposal, childJobCount: number) {
  if (!proposal.epic_bundle) return i18n.t("chat:confirm")

  return i18n.t("chat:proposal_route_backlog")
}

export function proposalConfirmAriaLabel(proposal: ChatProposal, childJobCount: number) {
  if (!proposal.epic_bundle) return i18n.t("chat:confirm")

  return childJobCount > 0 ? i18n.t("chat:confirm_epic_and_jobs") : i18n.t("chat:confirm_epic")
}

// "Inserted after JOB-X, before JOB-Y" for a proposal that splices into the
// middle of an Epic's linear chain; the "before" half is omitted when the
// anchor is the chain tail.
export function insertionText(insertion: NonNullable<ChatProposal["insertion"]>): string {
  const after = insertion.insert_after_slug || `JOB-${insertion.insert_after_job_id}`
  const before = insertion.insert_before_slug || (insertion.insert_before_job_id ? `JOB-${insertion.insert_before_job_id}` : null)
  return before ? i18n.t("chat:insertion_position", { after, before }) : i18n.t("chat:insertion_position_tail", { after })
}

export const dependencyModes = ["success", "landed", "closed", "deployment_stage"] as const

export function dependencyModeLabel(mode: string) {
  return dependencyModes.find((value) => value === mode) ? i18n.t(`chat:proposal_mode_${mode}`) : mode.replace(/_/g, " ")
}
