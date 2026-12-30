require "rails_helper"

RSpec.describe SdlcPipeline::Projection do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:deployment_stages) {
    [
      SyrusYml::DeploymentStage.new(name: "staging", label: "Staging", tag: nil, tag_pattern: nil),
      SyrusYml::DeploymentStage.new(name: "production", label: "Production", tag: nil, tag_pattern: nil)
    ]
  }

  before do
    allow(RepoDeploymentStagesReader).to receive(:for_repository)
      .with(repository).and_return(double(stages: deployment_stages))
  end

  it "resolves live work once across highlights and expanded cards without moving Jobs between stages" do
    approved = Factories.job_record(repository:, user:, state: "approved")
    queued = Factories.job_record(repository:, user:, issue_number: 422, state: "queued")
    merge = Workflow.create!(job: approved, user: approved.user, trigger_kind: "auto_merge", state: "running")
    pending = Workflow.create!(job: queued, user: queued.user, trigger_kind: "initial", state: "queued")
    attach_work_unit(pending, state: "blocked", blocked_reason: "dependency_failed")
    expect(Syrus::Host::Jobs).to receive(:work_statuses_by_id).once.and_call_original

    payload = described_class.new(repository:, user:, stage: "ready").call
    lanes = payload[:stages].index_by { |stage| stage[:key] }
    landing = lanes.fetch("landing")[:highlighted_items].sole
    expect(landing).to include(state: "approved", work_status: include(effective_state: "landing"))
    expect(landing.dig(:paths, :workflow)).to end_with("#workflow-#{merge.id}")
    blocked = lanes.fetch("ready")[:highlighted_items].sole
    expect(blocked).to include(state: "queued", work_status: include(blocker: "dependency_failed"))
    expect(payload.dig(:drill_down, :items)).to eq([ blocked ])
  end

  it "exposes a landing failure as a blocker without forwarding its details" do
    job = Factories.job_record(repository:, user:, state: "approved")
    job.update_columns(landing_failure_reason: "private diagnostic")

    payload = described_class.new(repository:, user:, stage: "landing").call
    item = payload.dig(:drill_down, :items, 0)
    expect(item).to include(state: "approved", work_status: include(state: "approved", blocker: "landing_failed", effective_state: "landing_failed"))
    expect(item.to_json).not_to include("private diagnostic")
  end

  it "keeps close reasons independent of identical delivery evidence in highlights and drill-downs" do
    %w[pr_merged cancelled].each_with_index do |reason, index|
      job = Factories.job_record(repository:, user:, state: "closed", issue_number: 100 + index)
      job.update_columns(closure_reason: reason, finished_at: 1.day.ago)
      JobDeploymentStageStatus.create!(job:, stage_name: "production", reached_at: 1.hour.ago)
    end

    payload = described_class.new(repository:, user:, stage: "deployment:production").call
    cards = payload[:stages].find { |stage| stage[:release_tail] }[:highlighted_items]
    expect(cards).to eq(payload.dig(:drill_down, :items))
    expect(cards).to contain_exactly(include(state: "closed", closure_reason: "pr_merged"), include(state: "closed", closure_reason: "cancelled"))
  end

  it "places each Job at its furthest proven mutually exclusive stage with evidence" do
    epic = Factories.epic(repository: repository, user: user, title: "Release train")
    Factories.job_record(repository: repository, user: user, epic: epic, state: "implemented", issue_title: "Review me")
    landed = Factories.job_record(repository: repository, user: user, state: "closed", landed_sha: "abc123", finished_at: 1.hour.ago, issue_title: "Ship me")
    JobDeploymentStageStatus.create!(job: landed, stage_name: "staging", reached_at: 30.minutes.ago, tag_sha: "abc123")
    JobDeploymentStageStatus.create!(job: landed, stage_name: "production", reached_at: 10.minutes.ago, tag_sha: "abc123")

    payload = described_class.new(repository: repository, user: user).call

    expect(payload[:stages].find { |stage| stage[:key] == "review" }[:total]).to eq(1)
    production = payload[:stages].find { |stage| stage[:key] == "deployment:production" }
    expect(production[:release_tail]).to be(true)
    expect(production[:total]).to eq(1)
    expect(production[:highlighted_items].first[:evidence]).to include(
      type: "deployment_stage", stage_name: "production", tag_sha: "abc123"
    )
    expect(payload[:stages].sum { |stage| stage[:total] }).to eq(2)
    expect(payload[:groups]).to include(include(label: "Release train", total: 1), include(key: "ungrouped", total: 1))
    expect(payload[:evidence]).to eq(status: "complete", incomplete_count: 0)
    expect(production[:highlighted_items].first[:paths]).to include(
      job: "/jobs/#{landed.slug}", delivery: "/jobs/#{landed.slug}", release: "/jobs/#{landed.slug}"
    )
  end

  # Regression: reopening a landed Job keeps its landed_sha and deployment
  # statuses (they record the earlier landing), and the stage matchers took
  # the furthest match, so the reopened Job sat in "Landed" or a deployment
  # column while it was back in triage.
  it "places a reopened Job by its current state, not its earlier landing" do
    reopened = Factories.job_record(repository: repository, user: user, state: "triaging", landed_sha: "abc123", issue_title: "Reopened")
    JobDeploymentStageStatus.create!(job: reopened, stage_name: "staging", reached_at: 1.day.ago, tag_sha: "abc123")
    running = Factories.job_record(repository: repository, user: user, state: "running", landed_sha: "def456", issue_number: 77)

    payload = described_class.new(repository: repository, user: user).call
    totals = payload[:stages].to_h { |stage| [ stage[:key], stage[:total] ] }

    expect(totals).to include("triaging" => 1, "implementing" => 1, "landed" => 0, "deployment:staging" => 0)
    expect(payload[:evidence]).to eq(status: "complete", incomplete_count: 0)
    expect(running.reload.landed_sha).to eq("def456")
  end

  it "reports partial delivery evidence and links to the latest Workflow" do
    landed = Factories.job_with_run(repository: repository, user: user, state: "running")
    workflow = landed.latest_workflow
    landed.update_columns(state: "closed", landed_sha: "abc123", finished_at: 1.hour.ago, updated_at: 1.hour.ago)
    JobDeploymentStageStatus.create!(job: landed, stage_name: "staging", reached_at: 30.minutes.ago, tag_sha: "abc123")

    payload = described_class.new(repository: repository, user: user).call
    item = payload[:stages].find { |stage| stage[:key] == "deployment:staging" }[:highlighted_items].first

    expect(payload[:evidence]).to eq(status: "partial", incomplete_count: 1)
    expect(item[:paths][:workflow]).to eq("/jobs/#{landed.slug}?tab=workflows#workflow-#{workflow.id}")
  end

  it "bounds highlights, terminal history, and drill-down pages" do
    7.times { |index| Factories.job_record(repository: repository, user: user, state: "running", issue_number: 100 + index) }
    55.times do |index|
      Factories.job_record(
        repository: repository, user: user, state: "closed", landed_sha: "sha#{index}",
        issue_number: 200 + index, finished_at: index.minutes.ago, updated_at: index.minutes.ago
      )
    end

    payload = described_class.new(repository: repository, user: user, stage: "implementing", page: 2, limit: 3).call
    implementing = payload[:stages].find { |stage| stage[:key] == "implementing" }

    expect(implementing[:highlighted_items].length).to eq(5)
    expect(payload[:stages].find { |stage| stage[:key] == "landed" }[:total]).to eq(50)
    expect(payload[:drill_down]).to include(stage: "implementing", page: 2, limit: 3, total: 7, next_page: 3)
    expect(payload[:drill_down][:items].length).to eq(3)
  end

  it "promotes the current user's pinned work before attention and recent activity" do
    recent = Factories.job_record(repository: repository, user: user, state: "running", issue_number: 301, updated_at: 1.minute.ago)
    attention = Factories.job_record(repository: repository, user: user, state: "running", issue_number: 302, updated_at: 2.minutes.ago)
    attention.set_needs_attention!(reason: "grader failed")
    pinned = Factories.job_record(repository: repository, user: user, state: "running", issue_number: 303, updated_at: 1.day.ago)
    Factories.job_pin(user: user, job: pinned)

    payload = described_class.new(repository: repository, user: user).call
    items = payload[:stages].find { |stage| stage[:key] == "implementing" }[:highlighted_items]

    expect(items.map { |item| item[:id] }).to eq([ pinned.id, attention.id, recent.id ])
    expect(items.first[:pinned]).to be(true)
  end

  it "excludes terminal Jobs without successful completion evidence" do
    Factories.job_record(
      repository: repository,
      user: user,
      state: "closed",
      closure_reason: "cancelled",
      finished_at: 1.hour.ago,
      updated_at: 1.hour.ago
    )

    payload = described_class.new(repository: repository, user: user).call

    expect(payload[:stages].sum { |stage| stage[:total] }).to eq(0)
    expect(payload[:groups]).to be_empty
  end

  it "keeps projection query count constant as repository size grows" do
    100.times { |index| Factories.job_record(repository: repository, user: user, state: "running", issue_number: 500 + index) }
    queries = []
    callback = ->(_name, _start, _finish, _id, data) {
      queries << data[:sql] if data[:sql].match?(/\ASELECT/i) && data[:name] != "SCHEMA"
    }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.new(repository: repository, user: user).call
    end

    expect(queries.grep(/FROM [\"`]?jobs/i).length).to be <= 2
    expect(queries.grep(/FROM [\"`]?epics/i).length).to be <= 2
    expect(queries.grep(/FROM [\"`]?job_deployment_stage_statuses/i).length).to be <= 2
    expect(queries.grep(/FROM [\"`]?workflows/i).length).to eq(1)
    expect(queries.grep(/FROM [\"`]?job_pins/i).length).to eq(1)
  end
end
