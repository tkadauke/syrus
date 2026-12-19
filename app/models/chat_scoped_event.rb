class ChatScopedEvent < ApplicationRecord
  DELIVERY_STATES = %w[pending enqueued delivered dismissed failed].freeze
  DELIVERY_KINDS = %w[evaluated deterministic].freeze
  EVALUATOR_STATES = %w[pending running completed failed].freeze
  MAX_DEDUPE_KEY_LENGTH = 255
  MAX_SOURCE_KIND_LENGTH = 100
  MAX_EVALUATOR_ATTEMPTS = 3

  belongs_to :chat_session
  belongs_to :repository, optional: true
  belongs_to :job, optional: true
  belongs_to :epic, optional: true
  belongs_to :proposal, class_name: "ChatProposal", optional: true
  belongs_to :chat_message, optional: true
  belongs_to :chat_wakeup, optional: true
  has_many :delivery_messages, class_name: "ChatMessage", foreign_key: :chat_scoped_event_id, dependent: :nullify

  validates :source_kind, presence: true, length: { maximum: MAX_SOURCE_KIND_LENGTH }
  validates :delivery_state, presence: true, inclusion: { in: DELIVERY_STATES }
  validates :evaluator_state, presence: true, inclusion: { in: EVALUATOR_STATES }
  validates :delivery_kind, inclusion: { in: DELIVERY_KINDS }, allow_nil: true,
    if: -> { has_attribute?(:delivery_kind) }
  validates :dedupe_key, length: { maximum: MAX_DEDUPE_KEY_LENGTH }, allow_nil: true
  validates :payload, presence: true

  scope :pending, -> { where(delivery_state: "pending") }
  scope :delivered, -> { where(delivery_state: "delivered") }

  def pending?
    delivery_state == "pending"
  end

  def delivered?
    delivery_state == "delivered"
  end

  def deterministic? = has_attribute?(:delivery_kind) && delivery_kind == "deterministic"
  def dismissed? = delivery_state == "dismissed"
  def terminal_delivery? = delivery_state.in?(%w[delivered dismissed])

  def evaluator_pending?
    evaluator_state == "pending"
  end

  def evaluator_completed?
    evaluator_state == "completed"
  end

  def evaluator_failed?
    evaluator_state == "failed"
  end

  def mark_evaluator_running!(session_id:)
    attributes = {
      evaluator_state: "running",
      evaluator_session_id: session_id,
      evaluator_error: nil,
      evaluator_result: nil
    }
    attributes[:evaluator_attempts] = evaluator_attempts_count + 1 if has_attribute?(:evaluator_attempts)
    update!(attributes)
  end

  def record_evaluator_result!(result)
    update!(
      evaluator_state: "completed",
      evaluator_result: result,
      evaluator_error: nil,
      evaluated_at: Time.current
    )
  end

  def record_evaluator_failure!(error)
    update!(
      evaluator_state: "failed",
      evaluator_error: error.to_s,
      evaluated_at: Time.current
    )
  end

  def record_terminal_provider_failure!(provider:, error:)
    record_evaluator_result!(
      "decision" => "no_op",
      "reason" => "Scoped event evaluation stopped because the configured chat provider is unavailable.",
      "submitted_via" => "provider_configuration_failure",
      "failure" => {
        "error" => "#{error.class}: #{error.message}",
        "provider" => provider,
        "chat_session_id" => chat_session_id,
        "chat_scoped_event_id" => id,
        "terminal" => true
      }
    )
  end

  def retry_evaluator!
    return false unless pending? && evaluator_failed? && evaluator_retryable?

    update!(
      evaluator_state: "pending",
      evaluator_session_id: nil,
      evaluator_error: nil,
      evaluator_result: nil,
      evaluated_at: nil
    )
  end

  def evaluator_retryable?
    evaluator_attempts_count < MAX_EVALUATOR_ATTEMPTS
  end

  def self.record!(chat_session:, source_kind:, payload:, repository: nil, job: nil, epic: nil, proposal: nil, dedupe_key: nil,
    delivery_kind: nil, evaluator_state: nil, evaluator_result: nil, evaluated_at: nil)
    normalized_dedupe_key = dedupe_key.to_s.presence
    if normalized_dedupe_key
      existing = find_by(chat_session: chat_session, dedupe_key: normalized_dedupe_key)
      return existing if existing
    end

    attributes = {
      chat_session: chat_session,
      source_kind: source_kind,
      payload: payload,
      repository: repository,
      job: job,
      epic: epic,
      proposal: proposal,
      dedupe_key: normalized_dedupe_key
    }
    attributes[:delivery_kind] = delivery_kind if delivery_kind.present? && attribute_names.include?("delivery_kind")
    attributes[:evaluator_state] = evaluator_state if evaluator_state.present?
    attributes[:evaluator_result] = evaluator_result if evaluator_result.present?
    attributes[:evaluated_at] = evaluated_at if evaluated_at.present?

    attempts = 0
    begin
      create!(attributes)
    rescue ActiveRecord::RecordNotUnique
      raise unless normalized_dedupe_key

      existing = find_by(chat_session: chat_session, dedupe_key: normalized_dedupe_key)
      return existing if existing

      attempts += 1
      retry if attempts < 2

      raise
    end
  end

  def mark_delivered!(chat_message:)
    with_lock do
      return false if terminal_delivery?

      attributes = {
        delivery_state: "delivered",
        delivered_at: Time.current,
        chat_message: chat_message
      }
      attributes[:delivery_error] = nil if has_attribute?(:delivery_error)
      update!(attributes)
    end
    true
  end

  def mark_dismissed!(reason:)
    with_lock do
      return false if terminal_delivery?

      attributes = { delivery_state: "dismissed" }
      attributes[:dismissed_at] = Time.current if has_attribute?(:dismissed_at)
      attributes[:dismissal_reason] = reason if has_attribute?(:dismissal_reason)
      attributes[:delivery_error] = nil if has_attribute?(:delivery_error)
      update!(attributes)
    end
    true
  end

  def mark_delivery_failed!(error)
    with_lock do
      return false if terminal_delivery?

      attributes = { delivery_state: "failed" }
      if has_attribute?(:delivery_error)
        attributes[:delivery_error] = ToolPayloadRedactor.redact_text(error.to_s).safe_byteslice(0, 2_000)
      end
      update!(attributes)
    end
    true
  end

  after_update_commit :broadcast_presentation_update, if: :saved_change_to_delivery_state?

  private

  def broadcast_presentation_update
    AppEvents.broadcast_chat_resource(
      chat_session_id: chat_session_id,
      type: "updated",
      resource: "chat",
      id: chat_session_id,
      changed: [ "messages", "scoped_event_turn" ],
      payload: { action: "invalidate", reason: "scoped_event_disposition_changed" }
    )
  end

  # The guard keeps new workers compatible with a pre-migration column cache
  # during a rolling deploy. The fallback matches the behavior before the
  # retry budget was persisted.
  def evaluator_attempts_count
    has_attribute?(:evaluator_attempts) ? self[:evaluator_attempts].to_i : 0
  end
end
