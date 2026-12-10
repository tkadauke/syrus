require "mcp"

module Mcp::Tools
  class RepoInfoTool < MCP::Tool
    tool_name "repo_info"

    description "Read repository metadata, recent default-branch commits, and remote branch HEAD shas."

    input_schema(properties: {})

    class << self
      def call(server_context:)
        chat_session = server_context.fetch(:chat_session)
        repository = chat_session.repository
        info = RepositoryInfo.call(repository: repository, chat_session: chat_session)

        Mcp::Tools.success(
          repository: {
            id: repository.id,
            slug: repository.slug,
            url: "https://github.com/#{repository.slug}",
            default_branch: repository.default_branch,
            remote_default_branch: info.remote_default_branch,
            canonical_slug: info.canonical_slug,
            trigger_label: repository.trigger_label,
            agent_provider: ProviderRouting::Resolver.preview_provider(repository: repository),
            recent_commits: info.recent_commits,
            branches: info.branches,
            provenance: info.provenance,
            incomplete_fields: info.incomplete_fields
          }
        )
      end
    end
  end
end
