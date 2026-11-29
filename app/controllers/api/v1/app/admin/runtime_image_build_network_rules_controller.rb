module Api
  module V1
    module App
      module Admin
        class RuntimeImageBuildNetworkRulesController < BaseController
          include RuntimeImageBuildNetworkRuleActions

          private

          def rule_actor = "user:#{Current.user.id}"
        end
      end
    end
  end
end
