module Api
  module V1
    module App
      class SidebarNavOrderController < BaseController
        def update
          Current.user.update_sidebar_nav_order!(Array(params[:order])) if params.key?(:order)
          Current.user.update_sidebar_nav_hidden!(Array(params[:hidden])) if params.key?(:hidden)
          render json: {
            sidebar_nav_order: Current.user.sidebar_nav_order,
            sidebar_nav_hidden: Current.user.sidebar_nav_hidden
          }
        end
      end
    end
  end
end
