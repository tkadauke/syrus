class Feature
  class Behavior
    class CoworkerCustomEnvironments < Behavior
      def validate_enablement
        @validated_readiness = nil
        return unless feature.enabled? && feature.will_save_change_to_enabled?

        @validated_readiness = current_readiness
        return if @validated_readiness.fetch(:healthy)

        feature.errors.add(:enabled, :prerequisites_unhealthy, value: @validated_readiness)
      end

      def payload
        readiness = @validated_readiness || current_readiness
        @validated_readiness = nil
        { readiness: readiness }
      end

      private

      def current_readiness = Features::CoworkerCustomEnvironmentsReadiness.call
    end
  end
end
