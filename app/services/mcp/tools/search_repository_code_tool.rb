require "mcp"
require "timeout"

module Mcp::Tools
  class SearchRepositoryCodeTool < MCP::Tool
    tool_name "search_repository_code"
    description "Search repository text at a ref. Results explicitly report complete, no_match, or inconclusive with coverage and retry guidance when a time, file, or result budget is reached. Narrow path for large repositories."
    input_schema(properties: {
      repository_id: { type: "integer" }, slug: { type: "string" }, ref: { type: "string" },
      query: { type: "string" }, path: { type: "string" }
    }, required: %w[query])

    class << self
      def call(query:, server_context:, repository_id: nil, slug: nil, ref: nil, path: nil)
        return Mcp::Tools.invalid("query must not be blank") if query.to_s.blank?
        repository = CoworkerRepositoryAccess.resolve(server_context:, repository_id:, slug:)
        return repository if repository.is_a?(MCP::Tool::Response)

        context = McpToolContext.from_server_context(server_context)
        result = RepositoryCodeSearch.call(repository:, user: context.user, query:, ref:, path:) { |error| error.message.match?(/timeout/i) }
        Mcp::Tools.success(result)
      rescue RepositoryContent::Error => e
        Mcp::Tools.invalid(e.message)
      end
    end
  end
end
