module ChatProposalDependencyHelpers
  private

  # Both the gate check and the subsequent model validation must see the
  # same fresh upstream plan. A retry starts a new scope even on this filer.
  def filing_transaction(&block)
    ApplicationRecord.transaction do
      Current.set(filing_deployment_plans: {}, &block)
    end
  end

  # Lock external cards too. An upstream confirmation must either see the
  # pending row or finish before we decide which target to store.
  def each_job_prerequisite(proposal)
    requirements = ProposalJobDependencyRequirements.for_proposal(proposal)
    by_slug = requirements.select { |entry| entry["proposal_slug"] }.index_by { |entry| entry["proposal_slug"] }
    cards = ChatProposal.where(id: proposal.dependency_edges.select(:depends_on_id)).lock
    available = LoadedParents.loaded_parents(proposal).map(&:last)
    targets = ProposalJobDependencyRequirements::Targets.new(user, cards, requirements, available: available)
    upstreams = targets.proposals
    missing = by_slug.keys - upstreams.keys
    raise ArgumentError, I18n.t("services.proposal_dependencies.unavailable", target: missing.first) if missing.any?

    seen = Set.new
    upstreams.each do |slug, upstream|
      next if !by_slug.key?(slug) && (proposal.epic? || !upstream.direct_job_proposal?)
      raise ArgumentError, "unknown depends_on slug(s): #{slug}" unless upstream.chat_session_id == proposal.chat_session_id

      target = targets.proposal!(slug)
      yield target, job_requirement(target, by_slug.fetch(slug, {}), seen)
    end

    requirements.each do |entry|
      next unless entry["job_id"]

      target = targets.jobs[entry["job_id"]]
      raise ArgumentError, I18n.t("services.proposal_dependencies.unavailable", target: entry["job_id"]) unless target

      yield target, job_requirement(target, entry, seen)
    end
  end

  def job_requirement(target, requirement, seen)
    raise ArgumentError, "duplicate dependency requirement for #{target.slug}" unless seen.add?(target)

    {
      satisfaction_mode: requirement.fetch("satisfaction_mode", "success"),
      required_deployment_stage_name: requirement["required_deployment_stage_name"]
    }
  end

  def wire_job_prerequisites!(proposal, job)
    each_job_prerequisite(proposal) do |target, attributes|
      validate_job_gate!(job, target, **attributes)
      reference = target.is_a?(Job) ? { depends_on_job: target } : { unresolved_chat_proposal: target }
      JobDependency.create!(job: job, source: "manual", created_by_user: user, **reference, **attributes)
    end
  end

  def resolve_pending_proposal_dependencies_for(proposal, job)
    ChatEpicProposalDependencyWirer.new(user: user).resolve_confirmed_proposal!(proposal)
    pending = JobDependency.pending.where(unresolved_chat_proposal: proposal).lock.preload(job: :user)
    authorized_owners = Set.new
    pending.find_each do |dependency|
      owner = dependency.job.user
      if authorized_owners.add?(owner.id) && !Job.visible_to(owner).exists?(id: job.id)
        raise ArgumentError, I18n.t("services.proposal_dependencies.unavailable", target: proposal.slug)
      end

      validate_job_gate!(
        dependency.job, job,
        satisfaction_mode: dependency.satisfaction_mode,
        required_deployment_stage_name: dependency.required_deployment_stage_name
      )
      dependency.resolve!(depends_on_job: job)
    end
  end

  def validate_job_gate!(job, target, satisfaction_mode:, required_deployment_stage_name:)
    ProposalJobDependencyRequirements.validate_train_target!(job.epic_id, target, satisfaction_mode)
    validate_dependency_target!(
      target, satisfaction_mode: satisfaction_mode,
      required_deployment_stage_name: required_deployment_stage_name, dependent_job: job
    )
  rescue ArgumentError => e
    raise unless required_deployment_stage_name

    repository = target.is_a?(Job) ? target.repository : target.effective_repository
    raise ArgumentError, I18n.t(
      "services.proposal_dependencies.invalid", mode: satisfaction_mode, stage: required_deployment_stage_name,
      target: "#{target.slug} (#{repository.slug})", reason: e.message
    )
  end

  def validate_dependency_target!(target, satisfaction_mode: "success", required_deployment_stage_name: nil, dependent_job: nil)
    ProposalDependencyValidator.validate!(
      target,
      satisfaction_mode: satisfaction_mode,
      required_deployment_stage_name: required_deployment_stage_name,
      dependent_job: dependent_job
    )
  end
end
