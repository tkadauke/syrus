module ChatProposalActions
  extend ActiveSupport::Concern

  Provider = Actions::Providers::ChatProposals
  CARD_ACTIONS = {
    "update_proposal" => "edit_proposal", "confirm_proposal" => "confirm_proposal", "reject_proposal" => "reject_proposal",
    "confirm_pending_action_group" => "confirm_group", "reject_pending_action_group" => "reject_group",
    "destroy_pending_action_group" => "delete_group", "update_pending_action" => "edit_pending",
    "destroy_pending_action" => "delete_pending", "confirm_pending_action" => "confirm_pending",
    "create_proposal_batch" => "create_batch"
  }.freeze

  included do
    around_action :guard_reviewed_card, only: CARD_ACTIONS.keys, if: -> { params.key?(:action_review) }
    rescue_from Syrus::Host::Actions::Stale do
      render_error("stale_action", I18n.t("chat_actions.stale"), status: :conflict)
    end
  end

  def action_review
    owner = chat_action_owner!
    key = params.require(:command)
    target = params.expect(target: [ :type, :id, :revision ]).to_h.symbolize_keys
    item = owner.resolve!(key, target)
    payload = { command: key, account: Current.user.id, chat: owner.chat.id, target:, snapshot: owner.snapshot(key) }
    details = review_details(owner, key, item, payload)
    render json: details.merge(review: review_verifier.generate(payload, expires_in: 30.minutes))
  end

  def automation
    with_chat_review do |owner, review, item|
      key = review.fetch(:command)
      tool = Provider::TOOLS.fetch(key) { raise Provider::Stale }
      args = ChatAutomationInput.new(owner, params).arguments(key, item)
      result = tool.call(**args, server_context: { chat_session: owner.chat })
      raise Provider::Stale if result.error?

      outcome = JSON.parse(result.content.first.fetch(:text))
      waiting = outcome["authorization_status"] == "waiting"
      render json: { completed: !waiting, awaiting_approval: waiting }, status: waiting ? :accepted : :ok
    end
  rescue ArgumentError, ActiveRecord::RecordInvalid
    render_error("invalid_input", I18n.t("chat_actions.invalid"), status: :unprocessable_content)
  end

  private

  def chat_action_owner!
    raise Provider::Stale if current_invocation_context || authenticated_bearer_token_request? || Current.delegated_repository_ids
    raise Provider::Stale unless params[:account] == Current.user.id && Actions::Catalog.owner("core.chat_proposals") == Provider

    chat = find_chat_session
    raise Provider::Stale unless chat.user == Current.user

    Provider.new(chat)
  end

  def review_verifier
    Rails.application.message_verifier("chat-proposal-actions")
  end

  def review_details(owner, key, item, payload)
    chat = owner.chat
    case key
    when *Provider::PROPOSALS
      { proposal: ::App::ChatMessagePayload.proposal(item, chat_session: chat, repository: chat.repository) }
    when *Provider::GROUPS
      { group: pending_action_group_json(item) }
    when *Provider::PENDING
      action = pending_action_card_json(item, chat)
      { pending: action, about: (item.payload["about"] if key == "edit_pending") }
    when "create_batch"
      batch = owner.batch_review
      raise Provider::Stale if batch.cards.empty?
      payload[:batch_digest] = batch.digest
      { proposals: batch.cards.map { |card|
        children = batch.children.fetch(card.id, []).select(&:proposed?)
        card.slice(:id, :title, :body, :slug).merge(children: children.map { |child| child.slice(:title, :body) })
      } }
    when "update_context", "remove_context"
      { content: chat.pinned_context }
    else
      { repositories: owner.repositories(key).order(:owner, :name).map { |repo| { id: repo.id, slug: repo.slug } } }
    end
  end

  def with_chat_review
    review = review_verifier.verified(params[:action_review].to_s)&.deep_symbolize_keys || raise(Provider::Stale)
    raise Provider::Stale unless review[:account] == Current.user.id && review[:chat].to_s == params[:id]
    params[:account] = review[:account]
    owner = chat_action_owner!
    owner.chat.with_lock(requires_new: true) do
      raise Provider::Stale if owner.chat.deleted? || owner.chat.user != Current.user || owner.snapshot(review[:command]) != review[:snapshot]

      item = owner.resolve!(review[:command], review[:target], lock: true)
      yield owner, review, item
      # Card endpoints can rescue a late filing failure and render an error
      # while their writes are still inside this transaction.
      raise ActiveRecord::Rollback unless response.successful?
    end
  end

  def guard_reviewed_card
    with_chat_review do |owner, review, item|
      key = CARD_ACTIONS.fetch(action_name)
      raise Provider::Stale unless review[:command] == key

      if key == "create_batch"
        ids = params[:proposal_ids]
        raise Provider::Stale unless ids.is_a?(Array) && ids.size.between?(1, 500) && ids.all?(Integer)

        batch = owner.batch_review(lock: true)
        raise Provider::Stale unless batch.digest == review[:batch_digest] && ids.uniq.size == ids.size
        raise Provider::Stale unless ids.all? { |id| batch.versions.key?(id.to_s) }

        @reviewed_versions = batch.versions
      else
        id = request.path_parameters.slice(:proposal_id, :pending_action_group_id, :pending_action_id).values.sole
        raise Provider::Stale unless item.id.to_s == id
      end
      yield
    end
  end
end
