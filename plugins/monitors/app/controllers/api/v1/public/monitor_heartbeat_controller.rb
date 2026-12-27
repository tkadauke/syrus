module Api
  module V1
    module Public
      # Public, deliberately minimal liveness evidence for an external
      # dead-man switch. It exposes no monitor, target, outcome or run details.
      class MonitorHeartbeatController < Syrus::Host::PublicController
        def show
          response.headers["Cache-Control"] = "no-store"
          newest_result_at = ::Monitors::StepResult.maximum(:created_at)

          render plain: newest_result_at&.to_i.to_s
        end
      end
    end
  end
end
