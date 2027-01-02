module Api
  module V1
    module App
      class NavigationController < BaseController
        class StaleScope < StandardError; end

        def search
          unless params.key?(:providers)
            return dispatch_navigation(source: params[:provider]) { |service| service.search(params[:provider], params[:query]) }
          end

          sources = params[:providers]
          return head :bad_request unless sources.is_a?(Array) && sources.size.between?(1, ::Navigation::Dispatch::MAX_SOURCES)
          return head :bad_request unless sources.all? { |id| id.is_a?(String) && id.bytesize <= 256 }

          dispatch_navigation { |service| service.search_many(sources.uniq, params[:query]) }
        end

        def resolve
          dispatch_navigation do |service, catalog|
            next service.resolve(params[:ids]) unless params.key?(:navigation_route)

            target = ::Navigation::Visit.new(catalog, navigation_route: params[:navigation_route]).destination
            { targets: [ target ].compact, failed: false }
          end
        end

        def visit
          dispatch_navigation do |_service, catalog|
            ::Navigation::Visit.new(catalog, params).record
            { targets: [] }
          end
        end

        def shortcuts
          return head :forbidden if current_invocation_context
          enabled = params[:enabled]
          return head :bad_request unless [ true, false ].include?(enabled)

          user = Current.user
          user.with_lock do
            user.update!(ui_preferences: user.ui_preferences.merge("go_to_shortcuts_enabled" => enabled))
          end
          render json: { enabled: user.go_to_shortcuts_enabled? }
        end

        def favorites
          with_favorites
        end

        def add_favorite
          with_favorites { |list| list.add(params[:id], params[:owner]) }
        end

        def remove_favorite
          with_favorites { |list| list.remove(params[:id], params[:revision]) }
        end

        def order_favorites
          with_favorites { |list| list.order(params[:ids], params[:revision]) }
        end

        private

        def with_favorites
          dispatch_navigation(favorites: true) do |_service, catalog|
            list = ::Navigation::Favorites.new(catalog) do
              fresh = ActiveRecord::Base.uncached { ::Navigation::Catalog.new(Current.user.reload) }
              raise StaleScope unless fresh.matches_scope?(params[:scope])
              raise ::Navigation::Favorites::Conflict if fresh.incomplete?
            end
            yield list if block_given?
            snapshot = list.snapshot
            unless params[:favoritesOnly] == true
              snapshot.merge!(::Navigation::History.snapshot(catalog, snapshot[:targets]))
            end
            snapshot
          end
        rescue StaleScope
          head :conflict
        rescue ::Navigation::Favorites::Conflict, ActiveRecord::RecordNotUnique, ActiveRecord::Deadlocked
          head :precondition_failed
        rescue ::Navigation::Favorites::Unavailable
          head :not_found
        end

        def dispatch_navigation(source: nil, favorites: false)
          response.headers["Cache-Control"] = "private, no-store"
          # A delegated token may be limited to a single record. Arbitrary
          # plugin owners cannot infer that restriction from repository IDs.
          return head :forbidden if current_invocation_context

          catalog = ::Navigation::Catalog.new(Current.user)
          scope = params[:scope]
          return head :conflict unless catalog.matches_scope?(scope)

          result = yield ::Navigation::Dispatch.new(catalog, params), catalog
          fresh = ActiveRecord::Base.uncached { ::Navigation::Catalog.new(Current.user.reload) }
          return head :conflict unless fresh.matches_scope?(scope)

          if catalog.incomplete? || fresh.incomplete?
            batches = result[:batches] || { source => result }
            batches.each do |id, batch|
              batch[:failed] = true
              batch.except!(:usage, :recents)
              batch[:targets].clear if id && fresh.entries.none? { |entry| entry.id == id }
              batch[:targets].select! { |target| fresh.owner(target[:id])&.id == target[:owner] }
            end
          end
          result[:shortcutsEnabled] = fresh.user.go_to_shortcuts_enabled? if favorites
          render json: result.merge(scope:)
        end
      end
    end
  end
end
