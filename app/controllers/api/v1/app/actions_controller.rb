module Api
  module V1
    module App
      class ActionsController < BaseController
        before_action :prepare_actions

        def discover = respond_with_rows(@dispatch.discover)
        def lookup = respond_with_rows(@dispatch.lookup)

        private

        def prepare_actions
          response.headers["Cache-Control"] = "private, no-store"
          return head :forbidden if current_invocation_context

          @dispatch = ::Actions::Dispatch.new(Current.user, request.request_parameters.with_indifferent_access)
        end

        def respond_with_rows(result)
          return head :conflict unless result

          render json: result
        end
      end
    end
  end
end
