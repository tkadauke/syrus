require "rails_helper"

# The daemon prepends ChatToolDispatch and WorkflowToolDispatch onto the same
# tool class when a tool is served on both routes (the coworkers' list_chats
# and search_chats), each once, on first use. With the chat wrapper outermost,
# a workflow-route call carrying a run token reached chat resolution and was
# refused ("invocation token surface :run is not chat"), so whether coworker
# workflow calls worked depended on which route wrapped the tool first
# (formal/SyrusModel/DispatchOrder.lean).
RSpec.describe "persistent daemon dispatch wrapper order" do
  let(:tool) do
    Class.new(MCP::Tool) do
      tool_name "dispatch_order_probe"
      description "probe"
      input_schema(properties: {})

      def self.call(server_context: nil, **)
        MCP::Tool::Response.new([ { type: "text", text: "served" } ])
      end
    end
  end

  it "lets a workflow-route call through the chat wrapper when the chat wrapper is outermost" do
    run = Factories.job.initial_run
    token = McpInvocationContext.issue_for_run(run, worker_id: "w1", provider: "codex")
    allow(Mcp::Sidecar).to receive(:plugin_workflow_tools_for).and_wrap_original do |tools, context|
      tools.call(context) + [ tool ]
    end
    PersistentMcpDaemon::WorkflowToolDispatch.wrap(tool)
    PersistentMcpDaemon::ChatToolDispatch.wrap(tool)

    response = tool.call(server_context: {
      identity: { worker_id: "w1" }, workflow_role: AgentRole::COWORKER,
      _meta: { PersistentMcpDaemon::INVOCATION_CONTEXT_META_KEY => token }
    })

    expect(response.content.first[:text]).to eq("served")
  end
end
