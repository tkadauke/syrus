require "mcp"

module Mcp::Tools
  class RefreshPushCredentialsTool < MCP::Tool
    extend AuthorizationSupport
    singleton_class.prepend(AuthorizationSupport::ToolDispatch)

    tool_name "refresh_push_credentials"
    description "Refresh the attached Coding Mode checkout's GitHub App token or re-read its configured PAT. Check repository access without pushing, changing the checkout or returning credentials."
    input_schema(properties: {})

    def self.call(server_context:)
      session = server_context.fetch(:chat_session).reload
      repository = session.repository
      unless Feature.coding_mode_enabled? && session.mode == "coding" && !session.deleted? &&
          session.coding_checkout_branch.present? && repository && !repository.archived_at &&
          RepositoryPolicy.new(current_user, repository).write?
        return Mcp::Tools.invalid(I18n.t("repairs.push_unavailable"))
      end

      ChatWorkspace.refresh_push_credentials!(repository)
      Mcp::Tools.success(repository_id: repository.id, refreshed: true)
    rescue Octokit::Error, Faraday::Error, ArgumentError, JSON::ParserError, KeyError
      Mcp::Tools.invalid(I18n.t("repairs.push_unavailable"))
    end
  end
end
