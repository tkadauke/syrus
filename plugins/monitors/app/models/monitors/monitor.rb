module Monitors
  # A named, versioned list of steps against one target, with a schedule and an
  # alert policy. The steps live in immutable MonitorVersions; this record holds
  # the settings around them and points at the current version.
  class Monitor < Syrus::Host::Record
    self.table_name = "monitors_monitors"

    ALERT_POLICIES = %w[investigate alert_only].freeze
    PRODUCT_REGRESSION_HANDLING = %w[offer_fix file_automatically].freeze
    INTERVAL_RANGE = (1..1_440)
    NAME_MAX_LENGTH = 120
    CHANNEL_PATTERN = /\A[a-z][a-z0-9_]*\z/

    belongs_to :target, class_name: "Monitors::Target", inverse_of: :monitors
    belongs_to :current_version, class_name: "Monitors::MonitorVersion", optional: true
    belongs_to :template, class_name: "Monitors::Template", optional: true, inverse_of: :monitors
    has_many :versions,
      class_name: "Monitors::MonitorVersion",
      foreign_key: :monitor_id,
      inverse_of: :monitor,
      dependent: :restrict_with_error

    has_many :runs,
      class_name: "Monitors::Run",
      foreign_key: :monitor_id,
      inverse_of: :monitor,
      dependent: :restrict_with_error

    has_many :failures,
      class_name: "Monitors::Failure",
      foreign_key: :monitor_id,
      inverse_of: :monitor,
      dependent: :restrict_with_error

    alias_method :incidents, :failures
    alias_method :incidents=, :failures=

    attribute :notification_channels, :json, default: -> { [] }
    attribute :template_variables, :json

    validates :name, presence: true, length: { maximum: NAME_MAX_LENGTH }, uniqueness: true
    validates :interval_minutes, numericality: { only_integer: true, greater_than_or_equal_to: INTERVAL_RANGE.min, less_than_or_equal_to: INTERVAL_RANGE.max }
    validates :alert_policy, inclusion: { in: ALERT_POLICIES }
    validates :product_regression_handling, inclusion: { in: PRODUCT_REGRESSION_HANDLING }
    validate :notification_channels_are_names
    validate :disable_state_is_coherent
    validate :current_version_is_approved
    validate :template_variables_match

    scope :expired_disables, ->(now = Time.current) { where(enabled: false).where.not(disabled_until: nil).where(disabled_until: ..now) }

    # Turns every expired disable back on and returns how many it changed.
    # The scheduler tick calls this; reads also treat an expired disable as
    # enabled, so a monitor never stays off past its expiry between ticks.
    def self.reenable_expired!(now = Time.current)
      expired_disables(now).update_all(enabled: true, disabled_reason: nil, disabled_until: nil, updated_at: now)
    end

    def disable_expired?(now = Time.current)
      !self[:enabled] && disabled_until.present? && disabled_until <= now
    end

    # An expired disable reads as enabled.
    def enabled(now = Time.current)
      self[:enabled] || disable_expired?(now)
    end
    alias_method :enabled?, :enabled

    def definition = current_version&.definition

    def template_version = template&.current_version

    private

    def notification_channels_are_names
      channels = notification_channels
      unless channels.is_a?(Array) && channels.all? { |channel| channel.to_s.match?(CHANNEL_PATTERN) }
        errors.add(:notification_channels, :channel_invalid)
        return
      end
      errors.add(:notification_channels, :channel_duplicate) if channels.uniq.size != channels.size
    end

    def disable_state_is_coherent
      return if self[:enabled]

      errors.add(:disabled_reason, :blank) if disabled_reason.to_s.strip.empty?
      errors.add(:disabled_until, :not_in_future) if disabled_until.present? && disabled_until <= Time.current && (new_record? || will_save_change_to_disabled_until?)
    end

    # No version becomes current without its approval: a pending or rejected
    # version, or another monitor's version, can never be pointed at.
    def current_version_is_approved
      return if current_version.nil?

      errors.add(:current_version, :not_approved) unless current_version.usable_as_current?
      errors.add(:current_version, :other_monitor) if current_version.monitor_id != id
    end

    def template_variables_match
      return if template.nil? && template_variables.nil?
      return errors.add(:template_variables, :template_required) if template.nil?
      values = template_variables
      expected = template.current_version&.variable_names || []
      errors.add(:template_variables, :invalid) unless values.is_a?(Hash) && values.keys.sort == expected.sort
    end
  end
end
