class Feature
  class Behavior
    class CoworkerCustomEnvironments < Behavior
      def validate_enablement
        return unless feature.enabled? && feature.will_save_change_to_enabled?
        return if readiness.fetch(:healthy)

        feature.errors.add(:enabled, :prerequisites_unhealthy, value: readiness)
      end

      def payload = { readiness: readiness }

      private

      def readiness
        @readiness ||= Features::CoworkerCustomEnvironmentsReadiness.call
      end
    end
  end
end
