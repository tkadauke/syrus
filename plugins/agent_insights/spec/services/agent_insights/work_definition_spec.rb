require "rails_helper"
require_relative "../../support/agent_insight_fixtures"

RSpec.describe AgentInsights::WorkDefinition do
  include AgentInsightFixtures

  def enable!(enabled)
    PluginRecord.find_or_create_by!(name: "agent_insights").update!(enabled: enabled, disableable: true)
  end

  it "registers the enabled plugin's work definition, locks, kind, and list visibility" do
    enable!(true)

    definition = WorkDefinitions.for("agent_insight")

    expect(definition).to be_a(described_class)
    expect(definition).to be_infrastructure
    expect(definition.workflow_trigger_kind).to eq("agent_insight")
    expect(definition.scope).to eq("repository")
    expect(definition.lock_scope).to eq("none")
    expect(definition.lock_conflicts_enforced?).to be(true)
    expect(definition.manages_own_job_lifecycle?).to be(true)

    user = Factories.user
    repository = Factories.repository(user: user)
    job = insight_job(user: user, repository: repository)

    keys = definition.lock_keys_for(job: job, member_jobs: [ job ], artifacts: {})

    expect(definition.scope_for(job: job, artifacts: {})).to have_attributes(type: "repository", id: repository.id)
    expect(keys).to include("job:#{job.id}", "agent_insight:repository:#{repository.id}")
    expect(keys).not_to include("repository:#{repository.id}", "landing:repository:#{repository.id}")

    expect(Job::Kind.values).to include("agent_insight")
    expect(Job::Kind.infrastructure_values).to include("agent_insight")
    expect(Job::Kind.issueless?("agent_insight")).to be(true)

    expect(Filters::Chips::Jobs::JobType.system_kinds).to include("agent_insight")
    expect(Filters::Chips::Jobs::JobType.user_kinds).not_to include("agent_insight")
    expect(Job.where(kind: Filters::Chips::Jobs::JobType.user_kinds)).not_to include(job)
  end

  it "leaves the registry consistent when the plugin is disabled" do
    enable!(true)
    expect(WorkDefinitions.registry).to have_key("agent_insight")

    enable!(false)

    # The definition disappears together with the trigger kind it points at,
    # so the registry never holds a definition for an unknown trigger.
    expect(WorkDefinitions.registry).not_to have_key("agent_insight")
    expect(Workflow::TriggerKind.values).not_to include("agent_insight")
    expect(Job::Kind.values).not_to include("agent_insight")
    expect(WorkDefinitions::RegistryValidator.call).to eq([])
  end

  it "rejects an insight Job that carries a GitHub issue number" do
    enable!(true)
    user = Factories.user
    repository = Factories.repository(user: user)

    job = Job.new(user: user, repository: repository, kind: "agent_insight", priority: "low", issue_number: 7)

    expect(job).not_to be_valid
    expect(job.errors[:issue_number]).to be_present
  end
end
