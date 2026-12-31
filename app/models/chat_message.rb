class ChatMessage < ApplicationRecord
  include Revisionable
  include EnqueuesSearchIndex

  ROLES = %w[ user assistant tool_use tool_result system ].freeze
  SPA_EVENT_TAIL_SIZE = 24
  SPA_EVENT_MAX_INLINE_BYTES = 128.kilobytes
  PREVIEW_TEXT_MAX_BYTES = 500
  # Write-time cap on a stored tool result's payload. Above it the payload is
  # replaced by {truncated, original_bytes, preview} (same shape as
  # JobLog.bounded_tool_result) so no tool can store megabytes in a chat row.
  MAX_TOOL_RESULT_BYTES = 256.kilobytes

  belongs_to :chat_session
  belongs_to :chat_scoped_event, optional: true
  belongs_to :chat_turn_message, class_name: "ChatMessage", optional: true
  belongs_to :proposal, class_name: "ChatProposal", optional: true
  belongs_to :pending_action, class_name: "ChatPendingAction", optional: true
  belongs_to :sender_user, class_name: "User", optional: true
  belongs_to :deleted_by_user, class_name: "User", optional: true

  has_many :bookmarks, class_name: "ChatBookmark", dependent: :destroy, inverse_of: :chat_message
  has_many :pins, class_name: "ChatMessagePin", dependent: :destroy, inverse_of: :chat_message
  has_many :scoped_events, class_name: "ChatScopedEvent", dependent: :nullify
  has_many :chat_file_attachments, as: :attachable, dependent: :nullify

  scope :active, -> { where(deleted_at: nil) }
  scope :deleted, -> { where.not(deleted_at: nil) }

  # Set by callers that already know this user message will not trigger a
  # ChatTurnJob (e.g. an unmentioned message in a group chat), so the
  # after_create callback below doesn't flip turn_in_flight on for a turn
  # that will never run and clear it.
  attr_accessor :skip_turn_trigger
  # Callers that only need to announce a durable message can request a focused
  # refetch instead of serializing the entire recent-message tail in their
  # transaction. The normal sidebar and participant deliveries still run.
  attr_accessor :invalidate_realtime_tail

  before_validation :resolve_mentions_once, on: :create
  before_validation :bound_tool_result_content, if: -> { role == "tool_result" }
  before_create :link_batch_acknowledgment, if: -> { role == "assistant" && Current.proposal_batch_notice }
  after_create :record_chat_turn_state
  after_create :anchor_pending_action_from_tool_result, if: -> { role == "tool_result" }
  after_create_commit :broadcast_app_event
  after_create_commit :enqueue_search_index
  after_create_commit -> { ChatFileAttachment.claim_for(self) }
  after_create_commit :clear_suggested_next_step, if: -> { role == "user" }
  after_create_commit :deliver_to_platform, if: :platform_delivery_needed?
  after_create_commit :notify_human_mentions, if: -> { role == "user" }
  after_update :invalidate_context_checkpoints, if: :newly_soft_deleted?

  validates :role, presence: true, inclusion: { in: ROLES }
  validate :mentions_are_structured
  validate :content_is_present
  validate :attachments_are_storage_references

  def bookmarkable?
    role.in?(%w[user assistant])
  end

  def pinnable?
    role.in?(%w[user assistant])
  end

  def sender
    role == "user" ? sender_user : nil
  end

  def attachments_are_storage_references
    attachments = content["attachments"] if content.is_a?(Hash)
    return unless Array(attachments).any? { |attachment| attachment.respond_to?(:key?) && (attachment.key?("data") || attachment.key?(:data)) }

    errors.add(:content, I18n.t("server.errors.chat_attachments.embedded_data_not_allowed"))
  end

  def soft_delete_by!(actor, broadcast: false)
    update!(deleted_at: Time.current, deleted_by_user: actor.is_a?(User) ? actor : nil)
    broadcast_app_event if broadcast
  end

  def deleted?
    deleted_at.present?
  end

  # Returns true when the content column uses the Anthropic messages API
  # content-blocks format (the canonical representation). Legacy rows use
  # a flat hash keyed on "text", "input", or "result". Rehydrators and
  # serializers use this to handle both formats without migrating old rows.
  def canonical_content_format?
    case role
    when "assistant"
      content.is_a?(Array)
    when "tool_use", "tool_result"
      content.is_a?(Hash) && content.key?("type")
    else
      true
    end
  end

  # Single-line preview text for surfaces like the pinned-messages bar —
  # collapses whitespace/newlines and caps length so a long message can't
  # blow up a compact UI row.
  def preview_text
    extract_text_from_content.to_s.gsub(/[[:space:]]+/, " ").strip.safe_byteslice(0, PREVIEW_TEXT_MAX_BYTES)
  end

  def extract_text_from_content
    if content.is_a?(Array)
      content.filter_map { |block| block["text"] if block.is_a?(Hash) && block["type"] == "text" }.join
    elsif content.is_a?(Hash)
      content["text"].to_s
    else
      content.to_s
    end
  end

  def resolved_mentions
    return [] unless role == "user"
    return mentions unless mentions.nil?

    Mentionables::Resolver.resolve(text: extract_text_from_content, chat: chat_session)
  end

  def rendered_text_and_mentions(addressable: nil, &mentionable_lookup)
    text = extract_text_from_content.to_s
    rendered_parts = []
    rendered_mentions = []
    cursor = 0

    resolved_mentions.sort_by { |mention| mention.fetch("start") }.each do |mention|
      mentionable = if mentionable_lookup
        mentionable_lookup.call(mention["kind"], mention["id"])
      else
        Mentionables::Resolver.find(kind: mention["kind"], id: mention["id"])
      end
      next unless mentionable
      next unless addressable ? addressable.call(mentionable, chat_session) : mentionable.addressable_in?(chat_session)

      start_offset = mention.fetch("start")
      end_offset = mention.fetch("end")
      next if start_offset < cursor || end_offset > text.length

      replacement = "@#{mentionable.handle}"
      prefix = text[cursor...start_offset].to_s
      rendered_start = rendered_parts.sum(&:length) + prefix.length
      rendered_parts << prefix << replacement
      rendered_mentions << mention.merge(
        "handle" => mentionable.handle,
        "start" => rendered_start,
        "end" => rendered_start + replacement.length
      )
      cursor = end_offset
    end

    rendered_parts << text[cursor..].to_s
    [ rendered_parts.join, rendered_mentions ]
  end

  # Returns the value unchanged when it fits MAX_TOOL_RESULT_BYTES, otherwise
  # the structured truncated shape.
  def self.bounded_tool_result_payload(value, max_bytes: MAX_TOOL_RESULT_BYTES)
    return value if value.nil?

    encoded = value.is_a?(String) ? value : JSON.generate(value)
    return value if encoded.bytesize <= max_bytes

    preview = encoded.byteslice(0, max_bytes).to_s.dup.force_encoding(Encoding::UTF_8).scrub("")
    { "truncated" => true, "original_bytes" => encoded.bytesize, "preview" => preview }
  rescue JSON::GeneratorError, Encoding::UndefinedConversionError
    bounded_tool_result_payload(value.to_s.dup.force_encoding(Encoding::UTF_8).scrub(""), max_bytes: max_bytes)
  end

  private

  # Persist the receipt with the reply so a crash before output still
  # permits retry, and a crash after output cannot repeat the acknowledgment.
  def link_batch_acknowledgment
    notice = Current.proposal_batch_notice
    return unless chat_session_id == notice.chat_session_id && chat_session.current_turn_message_id == notice.id

    self.chat_turn_message = notice
  end

  def anchor_pending_action_from_tool_result
    result = content.is_a?(Hash) ? (content["content"] || content["result"]) : content
    ChatPendingAction.anchor_recent_to_tool_call!(
      chat_session: chat_session,
      pending_action_id: ChatPendingAction.pending_action_id_from_tool_result(result),
      tool_use_id: tool_use_id
    )
  end

  def bound_tool_result_content
    return unless content.is_a?(Hash) && content.key?("content")

    bounded = self.class.bounded_tool_result_payload(content["content"])
    self.content = content.merge("content" => bounded) unless bounded.equal?(content["content"])
  end

  def content_is_present
    errors.add(:content, "can't be blank") if content.nil?
  end

  def resolve_mentions_once
    return unless role == "user" && mentions.nil? && chat_session

    self.mentions = Mentionables::Resolver.resolve(text: extract_text_from_content, chat: chat_session)
  end

  def mentions_are_structured
    return if mentions.nil?
    return if mentions.is_a?(Array) && mentions.all? { |mention| mention.is_a?(Hash) && %w[kind id handle start end].all? { |key| mention.key?(key) } }

    errors.add(:mentions, "must contain structured mentions")
  end

  def newly_soft_deleted?
    saved_change_to_deleted_at? && deleted_at.present?
  end

  def invalidate_context_checkpoints
    chat_session.context_checkpoints
      .where("compacted_through_message_id >= ?", id)
      .delete_all
  end

  def broadcast_app_event
    chat = chat_session
    agent_busy = chat.agent_busy?
    tail_payload = realtime_tail_payload(chat) unless invalidate_realtime_tail

    detail_payload = if tail_payload
      {
        action: "replace_tail",
        replace_from_id: tail_payload.fetch(:replace_from_id),
        messages: tail_payload.fetch(:messages),
        turn_in_flight: chat.turn_in_flight?,
        agent_busy: agent_busy,
        turn_retry_state: App::ChatTurnRetryState.for(chat),
        stop_requested_at: chat.stop_requested_at&.iso8601,
        last_message_at: chat.last_message_at&.iso8601,
        queued_messages: chat.queued_messages_payload
      }
    else
      {
        action: "invalidate_messages",
        turn_in_flight: chat.turn_in_flight?,
        agent_busy: chat.agent_busy?,
        turn_retry_state: App::ChatTurnRetryState.for(chat),
        stop_requested_at: chat.stop_requested_at&.iso8601,
        last_message_at: chat.last_message_at&.iso8601,
        queued_messages: chat.queued_messages_payload,
        reason: invalidate_realtime_tail ? "targeted_invalidation" : "tail_payload_too_large"
      }
    end

    # Message content (and everything else only the open Chat view needs --
    # queued messages, retry state) is detail-only: it goes exclusively to
    # ChatChannel subscribers actively viewing this chat, not to every tab
    # the owner/participants have open. The recent-chats sidebar receives a
    # separate lightweight global event below with activity, turn, and
    # recipient-specific unread state, so it stays ordered without fetching
    # the complete grouped index for every message.
    AppEvents.broadcast_chat_resource(
      chat_session_id: chat_session_id,
      type: "updated",
      resource: "chat",
      id: chat_session_id,
      changed: [ "messages" ],
      payload: detail_payload
    )

    broadcast_sidebar_message_state(chat, agent_busy: agent_busy)
  end

  def broadcast_sidebar_message_state(chat, agent_busy: chat.agent_busy?)
    participant_rows = chat.chat_participants.eager_load(:user).to_a
    recipients = chat.app_event_readers.to_a
    read_at_by_user_id = participant_rows.to_h { |row| [ row.user_id, row.last_read_at ] }

    recipients.each do |recipient|
      last_read_at = read_at_by_user_id[recipient.id]
      last_read_at ||= chat.last_read_at if recipient.id == chat.user_id
      unread = chat.last_message_at.present? && (last_read_at.blank? || chat.last_message_at > last_read_at)
      AppEvents.broadcast(
        user: recipient,
        type: "updated",
        resource: "chat",
        id: chat_session_id,
        changed: [ "sidebar_message_state" ],
        payload: {
          action: "update_sidebar_message_state",
          turn_in_flight: chat.turn_in_flight?,
          agent_busy: agent_busy,
          last_message_at: chat.last_message_at&.iso8601,
          unread: unread
        }
      )
    end
  end

  def realtime_tail_payload(chat)
    tail = chat.messages
               .active
               .includes(:pending_action, proposal: [ :repository, :job, :epic, :target_epic, dependencies: [], child_proposals: [ :repository, dependencies: [] ] ])
               .order(id: :desc)
               .limit(SPA_EVENT_TAIL_SIZE)
               .to_a
               .reverse

    messages_payload = ::App::ChatMessagePayload.messages(tail, repository: chat.repository)
    return nil if ActiveSupport::JSON.encode(messages_payload).bytesize > SPA_EVENT_MAX_INLINE_BYTES

    {
      replace_from_id: tail.first&.id,
      messages: messages_payload
    }
  rescue ActiveRecord::StatementInvalid => e
    Rails.logger.warn(
      "[chat_message] realtime tail payload skipped " \
      "chat_id=#{chat.id} message_id=#{id} error=#{e.class}: #{e.message}"
    )
    nil
  end

  def record_chat_turn_state
    chat_session.record_message_turn_state!(self, trigger_turn: !skip_turn_trigger)
  end

  def enqueue_search_index
    enqueue_search_index_job(IndexChatMessageJob, id) if ChatMessageSearchIndex.indexable?(self)
  end

  def clear_suggested_next_step
    chat_session&.clear_suggested_next_step!
  end

  def platform_delivery_needed?
    role == "assistant" && chat_session.origin_platform.present?
  end

  def notify_human_mentions
    mentioned_user_ids = Array(mentions).filter_map do |mention|
      mention["id"] if mention["kind"] == "human"
    end.map(&:to_i).uniq
    mentioned_user_ids.delete(sender_user_id)
    return if mentioned_user_ids.empty?

    User.where(id: mentioned_user_ids).find_each do |mentioned_user|
      NotificationService.create_for(
        user: mentioned_user,
        kind: "chat_mention",
        repository: chat_session.repository,
        actor: sender_user,
        body: "#{sender_user&.display_name || "Someone"} mentioned you in a chat.",
        target_path: "/chats/#{chat_session_id}#message-#{id}",
        dedupe_key: "chat-mention:message:#{id}:user:#{mentioned_user.id}"
      )
    end
  end

  def deliver_to_platform
    platform = chat_session.origin_platform
    return unless PlatformDelivery::Registry.registered?(platform)

    adapter = PlatformDelivery::Registry.for(platform)
    chat_session.participants.each do |participant|
      identity = participant.platform_identities.find_by(platform: platform)
      next unless identity
      adapter.deliver(message: self, platform_identity: identity)
    end
  end
end
