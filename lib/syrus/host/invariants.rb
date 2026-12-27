module Syrus
  module Host
    # Read-only access to the invariant monitor's recorded episodes. Every
    # method returns plain hashes, never records, so plugins can present
    # violations without reaching into InvariantViolation or the reconciler's
    # activity log.
    module Invariants
      RECONCILER_EVENT_LIMIT = 200

      def self.open_violations_alert
        SystemAlerts.invariant_violations_alert
      end

      # Every open episode, most severe and longest-standing first.
      def self.open_violations
        InvariantViolation.open.order(:severity, :first_detected_at, :id).map { |record| violation_hash(record) }
      end

      # Episodes the monitor resolved, newest first.
      def self.resolved_violations(limit: 50)
        InvariantViolation.resolved.order(resolved_at: :desc, id: :desc).limit(limit.to_i.clamp(1, 200)).map { |record| violation_hash(record) }
      end

      # One entry per registered invariant. `window_seconds` is set only for an
      # invariant that reports past sightings over a rolling window rather
      # than checking current state, so its episodes stay open until the
      # window passes the last sighting.
      def self.catalog
        ::Invariants.registry.map do |invariant|
          window = invariant.sighting_window
          {
            key: invariant.key,
            title: I18n.t("services.invariants.#{invariant.key}.title", default: invariant.key.humanize),
            window_seconds: window&.to_i
          }
        end
      end

      # The reconciler activity events with these ids, newest first. Events
      # pruned by retention are simply absent.
      def self.reconciler_events(ids)
        ids = Array(ids).map(&:to_i).select(&:positive?).uniq.first(RECONCILER_EVENT_LIMIT)
        return [] if ids.empty?

        Observability::EventSink.flush!(kinds: [ :work_engine_reconciler_activity ])
        WorkEngineReconcilerActivityEvent.where(id: ids).order(occurred_at: :desc, id: :desc).map do |event|
          {
            id: event.id,
            occurred_at: event.occurred_at&.iso8601,
            event_type: event.event_type,
            severity: event.severity,
            source: event.source,
            issue_kind: event.issue_kind,
            repair_action: event.repair_action,
            repair_status: event.repair_status,
            message: event.message,
            job_id: event.job_id,
            workflow_id: event.workflow_id,
            step_id: event.step_id,
            run_id: event.run_id,
            details: event.details.to_h
          }
        end
      end

      def self.violation_hash(record)
        record.as_json.merge(message_params: record.message_params.to_h)
      end
      private_class_method :violation_hash
    end
  end
end
