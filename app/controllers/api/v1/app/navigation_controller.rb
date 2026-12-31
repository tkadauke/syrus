module Api
  module V1
    module App
      class NavigationController < BaseController
        def search
          dispatch_navigation(source: params[:provider]) { |service| service.search(params[:provider], params[:query]) }
        end

        def resolve
          dispatch_navigation { |service| service.resolve(params[:ids]) }
        end

        private

        def dispatch_navigation(source: nil)
          response.headers["Cache-Control"] = "private, no-store"
          # A delegated token may be limited to a single record. Arbitrary
          # plugin owners cannot infer that restriction from repository IDs.
          return head :forbidden if current_invocation_context

          catalog = ::Navigation::Catalog.new(Current.user)
          scope = params[:scope]
          return head :conflict unless catalog.matches_scope?(scope)

          result = yield ::Navigation::Dispatch.new(catalog, params)
          fresh = ActiveRecord::Base.uncached { ::Navigation::Catalog.new(Current.user.reload) }
          return head :conflict unless fresh.matches_scope?(scope)

          if catalog.incomplete? || fresh.incomplete?
            result[:failed] = true
            result[:targets].clear if source && fresh.entries.none? { |entry| entry.id == source }
            result[:targets].select! { |target| fresh.owner(target[:id])&.id == target[:owner] }
          end
          render json: result.merge(scope:)
        end
      end
    end
  end
end
