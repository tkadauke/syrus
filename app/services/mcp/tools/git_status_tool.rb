require "mcp"

module Mcp::Tools
  class GitStatusTool < MCP::Tool
    tool_name "git_status"

    description <<~DESC
      Show the working-tree status of the operator's local repository (git status).
      Returns which files are staged, modified, or untracked.
      Only available in Local Mode with an active daemon connection.
    DESC

    input_schema(properties: {})

    class << self
      def call(server_context:)
        chat_session = server_context.fetch(:chat_session)
        Mcp::Tools::LocalToolDispatch.call("git_status", {}, chat_session: chat_session, server_context: server_context)
      end
    end
  end
end
