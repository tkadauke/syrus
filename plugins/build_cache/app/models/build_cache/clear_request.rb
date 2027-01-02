# A confirmable, audited request to clear (all, or a scoped subset of) the
# shared sccache compiler-cache bucket . Mirrors this codebase's
# existing pending-action pattern (see ChatPendingAction) for destructive
# admin operations: create a pending record with a required audit reason,
# require a separate explicit confirm step to actually execute, and log the
# outcome to AdminAction. Deliberately not routed through ChatPendingAction
# itself — that model is chat_session-scoped, and this is a plain admin-UI
# surface with no chat involved.
module BuildCache
  class ClearRequest < Syrus::Host::Record
    self.table_name = "build_cache_clear_requests"

    SCOPES = %w[ full partial xcode_local ].freeze
    STATES = %w[ pending confirmed cancelled ].freeze
    PENDING_UNIQUENESS_KEY = "pending".freeze
    EmptyOutcome = Data.define(:deleted_count, :bytes_freed, :truncated, :delete_error_count)

    belongs_to :user

    enum :state, STATES.index_with(&:itself), validate: true

    before_validation :normalize_older_than_days
    before_validation :sync_pending_uniqueness_key

    validates :scope, inclusion: { in: SCOPES }
    validates :reason, presence: true
    validates :older_than_days, presence: true, numericality: { only_integer: true, greater_than: 0 }, if: :partial?
    validate :bucket_configured, on: :create
    validate :no_other_pending_request, on: :create

    def partial?
      scope == "partial"
    end

    def xcode_local?
      scope == "xcode_local"
    end

    # Executes the selected provider clear. Only legal from `pending`.
    # `user:` is the operator confirming the action (recorded on AdminAction
    # even if it differs from the original requester).
    #
    # The row is locked and re-read, and the request claimed as confirmed,
    # before the clear runs: a second confirm (a double click, another admin)
    # or a confirm of a copy loaded before someone cancelled it sees the
    # current state and does nothing. A failing clear rolls the claim back,
    # leaving the request pending.
    def confirm!(user:, expected_revision: nil)
      return false unless xcode_local? || BuildCache::Client.configured?

      confirmed = with_lock do
        next false unless pending?
        next false if expected_revision && expected_revision != updated_at.iso8601(6)

        update!(state: "confirmed", confirmed_at: Time.current)
        outcome = execute_clear!
        update!(
          result: {
            "deleted_count" => outcome.deleted_count,
            "bytes_freed" => outcome.bytes_freed,
            "truncated" => outcome.truncated,
            "delete_error_count" => outcome.delete_error_count
          }
        )

        Syrus::Host::AdminAction.log!(
          user: user,
          action: :build_cache_clear,
          params: {
            request_id: id,
            requested_by_user_id: user_id,
            scope: scope,
            older_than_days: older_than_days,
            reason: reason,
            deleted_count: outcome.deleted_count,
            bytes_freed: outcome.bytes_freed,
            truncated: outcome.truncated,
            delete_error_count: outcome.delete_error_count
          }
        )
        true
      end
      return false unless confirmed

      if xcode_local?
        BuildCache::XcodeCompilerCas::MaintenanceJob.perform_later(
          "fan_out_clear", reason, user.id, id
        )
      end

      true
    end

    def cancel!(expected_revision: nil)
      with_lock do
        next false unless pending?
        next false if expected_revision && expected_revision != updated_at.iso8601(6)

        update!(state: "cancelled", cancelled_at: Time.current)
      end
    end

    private

    def execute_clear!
      return EmptyOutcome.new(0, 0, false, 0) if xcode_local?

      client = BuildCache::Client.new
      partial? ? client.clear_older_than!(older_than_days) : client.clear_all!
    end

    def normalize_older_than_days
      self.older_than_days = nil unless partial?
    end

    def sync_pending_uniqueness_key
      self.pending_uniqueness_key = pending? ? PENDING_UNIQUENESS_KEY : nil
    end

    def bucket_configured
      errors.add(:base, "build cache bucket is not configured") unless xcode_local? || BuildCache::Client.configured?
    end

    def no_other_pending_request
      errors.add(:base, "another clear request is already pending") if BuildCache::ClearRequest.pending.exists?
    end
  end
end
