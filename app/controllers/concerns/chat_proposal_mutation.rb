# Proposal-editing helpers extracted from Api::V1::App::ChatsController.
#
# Backing the update_proposal action: strong params, rebuilding a proposal's
# dependency edges from a slug list, validating referenced job/epic ids, the
# compact proposal search JSON, and the app-event broadcast after an edit.
# They operate on the passed chat session / proposal (no per-user scoping of
# their own), so they mix straight back in with no behavior change. Kept
# private on include.
module ChatProposalMutation
  private

  def proposal_update_params
    params.require(:proposal).permit(:title, :body, :target_epic_id, :route_to_backlog, dependency_slugs: [], depends_on_job_ids: [], depends_on_epic_ids: [], media_ids: [], dependency_requirements: [ :job_id, :depends_on_job_id, :proposal_slug, :depends_on, :slug, :satisfaction_mode, :required_deployment_stage_name ])
  end

  # Submitted target lists replace their respective edges. Requirement-only
  # patches change individual gates, leaving all other selections intact.
  def edited_dependencies(chat_session, proposal, attrs)
    ids = Array(attrs.fetch(:depends_on_job_ids, proposal.depends_on_job_ids)).filter_map { |id| Integer(id, exception: false) }
    existing_slugs = proposal.dependencies.pluck(:slug)
    slugs = attrs.fetch(:dependency_slugs) { existing_slugs | proposal.epic_dependency_tokens }
      .map(&:to_s).map(&:strip).reject(&:blank?).uniq
    changes = ProposalJobDependencyRequirements.normalize(attrs[:dependency_requirements])
    by_target = ->(entry) { entry.values_at("job_id", "proposal_slug") }
    previous = ProposalJobDependencyRequirements.for_proposal(proposal).index_by(&by_target)
    # Explicit requirements can introduce a new target on their own. For
    # existing edges, deleting the selection wins over stale form data.
    changes.reject! do |entry|
      id, slug = by_target.call(entry)
      existing = previous.key?([ id, slug ]) || existing_slugs.include?(slug)
      existing && !ids.include?(id) && !slugs.include?(slug)
    end
    ids |= changes.filter_map { |entry| entry["job_id"] }
    slugs |= changes.filter_map { |entry| entry["proposal_slug"] }

    tokens = []
    if proposal.epic?
      # A resolved Epic token can also name an independent Job prerequisite.
      # Keep that Job's proposal edge when editing another gate.
      resolved = proposal.epic_dependency_tokens.grep(/\Aepic:\d+\z/) & slugs
      required_slugs = (previous.values + changes).filter_map { |entry| entry["proposal_slug"] }
      slugs -= resolved - required_slugs
      cards = chat_session.proposals.where(slug: slugs)
      if cards.where(parent_proposal_id: proposal.id).exists?
        raise ArgumentError, I18n.t("services.proposal_dependencies.own_child")
      end
      epic_slugs = cards.epic.pluck(:slug)
      tokens = resolved | epic_slugs
      job_slugs = slugs - epic_slugs
    else
      job_slugs = slugs
    end

    retained = previous.select { |(id, slug), _| ids.include?(id) || job_slugs.include?(slug) }
    merged = retained.merge(changes.index_by(&by_target))
    requirements = ProposalJobDependencyRequirements.normalize(
      merged.values, depends_on_job_ids: ids, depends_on_slugs: proposal.github_issue? ? [] : job_slugs
    )
    [ requirements, slugs, tokens ]
  end

  def rebuild_proposal_dependencies!(chat_session, proposal, dependency_slugs)
    slugs = dependency_slugs.map(&:to_s).map(&:strip).reject(&:blank?).uniq
    dependencies = chat_session.proposals.where(slug: slugs).index_by(&:slug)
    missing = slugs - dependencies.keys
    raise ArgumentError, "Unknown proposal dependency: #{missing.first}" if missing.any?

    selected_ids = dependencies.values.map(&:id)
    proposal.dependency_edges.where.not(depends_on_id: selected_ids).destroy_all
    existing = proposal.dependency_edges.pluck(:depends_on_id)
    slugs.each do |slug|
      target = dependencies.fetch(slug)
      proposal.dependency_edges.create!(depends_on: target) unless existing.include?(target.id)
    end
  end

  def dependency_ids!(scope, raw_ids, name)
    ids = raw_ids.map(&:to_i).select(&:positive?).uniq
    found_ids = scope.where(id: ids).pluck(:id)
    missing = ids - found_ids
    raise ArgumentError, "Unknown #{name}: #{missing.first}" if missing.any?

    ids
  end

  def proposal_search_json(proposal)
    {
      id: proposal.id,
      slug: proposal.slug,
      title: proposal.title,
      job_target: proposal.direct_job_proposal?,
      state: proposal.state
    }
  end

  def broadcast_proposal_updated(chat_session, proposal)
    AppEvents.broadcast(
      user: chat_session.user,
      type: "updated",
      resource: "chat",
      id: chat_session.id,
      changed: [ "proposal" ],
      payload: {
        action: "update_proposal",
        proposal_id: proposal.id
      }
    )
  end
end
