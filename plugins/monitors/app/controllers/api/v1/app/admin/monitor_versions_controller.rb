module Api
  module V1
    module App
      module Admin
        # An operator's decision on a version held for approval because it
        # loosens a check. The rule service refuses anything that is not
        # pending or no longer based on the current version.
        class MonitorVersionsController < MonitorsApiController
          def approve
            decided = rules.approve(version, actor: actor)
            return refuse(decided.refusals, status: :conflict) unless decided.ok?

            render json: ::Monitors::EditorState.decision(decided.value)
          end

          def reject
            decided = rules.reject(version, actor: actor, reason: body["reason"].presence)
            return refuse(decided.refusals, status: :conflict) unless decided.ok?

            render json: ::Monitors::EditorState.decision(decided.value)
          end

          private

          def version
            @version ||= ::Monitors::Monitor.find(params[:id]).versions.find_by!(number: params[:number])
          end
        end
      end
    end
  end
end
