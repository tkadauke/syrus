module Filters
  module Chips
    module AdminUsers
      class HasApiToken < TokenPresence
        filter_name "has_api_token"
        label "API token"

        private

        def present_scope = scope.where.not(api_token: nil).or(scope.where(id: UserApiToken.select(:user_id)))
        def missing_scope = scope.where(api_token: nil).where.not(id: UserApiToken.select(:user_id))
      end
    end
  end
end
