class ChatEpicProposalDependencyWirer
  include ChatProposalDependencyHelpers

  def initialize(user:)
    @user = user
  end

  def wire_for!(proposal)
    return unless proposal&.epic

    existing = nil
    each_job_prerequisite(proposal) do |target, attributes|
      validate_dependency_target!(target, **attributes)
      reference = target.is_a?(Job) ? { depends_on_job: target } : { unresolved_chat_proposal: target }
      existing ||= proposal.epic.dependencies.where(depends_on_epic_id: nil).index_by do |gate|
        [ gate.depends_on_job_id, gate.unresolved_chat_proposal_id ]
      end
      key = [ reference[:depends_on_job]&.id, reference[:unresolved_chat_proposal]&.id ]
      if existing.key?(key)
        verify_requirement!(existing.fetch(key), attributes)
      else
        EpicDependency.create!(epic: proposal.epic, **reference, **attributes)
      end
    end

    rewrite_resolved_tokens!(proposal)
    proposal.epic_dependency_tokens.each do |token|
      depends_on_epic = resolve_token(proposal, token)
      if depends_on_epic
        create_dependency!(proposal.epic, depends_on_epic)
      else
        create_pending_dependency!(proposal, token)
      end
    end
  end

  def resolve_confirmed_proposal!(confirmed_proposal)
    return resolve_job!(confirmed_proposal) if confirmed_proposal&.job_id
    return unless confirmed_proposal&.epic

    resolve_pending_dependencies_on!(confirmed_proposal)

    slug = confirmed_proposal.slug
    # A legacy slug must never rewrite another Epic's numeric prerequisite.
    return if ChatProposal::EPIC_ID_TOKEN.match?(slug)

    epic_token = epic_token_for(confirmed_proposal.epic)

    confirmed_proposal.chat_session.proposals.where.not(id: confirmed_proposal.id).find_each do |proposal|
      tokens = proposal.epic_dependency_tokens
      next unless tokens.include?(slug)

      proposal.update!(epic_depends_on_tokens: JSON.generate(tokens.map { |token| token == slug ? epic_token : token }))
      next unless proposal.confirmed? && proposal.epic

      create_dependency!(proposal.epic, confirmed_proposal.epic)
    end
  end

  private

  def resolve_job!(proposal)
    job = proposal.job
    authorized_owners = Set.new
    pending = EpicDependency.pending.where(unresolved_chat_proposal: proposal).lock.preload(:unresolved_chat_proposal, epic: :user)
    pending.find_in_batches do |gates|
      existing = EpicDependency.where(epic_id: gates.map(&:epic_id), depends_on_job: job).index_by(&:epic_id)
      gates.each do |gate|
        owner = gate.epic.user
        if authorized_owners.add?(owner.id) && !Job.visible_to(owner).exists?(id: job.id)
          raise ArgumentError, I18n.t("services.proposal_dependencies.unavailable", target: proposal.slug)
        end

        attributes = { satisfaction_mode: gate.satisfaction_mode, required_deployment_stage_name: gate.required_deployment_stage_name }
        validate_dependency_target!(job, **attributes)
        if existing.key?(gate.epic_id)
          verify_requirement!(existing.fetch(gate.epic_id), attributes)
          gate.destroy!
        else
          gate.resolve!(depends_on_job: job)
        end
      end
    end
  end

  def verify_requirement!(gate, attributes)
    return if attributes.all? { |key, value| gate[key] == value }

    raise ArgumentError, "duplicate dependency requirement for #{gate.depends_on_job&.slug || gate.unresolved_chat_proposal.slug}"
  end

  # Holds the dependent Epic's admission open (via a pending EpicDependency
  # row -- see EpicDependency#pending?) while `token` names a sibling
  # proposal that exists but hasn't confirmed yet. Without this, a
  # depends_on_proposal_slugs token pointing at an unconfirmed proposal left
  # no trace at all, and Job admission (which only reacts to real
  # EpicDependency rows) had nothing to hold on -- ready child Jobs could
  # start and finish before the referenced proposal was ever confirmed.
  # A token with no matching proposal at all (forward reference to a slug
  # that doesn't exist yet, or a stale/rejected one) is left as-is, exactly
  # like before: #resolve_confirmed_proposal! still wires the dependency
  # retroactively once/if a matching proposal does confirm later.
  def create_pending_dependency!(proposal, token)
    return if ChatProposal::EPIC_ID_TOKEN.match?(token.to_s)

    target_proposal = proposal.chat_session.proposals.find_by(slug: token)
    return unless target_proposal&.epic?
    return if target_proposal.id == proposal.id
    return unless target_proposal.proposed?

    EpicDependency.find_or_create_by!(
      epic: proposal.epic,
      unresolved_chat_proposal: target_proposal
    )
  end

  def resolve_pending_dependencies_on!(confirmed_proposal)
    EpicDependency.pending.where(unresolved_chat_proposal: confirmed_proposal).find_each do |dependency|
      dependency.resolve!(depends_on_epic: confirmed_proposal.epic)
    end
  end

  attr_reader :user

  def rewrite_resolved_tokens!(proposal)
    rewritten = proposal.epic_dependency_tokens.map do |token|
      next token if ChatProposal::EPIC_ID_TOKEN.match?(token)

      resolved = proposal.chat_session.proposals.confirmed.find_by(slug: token)&.epic
      resolved ? epic_token_for(resolved) : token
    end
    return if rewritten == proposal.epic_dependency_tokens

    proposal.update!(epic_depends_on_tokens: JSON.generate(rewritten))
  end

  def resolve_token(proposal, token)
    if ChatProposal::EPIC_ID_TOKEN.match?(token.to_s)
      Epic.accessible_to(user).find_by(id: token.split(":", 2).last)
    else
      proposal.chat_session.proposals.confirmed.find_by(slug: token)&.epic
    end
  end

  def epic_token_for(epic)
    "epic:#{epic.id}"
  end

  def create_dependency!(epic, depends_on_epic)
    return if epic.id == depends_on_epic.id

    ProposalDependencyValidator.validate!(depends_on_epic)
    EpicDependency.find_or_create_by!(
      epic: epic,
      depends_on_epic: depends_on_epic,
      derived: false
    )
  end
end
