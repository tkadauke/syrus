module Filters
  module Chips
    module AdminUsers
      class HasApiToken < TokenPresence
        filter_name "has_api_token"
        label "API token"

        private

        def present_scope = scope.where(id: ApiToken.active.select(:user_id))
        def missing_scope = scope.where.not(id: ApiToken.active.select(:user_id))
      end
    end
  end
end
