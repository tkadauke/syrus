require "rails_helper"
require_relative "../../support/agent_insight_fixtures"

RSpec.describe AgentInsights::Tools::RetireInsightTool do
  include AgentInsightFixtures

  let(:user)       { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:run)        { build_insight_run(repository: repository) }

  before do
    PluginRecord.find_or_create_by!(name: "agent_insights").update!(enabled: true, disableable: true)
  end

  def call(**overrides)
    described_class.call(
      target_insight_id: overrides.delete(:target_insight_id),
      reason: overrides.delete(:reason) { "Duplicated by a newer finding." },
      **overrides,
      server_context: { run: run }
    )
  end

  def insight(**attrs)
    AgentInsights::Suggestion.create!({
      job: run.job,
      repository: repository,
      title: "Old prepare finding",
      category: "configuration",
      severity: "low",
      confidence: 0.4
    }.merge(attrs))
  end

  it "retires a pending insight and records an audit event with run actor context" do
    target = insight

    expect {
      response = call(target_insight_id: target.id, reason: "Superseded by a broader finding.")
      expect(response).not_to be_error
    }.to change(AgentInsights::AuditEvent, :count).by(1)

    target.reload
    expect(target.state).to eq("retired")
    expect(target.retired_at).to be_present
    expect(target.retired_reason).to eq("Superseded by a broader finding.")

    event = AgentInsights::AuditEvent.last
    expect(event.insight_suggestion).to eq(target)
    expect(event.event_type).to eq("retired")
    expect(event.actor_kind).to eq("agent")
    expect(event.actor_run).to eq(run)
    expect(event.reason).to eq("Superseded by a broader finding.")
  end

  it "retires a dismissed insight" do
    target = insight(state: "dismissed", dismissed_at: 1.hour.ago)

    response = call(target_insight_id: target.id)

    expect(response).not_to be_error
    expect(target.reload.state).to eq("retired")
  end

  it "records superseded_by_insight_id and superseded_by_job_id when given" do
    target = insight
    superseding = insight(title: "Newer finding")
    superseding_job = Factories.job(user: user, repository: repository)

    response = call(
      target_insight_id: target.id,
      superseded_by_insight_id: superseding.id,
      superseded_by_job_id: superseding_job.id
    )

    expect(response).not_to be_error
    target.reload
    expect(target.superseded_by_insight_id).to eq(superseding.id)
    expect(target.superseded_by_job_id).to eq(superseding_job.id)
  end

  it "rejects accepted insights by default with guidance about the explicit override" do
    target = insight(state: "accepted", accepted_at: 1.hour.ago)

    response = call(target_insight_id: target.id)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("retire_accepted")
    expect(target.reload.state).to eq("accepted")
  end

  it "retires an accepted insight when retire_accepted is true" do
    target = insight(state: "accepted", accepted_at: 1.hour.ago)

    response = call(target_insight_id: target.id, retire_accepted: true)

    expect(response).not_to be_error
    expect(target.reload.state).to eq("retired")
  end

  it "rejects an already retired insight" do
    target = insight
    target.retire!(reason: "First retirement.", actor: nil)

    response = call(target_insight_id: target.id)

    expect(response).to be_error
    expect(target.reload.retired_reason).to eq("First retirement.")
  end

  it "rejects a missing reason" do
    target = insight

    response = call(target_insight_id: target.id, reason: "  ")

    expect(response).to be_error
    expect(target.reload).to be_pending
  end

  it "rejects inaccessible target insights from another repository" do
    other_repo = Factories.repository(user: user)
    other_job = insight_job(user: user, repository: other_repo)
    foreign = AgentInsights::Suggestion.create!(
      job: other_job,
      repository: other_repo,
      title: "Foreign",
      category: "configuration",
      severity: "low",
      confidence: 0.5
    )

    response = call(target_insight_id: foreign.id)

    expect(response).to be_error
    expect(foreign.reload).to be_pending
  end

  it "rejects superseded_by_insight_id referencing an insight outside the current repository" do
    target = insight
    other_repo = Factories.repository(user: user)
    other_job = insight_job(user: user, repository: other_repo)
    foreign = AgentInsights::Suggestion.create!(
      job: other_job,
      repository: other_repo,
      title: "Foreign",
      category: "configuration",
      severity: "low",
      confidence: 0.5
    )

    response = call(target_insight_id: target.id, superseded_by_insight_id: foreign.id)

    expect(response).to be_error
    expect(target.reload).to be_pending
  end

  it "rejects superseded_by_insight_id referencing itself" do
    target = insight

    response = call(target_insight_id: target.id, superseded_by_insight_id: target.id)

    expect(response).to be_error
    expect(target.reload).to be_pending
  end

  it "is advertised by the plugin tool set while the plugin is enabled" do
    expect(workflow_tool_sets).to include(AgentInsights::McpToolSet)

    expect(AgentInsights::McpToolSet::TOOL_CLASSES).to include(described_class)
  end

  it "is withdrawn when the plugin is disabled" do
    eager_run = run
    PluginRecord.find_or_create_by!(name: "agent_insights").update!(enabled: false, disableable: true)

    expect(workflow_tool_sets).not_to include(AgentInsights::McpToolSet)
  end
end
