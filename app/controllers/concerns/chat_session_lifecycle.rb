# Chat-session lifecycle helpers extracted from Api::V1::App::ChatsController:
# creating a chat session (+ enqueuing its title / first turn), finding the
# target session, and branching a chat from a source (title, source lookup,
# message copy). Pure controller helpers, mixed straight back in. Kept private
# on include.
module ChatSessionLifecycle
  private

  BRANCH_TITLE_SUFFIX = " (branch)".freeze

  def most_recent_chat_repository
    recent_repo_id = invocation_scoped_chat_scope(Current.user.accessible_chat_sessions)
      .joins(:repository_attachments)
      .where(chat_attachments: { attachable_id: repository_default_eligible_repositories.select(:id) })
      .order("chat_sessions.created_at DESC")
      .limit(1)
      .pick("chat_attachments.attachable_id")

    invocation_scoped_repository_scope(Repository.accessible_to(Current.user)).active.find_by(id: recent_repo_id) if recent_repo_id
  end

  def repository_default_eligible_repositories
    Syrus::Plugin::Policy.filter_repositories(Repository.accessible_to(Current.user), user: Current.user)
  end

  def repository_from_params
    return default_chat_repository unless params.key?(:repository_id)

    id = params[:repository_id].presence
    return unless id

    invocation_scoped_repository_scope(Repository.accessible_to(Current.user)).active.find(id)
  end

  def default_chat_repository
    most_recent_chat_repository || chat_repository_scope.first
  end

  def create_chat_session
    text = message_text
    repository = repository_from_params
    content = message_content(text) if text.present?
    return if performed?

    chat_provider = validated_chat_provider_param(params[:chat_provider].presence)
    return if performed?

    additional_participants = group_participant_users_from_params
    return if performed?

    if text.present? && additional_participants.nil?
      result = ChatSessions::Creator.new(
        user: Current.user,
        prompt: text,
        repository: repository,
        provider: chat_provider,
        content: content,
        title_message_text: ChatGoalCommand.parse(text)&.then { |parsed| parsed.fetch(:args).presence if parsed.fetch(:action) == "start" },
        client_idempotency_key: params[:client_idempotency_key]
      ).call
      return result.chat_session
    end

    chat_session = nil
    user_message = nil
    turn_triggered = false

    ApplicationRecord.transaction do
      chat_session = ChatSession.create!(
        user: Current.user,
        repository: repository,
        title: nil,
        chat_provider: chat_provider,
        last_message_at: text.present? ? Time.current : nil,
        conversation_kind: additional_participants ? "group" : "direct"
      )
      additional_participants&.each do |participant_user|
        chat_session.chat_participants.create!(user: participant_user, role: "member")
      end
      if text.present?
        mentions = chat_session.resolve_mentions(text)
        turn_triggered = chat_session.should_trigger_agent?(mentions)
        user_message = chat_session.messages.create!(role: "user", content: content, mentions: mentions, sender_user_id: Current.user.id, client_idempotency_key: params[:client_idempotency_key], skip_turn_trigger: !turn_triggered)
        chat_session.pin_chat_provider!
      end
    end

    enqueue_chat_title(chat_session, user_message) if user_message
    enqueue_chat_turn(chat_session, user_message) if user_message && turn_triggered
    chat_session
  end

  # Returns nil (direct chat, unchanged behavior) when `participant_user_ids`
  # is absent; otherwise returns the resolved additional-member Users for a
  # group chat, or renders a 422 and returns nil with `performed?` true.
  def group_participant_users_from_params
    raw_ids = params[:participant_user_ids]
    return nil if raw_ids.blank?

    requested_ids = Array(raw_ids).map { |id| Integer(id, exception: false) }
    if requested_ids.include?(nil)
      render_error("validation_failed", "participant_user_ids must be an array of user ids.", status: :unprocessable_content)
      return
    end

    requested_ids = requested_ids.uniq
    found_users_by_id = User.where(id: requested_ids).index_by(&:id)
    missing_ids = requested_ids - found_users_by_id.keys
    if missing_ids.any?
      render_error("validation_failed", "Unknown participant user id(s): #{missing_ids.join(', ')}.", status: :unprocessable_content)
      return
    end

    additional_users = found_users_by_id.values.reject { |candidate| candidate.id == Current.user.id }
    if additional_users.empty?
      render_error("validation_failed", "A group chat needs at least one other participant.", status: :unprocessable_content)
      return
    end

    additional_users
  end

  def enqueue_chat_title(chat_session, user_message)
    ActiveRecord.after_all_transactions_commit do
      if (message_text = chat_title_message_text(user_message))
        ChatTitleJob.perform_later(chat_session.id, user_message.id, message_text: message_text)
      else
        ChatTitleJob.perform_later(chat_session.id, user_message.id)
      end
    end
  end

  def enqueue_chat_title_for_goal(chat_session, goal)
    return unless goal
    return unless chat_session.title.blank? || chat_session.title_auto_fallback?

    prompt = goal.prompt.to_s.strip
    return if prompt.blank?

    ActiveRecord.after_all_transactions_commit do
      ChatTitleJob.perform_later(chat_session.id, nil, message_text: prompt)
    end
  end

  def chat_title_message_text(user_message)
    parsed = ChatGoalCommand.parse(user_message.content["text"])
    return unless parsed&.fetch(:action) == "start"

    parsed.fetch(:args).presence
  end

  def first_user_message(chat_session)
    chat_session.active_messages.where(role: "user").order(:created_at, :id).first
  end

  def create_discussion_message(chat_session, text)
    mentions = chat_session.resolve_mentions(text)
    chat_session.messages.create!(role: "user", content: { "text" => text }, mentions: mentions,
      sender_user_id: Current.user.id, skip_turn_trigger: !chat_session.should_trigger_agent?(mentions))
  end

  def enqueue_chat_turn(chat_session, user_message)
    return if user_message.role == "user" && user_message.skip_turn_trigger

    ActiveRecord.after_all_transactions_commit do
      ChatSessions::Creator.enqueue_turn(chat_session, user_message)
    end
  end

  def find_chat_session
    invocation_scoped_chat_scope(Current.user.accessible_chat_sessions).active.find(params[:id])
  end

  # Rename enforces ChatSession::TITLE_MAX_LENGTH (in characters,
  # matching the model validation), so a branch of a max-length
  # title must clamp the base before appending the suffix instead
  # of overflowing it.
  def branch_chat_title(source_chat)
    base = source_chat.title.presence ||
      ChatSession.fallback_title_for(source_chat.repository).presence ||
      "New chat"
    max_base_length = ChatSession::TITLE_MAX_LENGTH - BRANCH_TITLE_SUFFIX.length
    base = base.truncate(max_base_length, omission: "…") if base.length > max_base_length
    "#{base}#{BRANCH_TITLE_SUFFIX}"
  end

  def find_branch_source_chat_session
    chat_session = invocation_scoped_chat_scope(Current.user.accessible_chat_sessions).active.find_by(id: params[:id])
    return chat_session if chat_session

    render_error("forbidden", "You cannot branch this chat.", status: :forbidden)
    nil
  end

  def branch_chat_messages!(source_chat, branched_chat)
    messages = source_chat.active_messages.order(:created_at, :id)
    if params.key?(:through_message_id)
      cutoff = messages.find_by!(id: Integer(params[:through_message_id], exception: false))
      messages = messages.where("created_at < ? OR (created_at = ? AND id <= ?)", cutoff.created_at, cutoff.created_at, cutoff.id)
    end
    rows = messages.map do |message|
      message.attributes.slice(
        "role",
        "content",
        "tool_name",
        "tool_use_id",
        "created_at",
        "updated_at"
      ).merge(
        "chat_session_id" => branched_chat.id,
        "proposal_id" => nil,
        "pending_action_id" => nil,
        "sender_user_id" => message.sender_user_id
      )
    end
    if rows.any?
      ChatMessage.insert_all!(rows)
      branched_chat.recalculate_turn_state!
    end
  end
end
