module Syrus
  module Host
    # Reads instance-wide operator settings. Setting storage is not promised.
    module Settings
      def self.ui_engagement_telemetry_enabled? = ::AppSetting.ui_engagement_telemetry_enabled?
      def self.coworker_environment_policy = ::CoworkerEnvironmentPolicy.current

      def self.coworker_environment_automatic_rollback_threshold
        setting = ::AppSetting.current
        explicit = setting.coworker_environment_policy.to_h.dig("base", "automatic_rollback_threshold")
        explicit || setting.coworker_environment_launch_failure_threshold ||
          coworker_environment_policy.dig("base", "automatic_rollback_threshold")
      end

      def self.coworker_environment_rollback_retention_count
        ::AppSetting.current.coworker_environment_rollback_retention_count || 2
      end
    end
  end
end
