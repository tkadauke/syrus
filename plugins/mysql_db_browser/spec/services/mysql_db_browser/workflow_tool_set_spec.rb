require "rails_helper"

RSpec.describe MysqlDbBrowser::WorkflowToolSet do
  let(:repository) { Factories.repository }
  let(:context) { McpToolContext.new(surface: :run, user: Factories.user, role: AgentRole::WORKFLOW_IMPLEMENT, repository: repository) }

  it "is unavailable when the plugin is disabled" do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: false)
    Factories.mysql_connection(agentic_access_enabled: true)

    expect(described_class.available_for?(repository)).to be(false)
    expect(described_class.available_for_context?(context)).to be(false)
  end

  it "is available when connections exist so agents can inspect safe access metadata" do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
    Factories.mysql_connection(agentic_access_enabled: false)

    expect(described_class.available_for_context?(context)).to be(true)
  end

  it "is unavailable when no connection has been configured" do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)

    expect(described_class.available_for_context?(context)).to be(false)
  end

  it "is available to implement agents once at least one connection exists" do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
    Factories.mysql_connection(agentic_access_enabled: true)

    expect(described_class.available_for_context?(context)).to be(true)
    expect(described_class.tool_definitions(context: context).map { |tool| tool.fetch(:name) }).to include(
      "mysql_db_browser_list_connections",
      "mysql_db_browser_list_databases",
      "mysql_db_browser_list_tables",
      "mysql_db_browser_describe_table",
      "mysql_db_browser_execute_query"
    )
  end

  it "does not expose tools to non-implement workflow roles" do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
    Factories.mysql_connection(agentic_access_enabled: true)
    review_context = McpToolContext.new(surface: :run, user: Factories.user, role: AgentRole::WORKFLOW_ADVERSARIAL_REVIEWER, repository: repository)

    expect(described_class.available_for_context?(review_context)).to be(false)
    expect(described_class.tool_definitions(context: review_context)).to eq([])
  end

  it "delegates handling without revealing an unusable legacy connection" do
    disabled = Factories.mysql_connection(agentic_access_enabled: false)

    response = described_class.new.handle("mysql_db_browser_list_databases", { "mysql_connection_id" => disabled.id }, {})

    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("was not found")
  end
end
