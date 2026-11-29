module Api
  module V1
    module Admin
      # Administrator-declared build-network allowlist for runtime image builds.
      # A build can reach only hosts an enabled rule here names; edits apply to
      # the next build.
      #
      #   GET    /api/v1/admin/runtime_image_build_network_rules      - rules, source classes, ecosystems
      #   POST   /api/v1/admin/runtime_image_build_network_rules
      #   PATCH  /api/v1/admin/runtime_image_build_network_rules/:id
      #   DELETE /api/v1/admin/runtime_image_build_network_rules/:id
      class RuntimeImageBuildNetworkRulesController < BaseController
        include RuntimeImageBuildNetworkRuleActions

        private

        def rule_actor = "user:#{current_api_user.id}"
        def rule_audit_user = current_api_user
      end
    end
  end
end
