require "mcp"

module Mcp::Tools
  class SearchSyrusDocsTool < MCP::Tool
    tool_name "search_syrus_docs"

    description "Search the Syrus feature documentation corpus. Returns the most relevant sections for questions about workflow steps, AppSettings, feature flags, .syrus.yml options, graders, the landing queue, and other Syrus-specific behaviors."

    input_schema(
      properties: {
        query: { type: "string", description: "Keywords to search for in the Syrus documentation." }
      },
      required: %w[query]
    )

    extend SyrusDocsSearch
    MAX_RESULTS = SyrusDocsSearch::MAX_RESULTS
    MAX_SECTION_CHARS = SyrusDocsSearch::MAX_SECTION_CHARS

    class << self
      def call(query:, server_context:)
        query = query.to_s.strip
        return Mcp::Tools.invalid("query is required") if query.empty?

        Mcp::Tools.success(search(query))
      end
    end
  end
end
