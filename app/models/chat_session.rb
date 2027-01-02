class ChatSession < ApplicationRecord
  include Revisionable
  include PluginDataCleanup
  include AuthorizationCheckpointOrigin

  # Paging for agents reading a transcript through the MCP tools. The chat UI
  # does not use this -- its window is sized by rendered rows in
  # ChatMessageWindow, because a message count does not predict a height.
  MESSAGE_PAGE_SIZE = 30
  TITLE_MAX_LENGTH = 120
  SUGGESTED_NEXT_STEP_MAX_BYTES = 200
  MODES = %w[planning coding local].freeze
  # A chat an external MCP client acts in through /mcp/bridge (see
  # McpBridgeToken). The client is the agent: Syrus never runs a chat turn
  # of its own here, and there is no platform to deliver messages to.
  MCP_BRIDGE_PLATFORM = "mcp_bridge".freeze
  DAEMON_STATES = %w[connected disconnected].freeze
  EFFORT_LEVELS = %w[none medium high].freeze
  CONVERSATION_KINDS = { direct: "direct", group: "group" }.freeze

  TRIGGER_POLICIES = %w[speak_when_spoken_to].freeze

  belongs_to :user
  belongs_to :deleted_by_user, class_name: "User", optional: true

  has_many :chat_participants, dependent: :destroy
  has_many :chat_shares, dependent: :destroy
  has_many :participants, through: :chat_participants, source: :user
  has_one :owner_participant,
          -> { where(role: "owner") },
          class_name: "ChatParticipant",
          inverse_of: :chat_session

  has_many :chat_attachments, dependent: :destroy
  has_many :chat_file_attachments, dependent: :destroy
  has_many :repository_attachments,
           -> { where(attachable_type: "Repository").order(:attached_at, :id) },
           class_name: "ChatAttachment"
  has_many :job_attachments,
           -> { where(attachable_type: "Job").order(:attached_at, :id) },
           class_name: "ChatAttachment"
  has_many :epic_attachments,
           -> { where(attachable_type: "Epic").order(:attached_at, :id) },
           class_name: "ChatAttachment"
  has_many :repository_document_attachments,
           -> { where(attachable_type: "Document").order(:attached_at, :id) },
           class_name: "ChatAttachment"
  has_many :attached_repositories,
           through: :repository_attachments,
           source: :attachable,
           source_type: "Repository"
  has_many :attached_jobs,
           through: :job_attachments,
           source: :attachable,
           source_type: "Job"
  has_many :attached_epics,
           through: :epic_attachments,
           source: :attachable,
           source_type: "Epic"
  has_many :attached_repository_documents,
           through: :repository_document_attachments,
           source: :attachable,
           source_type: "Document"
  has_many :messages, class_name: "ChatMessage", dependent: :destroy, inverse_of: :chat_session
  has_many :active_messages,
           -> { active },
           class_name: "ChatMessage",
           foreign_key: :chat_session_id,
           inverse_of: :chat_session
  has_many :context_checkpoints, class_name: "ChatContextCheckpoint", dependent: :destroy
  has_many :scoped_events, class_name: "ChatScopedEvent", dependent: :destroy
  has_many :mcp_tool_usages, dependent: :nullify
  has_many :mcp_bridge_tokens, dependent: :nullify
  has_many :chat_queued_messages, class_name: "ChatQueuedMessage", dependent: :destroy
  has_many :queued_messages, -> { pending.order(:created_at, :id) }, class_name: "ChatQueuedMessage"
  has_many :scratchpad_items, -> { ordered }, class_name: "ChatScratchpadItem", dependent: :destroy
  has_many :video_walkthroughs, class_name: "VideoWalkthroughs::Walkthrough", dependent: :destroy
  has_many :chat_shell_commands, dependent: :destroy
  has_many :runtime_sessions, dependent: :destroy
  has_many :wakeups, class_name: "ChatWakeup", dependent: :destroy
  has_many :chat_loops, dependent: :destroy

  def active_loop
    chat_loops.where(status: ChatLoop::NON_TERMINAL_STATUSES).order(id: :desc).first
  end
  has_many :scheduled_messages, class_name: "ScheduledChatMessage", dependent: :destroy
  has_many :agent_questions, class_name: "ChatAgentQuestion", dependent: :destroy
  has_many :turn_auto_retry_attempts, class_name: "ChatTurnAutoRetryAttempt", dependent: :destroy
  has_many :chat_goals, dependent: :destroy
  has_many :chat_spend_entries, dependent: :destroy
  has_one :agent, as: :resumable, dependent: :destroy
  has_one :active_goal,
          -> { non_terminal.order(created_at: :desc, id: :desc) },
          class_name: "ChatGoal",
          inverse_of: :chat_session
  has_many :bookmarks,
           -> { where(chat_messages: { deleted_at: nil }).order("chat_messages.created_at ASC", "chat_messages.id ASC", "chat_bookmarks.id ASC") },
           through: :messages,
           source: :bookmarks
  has_many :proposals, class_name: "ChatProposal", dependent: :destroy
  has_many :proposal_batches, class_name: "ChatProposalBatch", dependent: :delete_all
  has_many :pending_actions, class_name: "ChatPendingAction", dependent: :nullify
  has_many :pending_action_groups, dependent: :destroy
  has_many :permission_leases, dependent: :nullify
  has_one :provider_session, as: :resumable, dependent: :destroy
  has_one :provider_session_metadata,
          -> { metadata_only },
          as: :resumable,
          class_name: "ProviderSession"
  has_many :preview_panels, dependent: :destroy
  has_one :linked_job, class_name: "Job", foreign_key: :linked_chat_id, inverse_of: :linked_chat, dependent: :nullify
  has_one :local_daemon_session, dependent: :destroy

  # MySQL 8 rejects defaults on JSON columns, so seed `{}` on new records
  # via after_initialize instead of a column default. Existing rows were
  # backfilled by the AddArtifactsToChatSessions migration.
  after_initialize :default_artifacts, if: :new_record?
  after_update_commit :broadcast_updated_header, if: :header_previously_changed?
  before_validation :seed_chat_provider, on: :create
  after_create :attach_initial_repository
  after_create :add_owner_participant
  after_create :copy_initial_hidden_at_to_owner_participant
  after_create :ensure_agent_record!
  before_destroy :destroy_legacy_pending_actions, prepend: true
  # Filesystem + FTS cleanup is deliberately NOT done here: it runs
  # post-commit on the worker via ChatSessionCleanupJob, so a rollback
  # can't leave irreversible side effects behind and the rm_rf happens
  # on the pod that actually mounts the workspace PVC. Chat deletion is
  # a soft-delete (see #soft_delete_by!) so this fires on the deleted_at
  # transition instead of an actual row destroy; a real #destroy! (e.g.
  # from the console) still triggers the same cleanup.
  after_destroy_commit :enqueue_cleanup_job
  # A distinct method (rather than reusing :enqueue_cleanup_job) is
  # deliberate: ActiveSupport::Callbacks identifies a callback by its
  # filter symbol, so registering the same symbol via both
  # after_destroy_commit and after_update_commit merges them into ONE
  # callback whose :if guards are ANDed together — silently breaking the
  # destroy-triggered cleanup once an update-only guard was added.
  after_update_commit :enqueue_cleanup_job_on_soft_delete, if: -> { saved_change_to_deleted_at? && deleted_at.present? }

  validates :title, length: { maximum: TITLE_MAX_LENGTH }, allow_nil: true
  validates :cumulative_input_tokens,
            numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :cumulative_output_tokens,
            numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :cumulative_cost_usd,
            numericality: { greater_than_or_equal_to: 0 }
  validates :daily_cost_usd,
            numericality: { greater_than_or_equal_to: 0 },
            if: -> { has_attribute?(:daily_cost_usd) }
  enum :mode, { planning: "planning", coding: "coding", local: "local" }, validate: { allow_nil: true }

  # Runtime Sessions (DOC-17) run against the chat's repository workspace,
  # which Coding Mode checkouts and repositories attached to a planning or
  # coworker chat both provide. Local Mode drives its own daemon instead.
  def runtime_sessions_supported?
    !local?
  end
  # scopes: false — an auto-generated `.group` scope would shadow
  # ActiveRecord's GROUP BY `group` method, which admin chat listing
  # relies on (Api::V1::Admin::ChatsController#index).
  enum :conversation_kind, CONVERSATION_KINDS, scopes: false, validate: true
  validate :conversation_kind_is_immutable, if: -> { persisted? && conversation_kind_changed? }

  validates :chat_provider, presence: true, if: :persisted?
  validates :chat_provider, inclusion: { in: -> { User.chat_providers } }, allow_nil: true
  validates :chat_model, length: { maximum: 100 }, allow_nil: true
  validates :local_daemon_state, inclusion: { in: DAEMON_STATES }, allow_nil: true
  validates :chat_effort, inclusion: { in: EFFORT_LEVELS }, allow_nil: true
  validates :share_token, uniqueness: true, allow_nil: true
  enum :trigger_policy, { speak_when_spoken_to: "speak_when_spoken_to" }, validate: true

  normalizes :chat_provider, with: ->(value) { value.to_s.strip.presence }
  normalizes :chat_model, with: ->(value) { value.to_s.strip.presence }
  normalizes :mode, with: ->(value) { value.to_s.strip.presence }
  normalizes :system_kind, with: ->(value) { value.to_s.strip.presence }

  scope :attached_to_repository, ->(repository) {
    joins(:chat_attachments)
      .where(chat_attachments: { attachable_type: "Repository", attachable_id: repository.id })
  }
  scope :visible, -> { where(hidden_at: nil) }
  scope :hidden, -> { where.not(hidden_at: nil) }
  scope :active, -> { where(deleted_at: nil) }
  scope :deleted, -> { where.not(deleted_at: nil) }
  scope :ordinary_chats, -> { where(system_kind: nil) }

  def shared_with?(user)
    chat_shares.exists?(target: user)
  end

  def self.fallback_title_for(repository)
    return unless repository

    repository.try(:name).presence || repository.try(:slug).presence
  end

  def self.for_platform(user:, platform:)
    existing = joins(:chat_participants)
      .where(origin_platform: platform, chat_participants: { user_id: user.id })
      .first
    return existing if existing

    transaction do
      session = create!(
        user: user,
        trigger_policy: "speak_when_spoken_to",
        origin_platform: platform
      )
      session
    end
  end

  def user
    return @owner_user_memo if defined?(@owner_user_memo) && @owner_user_memo

    owner = if chat_participants.loaded?
      chat_participants.target.find { |participant| participant.role == "owner" }
    else
      owner_participant
    end
    @owner_user_memo = owner&.user || super
  end

  # The owner memo above must not outlive a change of owner.
  def user=(value)
    clear_owner_user_memo
    super
  end

  def user_id=(value)
    clear_owner_user_memo
    super
  end

  def clear_owner_user_memo
    remove_instance_variable(:@owner_user_memo) if defined?(@owner_user_memo)
  end
  private :clear_owner_user_memo

  def title_pending?
    title.blank? && ChatMessage.where(chat_session_id: id, role: "user").exists?
  end

  # An explicit rename (user-initiated or via the rename_chat MCP tool)
  # always wins over an earlier failed-generation fallback, so clear the
  # flag that would otherwise make ChatTitleJob eligible to overwrite it.
  def rename!(new_title)
    update!(title: new_title, title_auto_fallback: false)
  end

  def soft_delete_by!(actor)
    transaction do
      lock!
      now = Time.current
      update!(
        deleted_at: now,
        share_token: nil,
        deleted_by_user: actor.is_a?(User) ? actor : nil,
        stop_requested_at: now,
        current_turn_message_id: nil,
        turn_in_flight: false
      )
      chat_shares.destroy_all
      wakeups.pending.update_all(state: "cancelled", updated_at: now)
    end
  end

  def independently_archivable?
    !respond_to?(:managed_chat_archive?) || !managed_chat_archive?
  end

  def restore_from_archive!
    with_lock do
      next false unless deleted?

      # An interrupted loop never reaches normal turn finalization. Leave
      # the next iteration to an explicit resume, including for legacy archives.
      chat_loops.where(turn_in_flight: true).lock.each do |loop_record|
        loop_record.turn_in_flight = false
        loop_record.active? ? loop_record.pause! : loop_record.save!
      end

      # A delayed job for an old message must stay cancelled even after the
      # transient stop request is cleared and new turns can run again.
      update!(deleted_at: nil, deleted_by_user: nil, stop_requested_at: nil, share_token: nil,
        current_turn_message_id: nil, turn_in_flight: false,
        archived_through_message_id: messages.maximum(:id))
      ActiveRecord.after_all_transactions_commit { ChatSessionRestoreJob.perform_later(id) }
      true
    end
  end

  def archived_turn?(message_id)
    deleted? || (archived_through_message_id.present? && message_id.to_i <= archived_through_message_id)
  end

  def ensure_agent_record!
    Agent.find_or_create_for!(self)
  end

  def mcp_bridge? = origin_platform == MCP_BRIDGE_PLATFORM

  def deleted?
    deleted_at.present?
  end

  def repository=(repository)
    @initial_repository = repository
    reset_repository_memo
  end

  def reload(*)
    reset_repository_memo
    clear_owner_user_memo
    super
  end

  # Drops the memoized effective repository; called whenever attachments
  # change on this instance so `repository` never serves a stale answer.
  def reset_repository_memo
    @repository_memo = nil
    @repository_memoized = false
    association(:attached_repositories).reset if association(:attached_repositories).loaded?
  end

  # The most recently attached repository is the operator's current intent
  # (e.g. attaching repo B after repo A is a correction, not an addition) --
  # this is the effective repository for the Files tab, coding checkouts,
  # and relay routing. attached_repositories itself stays in attachment
  # order for context/prompt surfaces that intentionally show every
  # attached repository.
  def repository
    return @repository_memo if @repository_memoized

    @repository_memo = resolve_repository
    @repository_memoized = true
    @repository_memo
  end

  def resolve_repository
    if respond_to?(:coworker_workspace_repository)
      workspace_repository = coworker_workspace_repository
      return workspace_repository if workspace_repository
    end

    if association(:repository_attachments).loaded?
      return repository_attachments.last&.attachable || @initial_repository
    end

    attached_repositories.load.last || @initial_repository
  end

  def repository_id
    repository&.id
  end

  # Read-or-default convenience for artifact access, mirroring
  # Workflow#artifact. Nil-safe against a freshly-created ChatSession
  # whose `artifacts` column hasn't been touched yet.
  def artifact(key)
    (artifacts || {})[key.to_s]
  end

  # Append-only artifact write, mirroring Workflow#set_artifact!.
  def set_artifact!(key, value)
    self.artifacts = (artifacts || {}).merge(key.to_s => value)
    save!
  end

  def effective_chat_provider
    chat_provider.presence || "claude"
  end

  def pin_chat_provider!(provider = nil, broadcast: true)
    return chat_provider if chat_provider.present?

    resolved_provider = provider.to_s.strip.presence || initial_chat_provider

    unless User.chat_providers.include?(resolved_provider)
      errors.add(:chat_provider, "is not included in the list")
      raise ActiveRecord::RecordInvalid, self
    end

    if broadcast
      update!(chat_provider: resolved_provider)
    else
      update_columns(chat_provider: resolved_provider)
      self.chat_provider = resolved_provider
    end

    chat_provider
  end

  def initial_chat_provider
    routing_selection.provider
  end

  # AgentRole whose provider-routing rules apply to this chat.
  def routing_role
    case mode
    when "coding" then AgentRole::CHAT_CODING
    when "local" then AgentRole::CHAT_LOCAL
    else AgentRole::CHAT_PLANNER
    end
  end

  # The routed provider account pinned when this chat was created, if any.
  def pinned_provider_account_id
    (artifacts || {}).dig("provider_routing", "account_id").presence
  end

  def workspace_root
    ChatWorkspace.path_for(self)
  end

  def attached_documents
    records = attached_records_for("Document")
    records.to_a
  end

  def seed_chat_provider
    return if chat_provider.present?

    selection = routing_selection
    self.chat_provider = selection.provider
    self.artifacts = (artifacts || {}).merge("provider_routing" => selection.pin_payload)
  end

  def routing_selection
    @routing_selection ||= ProviderRouting::ChatSelector.call(user: user, repository: repository, role: routing_role)
  end

  def attached_documents_in_scope
    repository_ids = attached_repositories.ids + attached_jobs.includes(:repository).map(&:repository_id)
    document_ids = attached_documents.map(&:id)

    Document
      .where(user_id: user_id)
      .where(attachable_type: "Repository", attachable_id: repository_ids.uniq)
      .or(Document.where(user_id: user_id, id: document_ids))
      .distinct
  end

  def turn_in_flight?
    self[:turn_in_flight]
  end

  def record_message_turn_state!(message, trigger_turn: true)
    in_flight = current_turn_message_id.present? || (message.role == "user" && trigger_turn)
    update_columns(
      turn_in_flight: in_flight,
      last_message_at: message.created_at || Time.current
    )
    self.last_message_at = message.created_at || Time.current
    self.turn_in_flight = in_flight
  end

  def recalculate_turn_state!
    next_value = current_turn_message_id.present?

    update_columns(turn_in_flight: next_value)
    self.turn_in_flight = next_value
    next_value
  end

  # Records which message the running turn is for. `turn_in_flight` only says
  # that *a* turn is running; callers that need to know *which* one -- notably
  # MCP invocation tokens, which are scoped to a turn's message -- cannot infer
  # it from the message log, because a turn can be started by a non-user
  # message (a proposal confirmation, for example) and system messages are
  # appended throughout a turn.
  #
  # `job_id:` is the calling ChatTurnJob's own ActiveJob id, so its own queue
  # execution is not mistaken for the recorded turn still being live.
  def begin_turn_for!(message, job_id: nil)
    transaction do
      lock!
      return false if archived_turn?(message.id)

      if current_turn_message_id.present?
        liveness = ChatTurnLiveness.new(self)
        return false if liveness.live_agent_process? || liveness.pending_chat_turn_job?(except_job_id: job_id)
      end

      update_columns(current_turn_message_id: message.id, turn_in_flight: true)
      self.current_turn_message_id = message.id
      self.turn_in_flight = true
    end

    true
  end

  def end_turn_for!(message)
    # Only clear our own turn: a newer turn may already have claimed the slot,
    # and clearing that one would make its token look like it belongs to an
    # ended turn.
    updated = self.class
      .where(id: id, current_turn_message_id: message.id)
      .update_all(current_turn_message_id: nil, turn_in_flight: false)
    return if updated.zero?

    self.current_turn_message_id = nil
    self.turn_in_flight = false
  end

  # Lowers a busy flag no turn owns: no claimed turn is recorded and no
  # ChatTurnJob other than `except_job_id` is still queued or running for this
  # chat. Called by a ChatTurnJob that ends without claiming its turn. It only
  # ever lowers the flag, so it cannot hide a turn that does own it.
  def settle_unclaimed_turn!(except_job_id: nil)
    transaction do
      lock!
      return false unless self[:turn_in_flight]
      return false if current_turn_message_id.present?
      return false if ChatTurnLiveness.new(self).other_chat_turn_job?(except_job_id:)

      update_columns(turn_in_flight: false)
      self.turn_in_flight = false
    end

    true
  end

  def fail_current_turn!
    update_columns(current_turn_message_id: nil, turn_in_flight: false)
    self.current_turn_message_id = nil
    self.turn_in_flight = false
  end

  def agent_busy?
    live_agents = SpawnedProcess.live_agent
    live_agents.where(chat_session_id: id).or(live_agents.where(workdir: workspace_root.to_s)).exists?
  end

  def shell_command_in_flight?
    chat_shell_commands.running.exists?
  end

  def cumulative_cost
    cumulative_cost_usd.to_d
  end

  def daily_cost
    daily_cost_usd.to_d
  end

  def record_turn_usage!(result, at: Time.current, agent_provider: effective_chat_provider)
    updates = {}
    updates[:cumulative_input_tokens] = cumulative_input_tokens + result.input_tokens.to_i if result.input_tokens
    updates[:cumulative_output_tokens] = cumulative_output_tokens + result.output_tokens.to_i if result.output_tokens
    if result.cost_usd
      cost = result.cost_usd.to_d
      today = at.to_date
      updates[:cumulative_cost_usd] = cumulative_cost + cost
      updates[:daily_cost_date] = today
      updates[:daily_cost_usd] = daily_cost_date == today ? daily_cost + cost : cost
    end
    transaction do
      update!(updates) if updates.any?
      if result.cost_usd.to_d.positive?
        chat_spend_entries.create!(
          user: user,
          incurred_at: at,
          cost_usd: result.cost_usd,
          agent_provider: agent_provider
        )
      end
    end
  end

  def broadcast_header
    broadcast_app_header_update
  end

  # Chat controls are rendered by React from typed app-event payloads.
  # ChatMessage tail events already carry the active-turn state, so
  # callers can suppress this duplicate event when appropriate.
  def broadcast_controls(app_event: true, switching_provider: false)
    broadcast_app_controls_update(switching_provider: switching_provider) if app_event
  end

  def queued_messages_payload
    messages = queued_messages.select(&:visible_queued_draft?)
    ChatAttachmentRef.preload(messages)
    messages.map do |message|
      draft = message.draft_content
      {
        id: message.id,
        action_revision: message.updated_at.utc.iso8601(6),
        text: draft.text,
        attachments: draft.attachments,
        created_at: message.created_at&.iso8601,
        app_update_path: "/api/v1/app/chats/#{id}/queued_messages/#{message.id}",
        app_delete_path: "/api/v1/app/chats/#{id}/queued_messages/#{message.id}"
      }
    end
  end

  def scratchpad_items_payload
    items = scratchpad_items.to_a
    ChatAttachmentRef.preload(items)
    items.map do |item|
      draft = item.draft_content
      {
        id: item.id,
        action_revision: item.updated_at.utc.iso8601(6),
        content: draft.text,
        text: draft.text,
        attachments: draft.attachments,
        app_update_path: "/api/v1/app/chats/#{id}/scratchpad_items/#{item.id}",
        app_delete_path: "/api/v1/app/chats/#{id}/scratchpad_items/#{item.id}"
      }
    end
  end

  def agent_questions_payload
    agent_questions.active.filter_map do |question|
      questions_payload = question.questions_payload
      next if questions_payload.empty?

      {
        id: question.id,
        chat_scoped_event_id: question.chat_scoped_event_id,
        questions: questions_payload,
        asked_at: question.asked_at&.iso8601,
        app_answer_path: "/api/v1/app/chats/#{id}/agent_questions/#{question.id}/answer"
      }
    end
  end

  def broadcast_app_header_update
    repository = self.repository
    effective_provider = effective_chat_provider
    broadcast_to_participants(
      type: "updated",
      resource: "chat",
      id: id,
      changed: [ "header" ],
      revision: entity_revision,
      payload: {
        action: "update_header",
        chat: {
          title: title,
          title_pending: title_pending?,
          system_kind: system_kind,
          pinned_context: pinned_context,
          chat_provider: effective_provider,
          effective_chat_provider: effective_provider,
          effective_chat_provider_label: App::Presentation.agent_provider_label(effective_provider),
          provider_availability: App::ProviderAvailability.for_user(user, effective_provider),
          chat_model: chat_model,
          mode: mode,
          local_daemon_state: local_daemon_state,
          local_daemon_repo: local_daemon_repo,
          local_daemon_branch: local_daemon_branch,
          repository: repository ? { id: repository.id, slug: repository.slug } : nil,
          stop_requested_at: stop_requested_at&.iso8601,
          cumulative_input_tokens: cumulative_input_tokens.to_i,
          cumulative_output_tokens: cumulative_output_tokens.to_i,
          cumulative_cost_usd: cumulative_cost.to_f,
          coding_checkout_uncommitted: coding_checkout_uncommitted?
        }
      }
    )
  end

  def broadcast_app_job_status_update(job_id)
    broadcast_app_job_status_updates([ job_id ])
  end

  # One "job_status_changed" event per Job and reader. The status list is
  # the chat's, not the Job's, so it is read once per reader however many of
  # the chat's Jobs changed.
  def broadcast_app_job_status_updates(job_ids)
    app_event_readers.find_each do |recipient|
      visible_ids = Job.visible_to(recipient).where(id: job_ids).pluck(:id).to_set
      items = visible_ids.any? ? ChatJobStatusQuery.items(self, user: recipient) : []
      job_ids.each do |job_id|
        visible = visible_ids.include?(job_id)
        status_item = if visible
          items.find do |item|
            item[:job_id] == job_id || item[:children]&.any? { |child| child[:job_id] == job_id }
          end
        end
        payload = { action: "job_status_changed" }
        payload.merge!(job_id:, item: status_item) if visible
        AppEvents.broadcast(
          user: recipient,
          type: "chat.updated",
          resource: "chat",
          id: id,
          payload: payload.compact
        )
      end
    end
  end

  def broadcast_app_chat_model_header_update
    broadcast_to_participants(
      type: "updated",
      resource: "chat",
      id: id,
      changed: [ "header" ],
      payload: {
        action: "update_header",
        chat: {
          chat_model: chat_model
        }
      }
    )
  end

  # Stores the agent's tab-completable next-step suggestion, clamped to
  # SUGGESTED_NEXT_STEP_MAX_BYTES via safe_byteslice so multibyte
  # characters are never split. Returns the stored text, or nil when the
  # clamped text is blank.
  def record_suggested_next_step!(text)
    clamped = text.to_s.strip.safe_byteslice(0, SUGGESTED_NEXT_STEP_MAX_BYTES).to_s.strip
    return if clamped.blank?

    update!(suggested_next_step: clamped)
    broadcast_app_suggestion_update
    clamped
  end

  def clear_suggested_next_step!
    return if suggested_next_step.blank?

    update!(suggested_next_step: nil)
    broadcast_app_suggestion_update
  end

  def broadcast_daemon_status(status, repo: nil, branch: nil)
    payload = {
      action: "update_header",
      chat: {
        local_daemon_state: status,
        local_daemon_repo: status == "connected" ? (repo || local_daemon_repo) : nil,
        local_daemon_branch: status == "connected" ? (branch || local_daemon_branch) : nil
      }
    }
    broadcast_to_participants(
      type: "updated",
      resource: "chat",
      id: id,
      changed: [ "daemon" ],
      payload: payload
    )
  end

  def daemon_connected?
    daemon_connected
  end

  def broadcast_app_suggestion_update
    broadcast_to_participants(
      type: "updated",
      resource: "chat",
      id: id,
      changed: [ "suggestion" ],
      payload: {
        action: "update_suggestion",
        suggested_next_step: suggested_next_step
      }
    )
  end

  def broadcast_app_controls_update(switching_provider: false)
    broadcast_to_participants(
      type: "updated",
      resource: "chat",
      id: id,
      changed: [ "controls" ],
      payload: {
        action: "update_controls",
        turn_in_flight: turn_in_flight?,
        agent_busy: agent_busy?,
        turn_retry_state: App::ChatTurnRetryState.for(self),
        stop_requested_at: stop_requested_at&.iso8601,
        switching_provider: switching_provider,
        queued_messages: queued_messages_payload,
        scratchpad_items: scratchpad_items_payload
      }
    )
  end

  def resolve_mentions(text)
    Mentionables::Resolver.resolve(text: text, chat: self)
  end

  def agent_addressed?(message_or_mentions)
    mentions = if message_or_mentions.is_a?(ChatMessage)
      message_or_mentions.resolved_mentions
    elsif message_or_mentions.is_a?(Array)
      message_or_mentions
    else
      # Compatibility for callers reading messages created before structured
      # mentions existed. New messages always pass their resolved mentions.
      resolve_mentions(message_or_mentions)
    end

    mentions.any? do |mention|
      mentionable = Mentionables::Resolver.find(kind: mention["kind"], id: mention["id"])
      mentionable&.agentic? && mentionable.addressable_in?(self)
    end
  end

  # Computed live from current human headcount, not a stored/toggleable
  # setting: chats with 0-1 participants always trigger the agent; chats
  # with 2+ participants require an explicit mention of an addressable agent
  # on every message.
  def should_trigger_agent?(message_or_mentions, participant_count: nil)
    mentions = if message_or_mentions.is_a?(ChatMessage)
      message_or_mentions.resolved_mentions
    elsif message_or_mentions.is_a?(Array)
      message_or_mentions
    else
      resolve_mentions(message_or_mentions)
    end
    return false if mentions.any? do |mention|
      mentionable = Mentionables::Resolver.find(kind: mention["kind"], id: mention["id"])
      mentionable&.delegates_chat_turn?(self)
    end

    decision = ChatIdentityContributions.trigger_decision(
      chat_session: self,
      message: message_or_mentions.is_a?(Array) ? nil : message_or_mentions,
      mentions: mentions
    )
    return decision.fetch("trigger") if decision

    (participant_count || chat_participants.count) <= 1 || agent_addressed?(mentions)
  end

  def participants_payload
    participants = chat_participants.load_target
    ActiveRecord::Associations::Preloader.new(records: participants, associations: :user).call
    participants = participants.sort_by { |participant| [ participant.joined_at, participant.id ] }
    participants.map do |participant|
      {
        id: participant.user_id,
        name: participant.user.display_name,
        avatar_url: participant.user.avatar_url,
        role: participant.role
      }
    end
  end

  # `recipients` lets callers notify a user who is no longer a
  # participant by the time this fires (e.g. a just-removed member) —
  # the default falls back to the current live participant set.
  def broadcast_participants_update!(recipients: nil)
    broadcast_to_participants(
      recipients: recipients,
      type: "updated",
      resource: "chat",
      id: id,
      changed: [ "participants" ],
      payload: {
        action: "update_participants",
        conversation_kind: conversation_kind,
        participants: participants_payload
      }
    )
  end

  private

  def destroy_legacy_pending_actions
    pending_actions.where(request_kind: "legacy_action").destroy_all
  end

  def broadcast_to_participants(recipients: nil, **event_args)
    (recipients || app_event_readers).each do |p|
      AppEvents.broadcast(user: p, **event_args)
    end
  end

  # AppUserChannel recipients must match the same read policy used by the
  # REST endpoints: owner/participants plus user-targeted shares.
  def app_event_readers
    participant_ids = chat_participants.select(:user_id)
    shared_user_ids = chat_shares.where(target_type: "User").select(:target_id)
    User.where(id: user_id).or(User.where(id: participant_ids)).or(User.where(id: shared_user_ids))
  end
  public :app_event_readers

  def add_owner_participant
    chat_participants.create!(user: user, role: "owner", joined_at: created_at)
  end

  # Compatibility for imports and older callers that still seed the legacy
  # session-level value. Runtime hide/unhide writes only participant state.
  def copy_initial_hidden_at_to_owner_participant
    chat_participants.find_by!(role: "owner").update!(hidden_at: hidden_at) if hidden_at.present?
  end

  def default_artifacts
    self.artifacts ||= {}
  end

  def header_previously_changed?
    non_model_header_previously_changed? ||
      saved_change_to_chat_model?
  end

  def non_model_header_previously_changed?
    saved_change_to_title? ||
      saved_change_to_pinned_context? ||
      saved_change_to_chat_provider? ||
      saved_change_to_mode? ||
      saved_change_to_local_daemon_state? ||
      saved_change_to_local_daemon_repo? ||
      saved_change_to_local_daemon_branch? ||
      saved_change_to_cumulative_input_tokens? ||
      saved_change_to_cumulative_output_tokens? ||
      saved_change_to_cumulative_cost_usd? ||
      saved_change_to_coding_checkout_uncommitted?
  end

  def broadcast_updated_header
    if saved_change_to_chat_model? && !non_model_header_previously_changed?
      broadcast_app_chat_model_header_update
    else
      broadcast_header
    end
  end

  def attach_initial_repository
    return unless @initial_repository

    chat_attachments.create!(attachable: @initial_repository, suppress_header_broadcast: true)
  end

  def enqueue_cleanup_job
    ChatSessionCleanupJob.perform_later(id, workspace_path)
  end
  alias_method :enqueue_cleanup_job_on_soft_delete, :enqueue_cleanup_job

  def conversation_kind_is_immutable
    errors.add(:conversation_kind, "cannot be changed after creation")
  end

  def attached_records_for(type)
    klass = type.safe_constantize
    return [] unless klass

    klass.where(id: chat_attachments.where(attachable_type: type).select(:attachable_id))
  end
end
