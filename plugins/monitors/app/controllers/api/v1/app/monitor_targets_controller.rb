module Api
  module V1
    module App
        # Targets: where monitors point, which hosts steps may reach, which
        # credentials they may attach, and how the deployed revision is read.
        class MonitorTargetsController < MonitorsApiController
          def index
            render json: {
              targets: ::Monitors::TargetView.all,
              credentials: ::Monitors::TargetView.credentials(user: actor),
              repositories: ::Monitors::TargetView.repositories
            }
          end

          def create
            result = rules.create_target(body, actor: actor)
            return refuse(result.refusals) unless result.ok?

            render json: { target: ::Monitors::TargetView.call(result.value) }, status: :created
          end

          def update
            result = rules.update_target(target, body, actor: actor)
            return refuse(result.refusals) unless result.ok?

            render json: { target: ::Monitors::TargetView.call(result.value) }
          end

          private

          def target = @target ||= ::Monitors::Target.find(params[:id])
        end
    end
  end
end
