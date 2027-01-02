module Api
  module V1
    module App
      class WorkspaceSearchController < BaseController
        before_action :check_scope

        def code
          scope = ::Actions::Providers::ScopedSearch
          repository = scope.repositories(Current.user).find(params.expect(:repository_id))
          return head :conflict unless repository.slug == params[:slug]

          result = RepositoryCodeSearch.call(repository:, user: Current.user, query: @query, path: params[:path].to_s)
          fresh = scope.repositories(Current.user.reload).find(repository.id)
          return head :conflict unless fresh.slug == repository.slug && fresh.default_branch == repository.default_branch

          render json: result.slice(:results, :incomplete, :coverage, :revision)
        rescue RepositoryContent::Error
          head :service_unavailable
        end

        def docs
          render json: { results: SyrusDocsSearch.search(@query)[:results].map { |row| row.slice(:title, :heading, :snippet) } }
        end

        private

        def check_scope
          response.headers["Cache-Control"] = "private, no-store"
          return head :forbidden if current_invocation_context
          return head :conflict unless params[:account] == Current.user.id

          return head :bad_request unless params[:query].is_a?(String)
          return head :bad_request if params.key?(:path) && !params[:path].is_a?(String)

          @query = params[:query].strip
          head :bad_request unless @query.length.between?(1, 256) && params[:path].to_s.length <= 512
        end
      end
    end
  end
end
