# One row per worker that has ever connected a runtime relay daemon. The row
# is the cross-process source of truth for "is this worker's daemon connected":
# the web process holding the WebSocket updates it, and every other process
# (another web pod, the chat sidecar, a job) only reads it.
class RuntimeRelayDaemon < ApplicationRecord
  # A connected daemon pings every few seconds; two missed intervals mean the
  # connection is gone even if the hub never saw it close (process killed).
  STALE_AFTER = 45.seconds

  attribute :capabilities, :json, default: -> { {} }
  attribute :handlers, :json, default: -> { [] }
  attribute :sessions, :json, default: -> { [] }

  validates :worker_key, presence: true, uniqueness: true

  scope :connected, -> {
    where(disconnected_at: nil, revoked_at: nil).where.not(connection_id: nil).where("last_seen_at > ?", STALE_AFTER.ago)
  }

  def self.with_worker_lock(worker_key)
    transaction do
      # An insert that skips a duplicate is the only atomic way to establish
      # the lock row when hello and revocation are the first two writers.
      # create_or_find_by! cannot be used because the uniqueness validation
      # rejects its speculative insert before the database constraint can win.
      insert_all([ { worker_key: worker_key } ]) # rubocop:disable Rails/SkipsModelValidations
      daemon = lock.find_by!(worker_key: worker_key)
      yield daemon
    end
  end

  def self.revoke_worker!(worker_key, at: Time.current)
    with_worker_lock(worker_key) do |daemon|
      daemon.update!(revoked_at: at, connection_id: nil, disconnected_at: at)
    end
  end

  def connected?
    connection_id.present? && disconnected_at.nil? && revoked_at.nil? &&
      last_seen_at.present? && last_seen_at > STALE_AFTER.ago
  end

  def revoked? = revoked_at.present?
end
