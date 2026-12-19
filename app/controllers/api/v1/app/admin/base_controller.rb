module Api
  module V1
    module App
      module Admin
        class BaseController < Api::V1::App::BaseController
          before_action :reject_invocation_context
          before_action :require_admin

          private

          def reject_invocation_context
            return true unless current_invocation_context

            render_error("forbidden", I18n.t("api.base.invocation_scope_forbidden"), status: :forbidden)
            false
          end
        end
      end
    end
  end
end
