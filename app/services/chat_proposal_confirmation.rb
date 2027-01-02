class ChatProposalConfirmation
  class Forbidden < StandardError; end

  PRODUCT_OWNER_EPIC_JOB_MESSAGE = "Product owners cannot add Jobs to Epics directly — " \
    "claim the Epic as a developer to elaborate it.".freeze

  def initialize(user:, route_to_backlog:, start:)
    @user = user
    @route_to_backlog = route_to_backlog
    @start = start
  end

  def permitted?(proposal)
    !product_owner_proposal_adds_jobs_to_epics?(proposal)
  end

  # Propagate the product-owner restriction to dependent Jobs in one pass.
  # As in the filer, a different repository or a child is a scope boundary.
  def self.blocked_job_ids(cards, chat)
    blocked = Set.new
    return blocked unless chat.user.product_owner?

    jobs = cards.reject(&:epic_bundle?)
    ordered = ChatProposalFiler.ordered_closure(jobs)
    repos = ordered.to_h { |card| [ card.id, card.repository_id || chat.repository_id ] }
    edges = ChatProposalDependency.where(proposal_id: repos.keys).pluck(:proposal_id, :depends_on_id).group_by(&:first)
    ordered.each do |card|
      inherited = edges.fetch(card.id, []).any? { |_, id| repos[id] == repos[card.id] && blocked.include?(id) }
      blocked << card.id if inherited || adds_job_to_epic?(card)
    end
    blocked
  end

  def self.adds_job_to_epic?(card)
    card.proposed? && card.target_epic_id.present? && (card.syrus_issue? || card.job?)
  end

  def confirm!(proposal)
    ApplicationRecord.transaction do
      proposal.lock!
      raise ArgumentError, I18n.t("api.chats.errors.proposal_already_confirmed") if proposal.confirmed?
      raise ArgumentError, I18n.t("api.chats.errors.proposal_inactive") unless proposal.proposed?
      raise Forbidden, PRODUCT_OWNER_EPIC_JOB_MESSAGE unless permitted?(proposal)

      unless @route_to_backlog.nil?
        unless proposal.parent_proposal_id.nil? && (proposal.direct_job_proposal? || proposal.epic_bundle?)
          raise ArgumentError, I18n.t("api.chats.errors.proposal_inactive")
        end
        proposal.update!(route_to_backlog: @route_to_backlog)
      end

      result = if proposal.epic_bundle?
        ChatEpicProposalMaterializer.new(user: @user).file!(proposal)
      else
        ChatProposalFiler.new(user: @user, repository: proposal.effective_repository).file!([ proposal ])
      end
      started = maybe_start_confirmed_epic!(proposal, result)
      yield proposal.reload(lock: true), result, started
    end
  end

  def publish!(proposal, result, individual: false)
    publish_goal_proposal_confirmed_event(proposal, result, individual: individual)
    self.class.broadcast_proposal_updated(proposal.chat_session, proposal)
  end

  def self.broadcast_proposal_updated(chat_session, proposal)
    repository = chat_session.repository
    payload = {
      action: "update_proposal",
      proposal_id: proposal.id,
      proposal: ::App::ChatMessagePayload.proposal(proposal, chat_session: chat_session, repository: repository),
      pending_proposal_count: chat_session.proposals.where(state: "proposed").count
    }
    if ::App::ChatMessagePayload.job_status_pending_proposal_kind?(proposal)
      payload[:job_status_proposal] = ::App::ChatMessagePayload.job_status_proposal_json(proposal)
    end
    event_args = {
      type: "updated",
      resource: "chat",
      id: chat_session.id,
      changed: [ "proposal" ],
      payload: payload
    }
    chat_session.app_event_readers.find_each do |p|
      AppEvents.broadcast(user: p, **event_args)
    end
    payload.fetch(:proposal)
  end

  def publish_goal_proposal_confirmed_event(proposal, result, individual:)
    goal = proposal.chat_goal
    return unless goal&.active?

    jobs = result.respond_to?(:jobs) ? Array(result.jobs) : []
    epics = if result.respond_to?(:epics)
      Array(result.epics)
    elsif result.respond_to?(:epic)
      Array(result.epic)
    else
      []
    end
    if individual
      jobs = jobs.select { |job| job.id == proposal.job_id }
      epics = epics.select { |epic| epic.id == proposal.epic_id }
    end
    materialized = [
      *jobs.map { |job| "#{job.slug}:#{job.state}" },
      *epics.map { |epic| "#{epic.slug}:#{epic.state}" }
    ]
    ChatGoalWakeup.publish_work_event!(
      goal: goal,
      kind: "proposal_confirmed",
      subject: "Proposal confirmed",
      summary: "Proposal #{proposal.slug} was confirmed.",
      repository: proposal.effective_repository,
      proposal: proposal,
      work_state: {
        "proposal_id" => proposal.id,
        "proposal_slug" => proposal.slug,
        "state" => proposal.state,
        "materialized" => materialized
      },
      dedupe_key: "goal:#{goal.id}:proposal:#{proposal.id}:confirmed"
    )
  end

  private

  def maybe_start_confirmed_epic!(proposal, result)
    return false unless @start
    return false unless proposal.epic_bundle?
    return false if proposal.route_to_backlog?

    epic = result.respond_to?(:epic) ? result.epic : nil
    return false unless epic
    return true if epic.in_progress?
    epic.start_implementing!(actor: @user)
    true
  end

  def product_owner_proposal_adds_jobs_to_epics?(proposal)
    return false unless @user.product_owner?

    if proposal.epic_bundle?
      # A brand-new Epic (no target_epic) must include at least one child
      # Job to be confirmable at all -- ChatEpicProposalMaterializer
      # rejects zero-child Epics outright. Product owners are still
      # blocked from elaborating an EXISTING Epic with more Jobs (that's
      # the developer's job once they claim it); they are not blocked
      # from proposing an Epic's own required initial child Job(s).
      return false unless proposal.target_epic.present?

      return proposal.child_proposals.where(state: "proposed").exists?
    end

    ChatProposalFiler.ordered_closure([ proposal ]).any? { |candidate| self.class.adds_job_to_epic?(candidate) }
  end
end
