module Api
  module V1
    module App
      # Both route spellings use the same monitor-scoped lookup and rules.
      class MonitorIncidentsController < MonitorsApiController
        before_action :load_failure, except: :index
        around_action :authorize_repository_change, only: %i[investigate accept reject]

        def index
          render json: ::Monitors::FailureList.new.call
        end

        def acknowledge
          render_result rules.acknowledge_failure(@failure, reason: body["reason"], actor: actor)
        end

        def investigate
          render_result ::Monitors::Investigations::Starter.new.start(@failure, started_by: "operator")
        end

        def accept
          decide { |decision, investigation| decision.accept(investigation, actor: actor) }
        end

        def reject
          decide { |decision, investigation| decision.reject(investigation, actor: actor) }
        end

        private

        def load_failure
          result = ::Monitors::FailureLookup.call(request.query_parameters, body, path_id: params[:id],
            scope: ::Monitors::Failure.where(monitor_id: params[:monitor_id]))
          return @failure = result.value if result.ok?

          refuse(result.refusals, status: result.codes.include?(:incident_unknown) ? :not_found : :unprocessable_content)
        end

        # The services reload associations under their own locks. Keep the
        # target linked to the authorized repository through launch or decision.
        def authorize_repository_change
          target = @failure.monitor.target
          target.with_lock do
            repository = target.repository
            next refuse_with(:target_repository_unlinked, target_id: target.id) unless repository
            next unless authorize_repository_write!(repository)

            yield
          end
        end

        def decide
          investigation = @failure.investigation
          return refuse_with(:investigation_unknown) unless investigation

          render_result yield(::Monitors::Investigations::Decision.new, investigation)
        end

        def render_result(result)
          return refuse(result.refusals) unless result.ok?

          entry = ::Monitors::MonitorFailures.entry(@failure.reload)
          render json: { failure_id: @failure.id, failure: entry, incident: entry }
        end
      end
    end
  end
end
