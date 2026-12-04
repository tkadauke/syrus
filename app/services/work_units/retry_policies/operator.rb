module WorkUnits
  module RetryPolicies
    class Operator
      def automatic? = false
      def continuation?(_step) = false
      def new_attempt?(_step) = true
      def rebuild_unit?(_step) = false
      def allows_recovery?(_action, _step) = false
      # NY51: rerunning the same idempotent Step in place after an
      # infrastructure failure (a dead worker, a timeout) is no recovery
      # decision the operator owns; Run failure propagation schedules it under
      # every policy, and the recovery plan reports it as automatic.
      def allows_in_place_rerun? = true
    end
  end
end
