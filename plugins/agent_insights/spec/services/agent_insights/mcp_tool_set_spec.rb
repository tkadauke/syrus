require "rails_helper"
require_relative "../../support/agent_insight_fixtures"

RSpec.describe AgentInsights::McpToolSet do
  include AgentInsightFixtures

  let(:user)       { Factories.user }
  let(:repository) { Factories.repository(user: user) }

  before do
    PluginRecord.find_or_create_by!(name: "agent_insights").update!(enabled: true, disableable: true)
  end

  def context_for(role)
    McpToolContext.new(surface: :run, role: role, user: user, repository: repository)
  end

  def tool_names_for(role)
    described_class.tool_definitions(context: context_for(role)).map { |definition| definition[:name] }
  end

  def workflow_run_for(kind)
    Factories.job_with_run(repository: repository, step_attrs: { kind: kind }).runs.sole
  end

  it "advertises every workflow insight tool to the agent insight role" do
    names = tool_names_for(AgentRole::AGENT_INSIGHT)
    expect(names).to match_array(described_class::TOOL_CLASSES.map(&:tool_name))
    expect(names).to include("submit_insight", "update_insight", "retire_insight", "list_insights",
      "read_insight", "read_run_transcript", "list_recent_workflows")
  end

  it "keeps chat acceptance and dismissal tools out of insight runs" do
    names = tool_names_for(AgentRole::AGENT_INSIGHT)
    expect(names & %w[accept_insight dismiss_insight]).to be_empty
  end

  it "does not advertise workflow insight tools to ordinary workflow roles" do
    AgentRole::WORKFLOW_ROLES.each do |role|
      expect(tool_names_for(role)).to eq([])
    end
  end

  it "is unavailable for non-insight workflow contexts" do
    AgentRole::WORKFLOW_ROLES.each do |role|
      expect(described_class.available_for_context?(context_for(role))).to be(false)
    end
  end

  it "is available for agent insight workflow contexts" do
    expect(described_class.available_for_context?(context_for(AgentRole::AGENT_INSIGHT))).to be(true)
  end

  it "rejects denied workflow calls before dispatching mutating insight tools" do
    run = workflow_run_for("implement")

    expect {
      response = described_class.new.handle(
        "submit_insight",
        {
          "title" => "Ordinary workflow should not file this",
          "category" => "repeated_failure",
          "severity" => "medium",
          "confidence" => 0.8
        },
        { run: run }
      )

      expect(response).to be_error
      expect(response.content.first[:text]).to include("submit_insight")
    }.not_to change(AgentInsights::Suggestion, :count)
  end

  it "still dispatches insight tools for the agent insight role" do
    response = described_class.new.handle(
      "list_insights",
      {},
      { run: build_insight_run(repository: repository) }
    )

    expect(response).not_to be_error
    expect(JSON.parse(response.content.first[:text]).fetch("insights")).to be_an(Array)
  end
end
