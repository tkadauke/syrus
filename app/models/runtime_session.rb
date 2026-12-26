class RuntimeSession < ApplicationRecord
  include PluginDataCleanup

  STATES = %w[starting building running idle failed stopping stopped].freeze

  belongs_to :repository
  belongs_to :chat_session, optional: true
  belongs_to :job, optional: true
  belongs_to :workflow, optional: true
  belongs_to :run, optional: true

  has_many :runtime_control_leases, dependent: :destroy
  # Only the live input-mode leases the payloads need; lets list endpoints
  # preload them in one query instead of one lease lookup per session.
  has_many :active_input_leases, -> { active.for_mode("input") }, class_name: "RuntimeControlLease", inverse_of: :runtime_session

  attribute :capabilities, :json, default: -> { {} }
  attribute :metadata, :json, default: -> { {} }

  validates :workspace_ref, :provider_key, :display_name, presence: true
  validates :state, inclusion: { in: STATES }
  validate :execution_ownership_is_consistent

  after_update_commit :clear_finished_relay_byte_channel, if: :relay_session_just_finished?

  scope :active, -> { where.not(state: %w[failed stopped]) }
  scope :primary, -> { where(primary: true) }
  scope :for_provider, ->(provider_key) { where(provider_key: provider_key) }

  def active? = !%w[failed stopped].include?(state)
  def failed? = state == "failed"
  def stopped? = state == "stopped"

  # The agent's currently active input-mode control lease, if any — the gate
  # DOC-17 requires before delivering pointer/keyboard/touch/etc. events on
  # this session's behalf.
  def active_agent_input_lease
    return active_input_leases.find { |lease| lease.owner == "agent" } if association(:active_input_leases).loaded?

    runtime_control_leases.active.held_by("agent").for_mode("input").first
  end

  # The given operator's active input lease, if any. Uses the preloaded
  # active_input_leases when present.
  def active_user_input_lease(owner_ref)
    if association(:active_input_leases).loaded?
      return active_input_leases.find { |lease| lease.owner == "user" && lease.owner_ref == owner_ref }
    end

    runtime_control_leases.active.held_by("user").for_mode("input").find_by(owner_ref: owner_ref)
  end

  def agent_input_lease_active?
    active_agent_input_lease.present?
  end

  # The worker whose relay daemon owns this session's provider resource, or
  # nil when the provider runs in-process. Stored in metadata so no provider
  # needs to know the column layout.
  RELAY_WORKER_METADATA_KEY = "relay_worker_key".freeze

  def relay_worker_key = metadata[RELAY_WORKER_METADATA_KEY].presence

  def current_runtime_operation = RuntimeSessions::Operation.current(self)
  def runtime_operation_logs = RuntimeSessions::Operation.logs(self)

  private

  def relay_session_just_finished?
    saved_change_to_state? && state.in?(%w[failed stopped]) && relay_worker_key.present?
  end

  def clear_finished_relay_byte_channel
    RuntimeRelay::ByteChannel.clear(relay_worker_key, id)
  end

  def execution_ownership_is_consistent
    return if job.nil? && workflow.nil? && run.nil?

    errors.add(:job, :required_for_runtime_execution) unless job
    errors.add(:workflow, :runtime_job_mismatch) if workflow && workflow.job_id != job_id
    errors.add(:run, :runtime_job_mismatch) if run && run.job_id != job_id
    errors.add(:run, :runtime_workflow_mismatch) if run && workflow && run.workflow_id != workflow_id
  end
end
