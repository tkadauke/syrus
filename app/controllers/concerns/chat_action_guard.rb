module ChatActionGuard
  private

  def guard_chat_member_action(&block)
    with_chat_action(request.path_parameters[:chat_action], params[:chat_id], &block)
  end

  def with_chat_action(key, id)
    provider = Actions::Providers::Chat
    raise Syrus::Host::Actions::Stale if current_invocation_context

    Syrus::Host::Actions.with_targets!(
      provider: provider, command: "core.chat.#{key}", account: params[:account], type: "chat",
      targets: [ { type: "chat", id: id.to_s, revision: params[:revision] } ],
      scope: ->(user) { user.accessible_chat_sessions.active },
      eligible: ->(actor, chat) { provider.new(actor, chat).availability[key] == true },
      revision: provider.method(:revision)
    ) do |_actor, (chat)|
      initial_revision = chat.entity_revision
      @action_chat = chat
      yield
      raise ActiveRecord::Rollback unless response.successful?

      # Participant, attachment and automation writes also consume this review.
      chat.save! if chat.reload.entity_revision == initial_revision
    end
  rescue Syrus::Host::Actions::Stale
    head :conflict
  end
end
