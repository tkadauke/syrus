require "rails_helper"

RSpec.describe SyrusDev::WorkflowToolSet do
  it "maps every workflow inventory to an explicit permission-provider descriptor" do
    definitions = described_class.tool_definitions

    expect(definitions.to_h { |definition|
      [ definition.fetch(:name), definition.fetch(:capability_descriptor).operation ]
    }).to include(
      "read_performance_diagnostics" => "syrus_dev.performance/read@v1",
      "read_syrus_logs" => "syrus_dev.logs/search@v1",
      "read_workspace_reuse_outcomes" => "syrus_dev.workspace_reuse/read@v1"
    )
    definitions.each do |definition|
      operation = described_class::OPERATIONS.fetch(definition.fetch(:name))
      expect(definition.fetch(:capability_descriptor)).to eq(SyrusDev::PermissionProvider.capability_descriptor(operation))
    end
  end

  it "keeps the agent-insight inventory independently described" do
    context = McpToolContext.new(surface: :run, role: AgentRole::AGENT_INSIGHT, user: Factories.user)

    definitions = described_class.tool_definitions(context:)
    allowed = described_class.tool_definitions.select do |definition|
      definition.fetch(:capability_descriptor).requestable_roles.include?(context.role)
    end
    expect(definitions).to match_array(allowed)
    expect(definitions).to include(include(name: "read_syrus_logs",
      capability_descriptor: have_attributes(operation: "syrus_dev.logs/search@v1")))
  end
end
