# A relay RPC in flight. The caller may be any server process while the daemon
# is connected to exactly one web process, so the call is a durable row: the
# caller inserts it and waits, the hub that owns the daemon's connection
# dispatches it and records the daemon's answer.
class RuntimeRelayCall < ApplicationRecord
  RETENTION = 24.hours
  STATES = %w[pending dispatched completed failed expired cancelled].freeze
  TERMINAL_STATES = %w[completed failed expired cancelled].freeze

  attribute :params, :json, default: -> { {} }

  validates :call_id, :worker_key, :handler_key, :method_name, :deadline_at, presence: true
  validates :state, inclusion: { in: STATES }

  scope :for_worker, ->(worker_key) { where(worker_key: worker_key) }
  scope :open_calls, -> { where(state: %w[pending dispatched]) }
  scope :prunable, ->(before: RETENTION.ago) { where(state: TERMINAL_STATES).where(completed_at: ...before) }

  def terminal? = TERMINAL_STATES.include?(state)
  def expired_by_deadline?(now = Time.current) = deadline_at <= now
end
