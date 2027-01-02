module Monitors
  # One immutable saved definition of a monitor. The definition, number, base
  # and loosening classification never change after creation; only the
  # approval decision moves, once, from pending to approved or rejected.
  class MonitorVersion < Syrus::Host::Record
    self.table_name = "monitors_monitor_versions"

    APPROVAL_STATES = %w[not_required pending approved rejected].freeze
    FROZEN_ATTRIBUTES = %w[monitor_id number base_version_id definition loosening changes_summary created_by_user_id].freeze

    belongs_to :monitor, class_name: "Monitors::Monitor", inverse_of: :versions
    belongs_to :base_version, class_name: "Monitors::MonitorVersion", optional: true

    attribute :definition, :json, default: -> { {} }
    attribute :changes_summary, :json, default: -> { [] }

    validates :number, numericality: { only_integer: true, greater_than: 0 }, uniqueness: { scope: :monitor_id }
    validates :approval_state, inclusion: { in: APPROVAL_STATES }
    validate :definition_is_a_hash
    validate :approval_matches_loosening
    validate :frozen_attributes_unchanged, on: :update
    validate :decision_moves_from_pending, on: :update

    before_destroy { throw :abort }

    scope :pending, -> { where(approval_state: "pending") }

    def steps = Array(definition["steps"])
    def teardown_steps = Array(definition["teardown"])
    def module_references = Array(definition["modules"])

    def pending? = approval_state == "pending"
    def disable_expired?(now = Time.current)
      changes_summary.any? do |change|
        next unless %w[monitor_disabled monitor_disable_extended step_disabled step_disable_extended].include?(change["kind"])

        deadline = change.dig("after", "disabled_until")
        deadline.present? && Time.iso8601(deadline) <= now
      end
    end

    def rejected? = approval_state == "rejected"
    def current? = monitor.current_version_id == id

    # A version may become current when it needed no approval or was approved.
    def usable_as_current? = %w[not_required approved].include?(approval_state)

    private

    def definition_is_a_hash
      errors.add(:definition, :not_an_object) unless definition.is_a?(Hash)
    end

    # A loosening version is held (pending) or has been decided; it is never
    # saved as not_required. A non-loosening one never waits for approval.
    def approval_matches_loosening
      if loosening && approval_state == "not_required"
        errors.add(:approval_state, :loosening_needs_approval)
      elsif !loosening && approval_state != "not_required"
        errors.add(:approval_state, :approval_not_needed)
      end
    end

    def frozen_attributes_unchanged
      changed = FROZEN_ATTRIBUTES & changed_attributes.keys
      errors.add(:base, :immutable, attributes: changed.join(", ")) if changed.any?
    end

    def decision_moves_from_pending
      return unless will_save_change_to_approval_state?

      from, to = approval_state_change_to_be_saved
      errors.add(:approval_state, :decision_not_allowed) unless from == "pending" && %w[approved rejected].include?(to)
    end
  end
end
