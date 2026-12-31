module Api
  module V1
    module App
      class NavigationController < BaseController
        def search
          dispatch_navigation { |service| service.search(params[:provider], params[:query]) }
        end

        def resolve
          dispatch_navigation { |service| service.resolve(params[:ids]) }
        end

        private

        def dispatch_navigation
          response.headers["Cache-Control"] = "private, no-store"
          # A delegated token may be limited to a single record. Arbitrary
          # plugin owners cannot infer that restriction from repository IDs.
          return head :forbidden if current_invocation_context

          catalog = ::Navigation::Catalog.new(Current.user)
          scope = catalog.as_json[:scope]
          return head :conflict unless params[:scope] == scope

          result = yield ::Navigation::Dispatch.new(catalog, params)
          fresh = ActiveRecord::Base.uncached { ::Navigation::Catalog.new(Current.user.reload).as_json }
          return head :conflict unless fresh[:scope] == scope

          render json: result.merge(scope:)
        end
      end
    end
  end
end
