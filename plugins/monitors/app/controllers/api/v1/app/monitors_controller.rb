module Api
  module V1
    module App
      # The monitors list, the in-flight view and the monitor page endpoints,
      # served to any signed-in user, and the operator actions on a monitor.
      # Every change goes through the rule service, so the UI accepts and
      # refuses exactly what the MCP tools do.
      class MonitorsController < MonitorsBaseController
        before_action :require_operator, only: %i[create update dry_run approve_version reject_version disable enable disable_step enable_step run_now]

        def index
          filter = ::Monitors::Filter.from_params(params, user: Syrus::Host::Current.user)
          monitors = ::Monitors::MonitorList.new(scope: filter.apply(::Monitors::Monitor.all)).call
          render json: {
            monitors: monitors,
            total: ::Monitors::Monitor.count,
            filter: filter.to_h,
            filter_schema: ::Monitors::Filter.schema(user: Syrus::Host::Current.user),
            in_flight_count: in_flight_runs.size,
            can_change: operator?
          }
        end

        def in_flight
          render json: { runs: in_flight_runs.map { |run| ::Monitors::RunSummary.call(run) }, server_time: Time.current.iso8601 }
        end

        def show
          render json: ::Monitors::MonitorDetail.new(monitor).call.merge(can_change: operator?)
        end

        def history
          render json: ::Monitors::RunHistory.new(monitor, limit: params[:limit] || ::Monitors::RunHistory::DEFAULT_LIMIT, before_id: params[:before_id]).call
        end

        def versions
          render json: ::Monitors::VersionList.new(monitor).call
        end

        def diff
          result = ::Monitors::VersionList.new(monitor).diff(params[:from], params[:to])
          return render_error("version_not_found", I18n.t("monitors.api.version_not_found"), status: :not_found) unless result

          render json: result
        end

        # The editable definition: the saved one, as the rule service stores it,
        # with the settings the editor shows beside it.
        def definition
          render json: {
            monitor: editable_settings,
            definition: monitor.definition || {},
            version_number: monitor.current_version&.number,
            can_change: operator?,
            pending_versions: monitor.versions.pending.count
          }
        end

        def create
          target = target_for(params[:target_id])
          result = rules.create_monitor(name: params[:name].to_s, target: target, definition: definition_param, settings: settings_param, actor: actor)
          respond_with_result(result, status: :created) { |outcome| change_payload(outcome) }
        end

        # Saves settings at once and a changed definition as the next version,
        # which waits for approval when it loosens a check.
        def update
          monitor.name = params[:name].to_s if params.key?(:name)
          result = rules.update_monitor(monitor, definition: definition_param, settings: settings_param, actor: actor)
          respond_with_result(result) { |outcome| change_payload(outcome) }
        end

        # Runs an unsaved definition against its target; the run is read back
        # through the run inspector. A passing dry run is what lets the same
        # definition be saved.
        def dry_run
          result = rules.dry_run(definition_param, target: target_for(params[:target_id]))
          respond_with_result(result, status: :accepted) { |run| { run: ::Monitors::RunSummary.call(run) } }
        end

        def approve_version
          result = rules.approve(version_for(params[:number]), actor: actor)
          respond_with_result(result) { |version| { version: version_payload(version) } }
        end

        def reject_version
          result = rules.reject(version_for(params[:number]), actor: actor, reason: params[:reason].presence)
          respond_with_result(result) { |version| { version: version_payload(version) } }
        end

        def disable
          until_time = expiry_param
          return render_refusals(until_time) if until_time.is_a?(::Monitors::Refusal)

          result = rules.set_monitor_enabled(monitor, enabled: false, reason: params[:reason].to_s, until_time: until_time)
          rules.cancel_runs_of(monitor, reason: "monitor_disabled") if result.ok?
          respond_with_result(result) { |_| { monitor: editable_settings } }
        end

        def enable
          respond_with_result(rules.set_monitor_enabled(monitor, enabled: true)) { |_| { monitor: editable_settings } }
        end

        def disable_step = change_step(enabled: false)

        def enable_step = change_step(enabled: true)

        def run_now
          respond_with_result(rules.run_now(monitor), status: :created) { |run| { run: ::Monitors::RunSummary.call(run) } }
        end

        private

        def monitor
          @monitor ||= ::Monitors::Monitor.includes(:target, :current_version).find(params[:id])
        end

        def in_flight_runs
          @in_flight_runs ||= ::Monitors::Run.history.in_flight.includes(:monitor_version, :step_results, monitor: :target).order(:queued_at, :id).to_a
        end

        def version_for(number) = monitor.versions.find_by!(number: number)

        def change_step(enabled:)
          until_time = enabled ? nil : expiry_param
          return render_refusals(until_time) if until_time.is_a?(::Monitors::Refusal)

          result = rules.set_step_enabled(monitor, step_id: params[:step_id].to_s, enabled: enabled, reason: params[:reason].presence, until_time: until_time, actor: actor)
          respond_with_result(result) { |outcome| change_payload(outcome) }
        end

        # nil (no expiry), a Time, or the Refusal for a value that is not a time.
        def expiry_param
          value = params[:until].presence
          return nil if value.nil?

          Time.iso8601(value.to_s)
        rescue ArgumentError
          ::Monitors::Refusal.new(:disable_expiry_invalid, path: [ "until" ], value: value.to_s)
        end

        def change_payload(outcome)
          {
            monitor: editable_settings(outcome.monitor),
            version: outcome.version && version_payload(outcome.version),
            held_for_approval: outcome.held_for_approval?,
            changes: outcome.diff&.to_summary || []
          }
        end

        def version_payload(version)
          {
            number: version.number, approval_state: version.approval_state, pending: version.pending?, loosening: version.loosening,
            current: version.current?, decision_reason: version.decision_reason
          }
        end

        def editable_settings(record = monitor)
          {
            id: record.id, name: record.name, target_id: record.target_id, enabled: record.enabled?, interval_minutes: record.interval_minutes,
            after_deploy: record.after_deploy, alert_policy: record.alert_policy, notification_channels: Array(record.notification_channels),
            product_regression_handling: record.product_regression_handling
          }
        end
      end
    end
  end
end
