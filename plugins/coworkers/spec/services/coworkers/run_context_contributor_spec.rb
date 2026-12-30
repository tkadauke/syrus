require "rails_helper"
RSpec.describe Coworkers::RunContextContributor do
  it "hard-fails when the pinned reviewer plugin disappears" do
    run = Factories.job_with_run(step_attrs: {
      details: { "reviewer_target" => { "type" => "coworker", "reference" => "gone" } }
    }).runs.sole
    allow(Syrus::Plugin::ReviewContributions).to receive(:contributions).and_call_original
    allow(Syrus::Plugin::ReviewContributions).to receive(:contributions).with(:reviewer_target_providers).and_return([])
    expect { described_class.context_attributes(run: run, role: AgentRole::WORKFLOW_COWORKER_REVIEWER) }.to raise_error(ReviewerTargets::PluginUnavailable)
  end

  let(:owner) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Budget", handle: "catalog-budget",
      workspace_repo: repository.remote_url)
  end
  let(:destination_chat) { ChatSession.create!(user: owner, repository:) }
  let(:run) do
    Coworkers::Chat.create!(coworker:, chat_session: destination_chat, role: "main")
    Factories.job_with_run(user: owner, repository:, origin: "coworkers", origin_id: coworker.id.to_s,
      kind: "coworker_task", issue_number: nil, issue_title: "Read code", issue_body: "Inspect the repository",
      workflow_attrs: { trigger_kind: "coworker_run" }, step_attrs: { kind: "coworker_run" }).runs.sole
  end

  it "projects scoped permissions without reloading the rules per capability" do
    run
    read_counts = %w[code.read syrus.read_jobs].map do |capability|
      scope = [ repository.id ] if capability == "code.read"
      coworker.permission_rules.update!(capability:, approval_policy: "auto", scope:, actor: owner)
      queries = []
      subscriber = lambda do |*, payload|
        queries << payload[:sql] if !payload[:cached] && payload[:sql].match?(/FROM ["`]permission_rules["`]/i)
      end
      attributes = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        described_class.context_attributes(run:, role: AgentRole::COWORKER)
      end
      expect(attributes).to include(chat_session: destination_chat, agent_actor: coworker)
      expect(attributes.fetch(:granted_capabilities)).to include("code.read", capability)
      expect(attributes.fetch(:capability_scopes)).to include("code.read" => [ repository.id ])
      queries.size
    end

    expect(read_counts.last).to be <= read_counts.first
  end

  it "builds the bundled coworker capability catalog within a bounded query budget" do
    queries = []
    subscriber = lambda do |_name, _started, _finished, _id, payload|
      queries << payload[:sql] unless payload[:name] == "SCHEMA" || payload[:cached]
    end

    # Exclude one-time plugin constant loading from the steady-state request
    # budget. Each call still resolves a fresh Coworker and rebuilds its
    # permission projection from the database.
    described_class.context_attributes(run: run, role: AgentRole::COWORKER)

    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    attributes = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      described_class.context_attributes(run: run, role: AgentRole::COWORKER)
    end

    expect(attributes).to include(:granted_capabilities, :capability_scopes, :agent_actor)
    # A warmed projection normally takes milliseconds, leaving ample room for busy CI workers.
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at).to be < 1.0
    # Keep headroom for fixed context reads while catching repeated catalog scans.
    expect(queries.size).to be <= 30
    expect(queries.grep(/FROM [`\"]?kubernetes_clusters[`\"]?/i).size).to be <= 1
    expect(queries.grep(/FROM [`\"]?mysql_connections[`\"]?/i).size).to be <= 1
  end
end
