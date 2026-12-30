require "rails_helper"

RSpec.describe SdlcPipeline::History do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:filter) { SdlcPipeline::Filter.from_tree({ "and" => [] }, user: user) }
  let(:now) { Time.zone.parse("2026-10-31 12:00:00") }

  before do
    stub_repository_content(repository, files: { ".syrus.yml" => <<~YAML })
      deployment_stages:
        - name: production
          tag: production
    YAML
  end

  it "replays status within a stage without splitting dwell time or borrowing the current closure" do
    job = Factories.job_record(repository: repository, user: user, state: "closed", created_at: now - 4.days)
    job.update_columns(closure_reason: "cancelled", landed_sha: "abc", finished_at: now - 1.day)
    expect(Syrus::Host::Jobs).not_to receive(:work_statuses_by_id)
    StateTransition.create!(subject: job, from_state: "approved", to_state: "landing", source: "aasm", created_at: now - 2.days)
    StateTransition.create!(subject: job, from_state: "landing", to_state: "closed", source: "aasm", created_at: now - 1.day,
      metadata: { closure_reason: "pr_merged" })

    payload = described_class.new(repository:, user:, filter:, from: (now - 3.days).iso8601, now:).call

    expect(payload.dig(:checkpoint, :placements, 0, :item)).to include(state: "approved")
    expect(payload[:deltas].map { |delta| delta.dig(:item, :item) }).to match([
      include(state: "landing"), include(state: "closed", closure_reason: "pr_merged")
    ])
    expect(payload.dig(:traces, 0, :segments)).to match([
      include(stage: "landing", dwell_seconds: 2.days.to_i), include(stage: "landed")
    ])
  end

  it "records failure and recovery without resetting the implementing duration" do
    job = Factories.job_record(repository:, user:, state: "running", created_at: now - 4.days)
    StateTransition.create!(subject: job, from_state: "running", to_state: "failed", source: "aasm", created_at: now - 2.days)
    StateTransition.create!(subject: job, from_state: "failed", to_state: "running", source: "aasm", created_at: now - 1.day)

    payload = described_class.new(repository:, user:, filter:, from: (now - 3.days).iso8601, now:).call

    expect(payload[:deltas].map { |delta| delta.dig(:item, :item, :state) }).to eq(%w[failed running])
    expect(payload.dig(:traces, 0, :segments)).to match([ include(stage: "implementing", dwell_seconds: 3.days.to_i) ])
  end

  it "leaves legacy placements without lifecycle evidence unknown" do
    job = Factories.job_record(repository:, user:, state: "closed", created_at: now - 4.days)
    job.update_columns(closure_reason: "pr_merged", finished_at: now - 2.days)
    payload = described_class.new(repository:, user:, filter:, from: (now - 1.day).iso8601, now:).call
    item = payload.dig(:checkpoint, :placements, 0, :item)
    expect(item).to include(state: "unknown")
    expect(item).not_to have_key(:closure_reason)
  end

  it "returns a checkpoint and ordered deltas reconstructed from durable facts" do
    job = Factories.job_record(repository: repository, user: user, state: "running", created_at: now - 3.days)
    job.update_columns(created_at: now - 3.days)
    StateTransition.create!(subject: job, from_state: "running", to_state: "implemented", source: "aasm", created_at: now - 2.days)
    StateTransition.create!(subject: job, from_state: "implemented", to_state: "landing", source: "aasm", created_at: now - 1.day)
    job.update_columns(state: "closed", landed_sha: "abc", finished_at: now - 2.hours)
    JobDeploymentStageStatus.create!(job: job, stage_name: "production", reached_at: now - 1.hour)

    payload = described_class.new(repository: repository, user: user, filter: filter, from: (now - 60.hours).iso8601, to: now.iso8601, now: now).call

    expect(payload.dig(:checkpoint, :placements).first).to include(job_id: job.id, stage: "implementing")
    expect(payload[:deltas].map { |delta| delta[:to_stage] }).to eq(%w[review landing landed deployment:production])
    expect(payload[:ticks]).to eq(payload[:deltas].map { |delta| delta[:at] })
    expect(payload[:traces].first[:segments]).to include(
      include(stage: "review", entered_at: (now - 2.days).iso8601, left_at: (now - 1.day).iso8601, dwell_seconds: 1.day.to_i)
    )
    expect(payload.dig(:accuracy, :message)).to include("Card metadata is current")
  end

  # Regression: History placed a Job in a deployment column from the moment
  # that stage was reached, for good. Reopening keeps the deployment status as
  # history, so a reopened Job stayed "deployed" in the history view while it
  # was back in triage (the live view's Stage.for already required a finished
  # Job).
  it "moves a reopened Job out of its deployment column when it reopens" do
    job = Factories.job_record(repository: repository, user: user, state: "triaging", landed_sha: "abc", created_at: now - 3.days)
    job.update_columns(created_at: now - 3.days, finished_at: nil)
    JobDeploymentStageStatus.create!(job: job, stage_name: "production", reached_at: now - 2.days)
    StateTransition.create!(subject: job, from_state: "closed", to_state: "triaging", source: "aasm", created_at: now - 1.day)

    payload = described_class.new(repository: repository, user: user, filter: filter, from: (now - 60.hours).iso8601, to: now.iso8601, now: now).call

    expect(payload[:deltas].map { |delta| delta[:to_stage] }).to eq(%w[deployment:production triaging])
  end

  # Regression: a reopened Job keeps its landed_sha and the stage poller still
  # records statuses for it, so it can reach a stage after the reopen. The
  # reopen then preceded the evidence and History showed the active Job as
  # deployed, also after it moved on to later active states.
  it "keeps a reopened Job out of a deployment stage reached after the reopen" do
    job = Factories.job_record(repository: repository, user: user, state: "running", landed_sha: "abc", created_at: now - 3.days)
    job.update_columns(created_at: now - 3.days, finished_at: nil)
    StateTransition.create!(subject: job, from_state: "closed", to_state: "triaging", source: "aasm", created_at: now - 2.days)
    StateTransition.create!(subject: job, from_state: "triaging", to_state: "running", source: "aasm", created_at: now - 36.hours)
    JobDeploymentStageStatus.create!(job: job, stage_name: "production", reached_at: now - 1.day)

    payload = described_class.new(repository: repository, user: user, filter: filter, from: (now - 60.hours).iso8601, to: now.iso8601, now: now).call

    expect(payload[:deltas].map { |delta| delta[:to_stage] }).to eq(%w[triaging implementing])
  end

  it "returns a re-closed Job to its deployment column" do
    job = Factories.job_record(repository: repository, user: user, state: "closed", landed_sha: "abc", created_at: now - 3.days)
    job.update_columns(created_at: now - 3.days, finished_at: now - 12.hours)
    StateTransition.create!(subject: job, from_state: "closed", to_state: "triaging", source: "aasm", created_at: now - 2.days)
    JobDeploymentStageStatus.create!(job: job, stage_name: "production", reached_at: now - 1.day)
    StateTransition.create!(subject: job, from_state: "landing", to_state: "closed", source: "aasm", created_at: now - 12.hours)

    payload = described_class.new(repository: repository, user: user, filter: filter, from: (now - 60.hours).iso8601, to: now.iso8601, now: now).call

    expect(payload[:deltas].last).to include(to_stage: "deployment:production", at: (now - 12.hours).iso8601(6))
    expect(payload[:deltas].last.dig(:item, :item)).to include(state: "closed", closure_reason: nil)
  end

  # Regression: History's lifecycle columns left out needs_triage and
  # blocked_by_epic, which the live view places in Triaging and Ready, so
  # those Jobs vanished from the history view.
  it "places needs-triage and epic-blocked Jobs as the live view does" do
    triage = Factories.job_record(repository: repository, user: user, state: "needs_triage", created_at: now - 1.day)
    triage.update_columns(created_at: now - 1.day)
    blocked = Factories.job_record(repository: repository, user: user, state: "blocked_by_epic", issue_number: 88, created_at: now - 1.day)
    blocked.update_columns(created_at: now - 1.day)

    payload = described_class.new(repository: repository, user: user, filter: filter, from: (now - 2.days).iso8601, to: now.iso8601, now: now).call

    stages = payload[:deltas].to_h { |delta| [ delta[:job_id], delta[:to_stage] ] }
    expect(stages).to eq(triage.id => "triaging", blocked.id => "ready")
  end

  it "reconstructs ticks from real Job lifecycle events and successful completion" do
    job = Factories.job_record(repository: repository, user: user, state: "queued", created_at: now - 3.days)
    job.update_columns(created_at: now - 3.days)

    travel_to(now - 2.days) { job.start_running! }
    travel_to(now - 1.day) { job.mark_implemented! }
    job.update!(landed_sha: "abc123")
    travel_to(now - 2.hours) { job.close! }

    payload = described_class.new(
      repository: repository, user: user, filter: filter,
      from: (now - 60.hours).iso8601, to: now.iso8601, now: now
    ).call

    expect(payload[:deltas].map { |delta| delta[:to_stage] }).to include("implementing", "review", "landed")
    expect(payload[:ticks]).not_to be_empty
    expect(payload.dig(:accuracy, :status)).to eq("reconstructed")
  end

  it "replays durable stage evidence when the current row cannot describe the historical instant" do
    job = Factories.job_record(repository: repository, user: user, state: "implemented", created_at: now - 2.days)
    job.update_columns(created_at: now - 2.days)
    transition_at = now - 1.hour
    travel_to(transition_at) { job.approve!(via: "operator", by_user: user) }
    job.update_columns(state: "implemented")

    payload = described_class.new(
      repository: repository, user: user, filter: filter,
      from: (now - 1.day).iso8601, to: now.iso8601, now: now
    ).call

    expect(payload[:deltas]).to include(
      include(at: transition_at.iso8601(6), job_id: job.id, from_stage: "review", to_stage: "landing")
    )
    expect(payload[:ticks]).to eq([ transition_at.iso8601(6) ])
    expect(payload.dig(:accuracy, :status)).to eq("reconstructed")
  end

  it "records Job creation as entry into its first visible stage" do
    job = Factories.job_record(repository: repository, user: user, state: "queued", created_at: now - 1.hour)
    job.update_columns(created_at: now - 1.hour, updated_at: now - 1.hour)

    payload = described_class.new(
      repository: repository, user: user, filter: filter,
      from: (now - 1.day).iso8601, to: now.iso8601, now: now
    ).call

    expect(payload[:deltas]).to include(include(at: (now - 1.hour).iso8601(6), job_id: job.id, from_stage: nil, to_stage: "ready"))
  end

  it "reconstructs no-change completion without inventing an extra timestamp" do
    job = Factories.job_record(repository: repository, user: user, state: "running", created_at: now - 2.days)
    job.update_columns(created_at: now - 2.days)
    job.update!(closure_reason: "not_needed")
    travel_to(now - 1.hour) { job.close! }

    payload = described_class.new(
      repository: repository, user: user, filter: filter,
      from: (now - 1.day).iso8601, to: now.iso8601, now: now
    ).call

    expect(payload[:deltas]).to include(include(at: (now - 1.hour).iso8601(6), to_stage: "landed"))
  end

  it "applies the cohort filter before constructing history" do
    included = Factories.job_record(repository: repository, user: user, state: "running", created_at: now - 2.days)
    included.update_columns(created_at: now - 2.days)
    Factories.job_record(repository: repository, user: user, state: "running", created_at: now - 2.days)
    selected = SdlcPipeline::Filter.from_tree({ "and" => [ { "field" => "job_id", "op" => "is", "value" => included.id } ] }, user: user)

    payload = described_class.new(repository: repository, user: user, filter: selected, from: (now - 1.day).iso8601, to: now.iso8601, now: now).call

    expect(payload.dig(:checkpoint, :placements).map { |placement| placement[:job_id] }).to eq([ included.id ])
  end

  it "marks a zero-tick window incomplete when an included legacy Job changed in range" do
    job = Factories.job_record(repository: repository, user: user, state: "running", created_at: now - 2.days)
    job.update_columns(created_at: now - 2.days, updated_at: now - 1.hour)

    payload = described_class.new(
      repository: repository, user: user, filter: filter,
      from: (now - 1.day).iso8601, to: now.iso8601, now: now
    ).call

    expect(payload[:ticks]).to be_empty
    expect(payload.dig(:accuracy, :status)).to eq("incomplete")
    expect(payload.dig(:accuracy, :message)).to include("not complete enough")
  end

  it "keeps a genuinely empty range distinct from incomplete legacy evidence" do
    job = Factories.job_record(repository: repository, user: user, state: "running", created_at: now - 3.days)
    job.update_columns(created_at: now - 3.days, updated_at: now - 2.days)

    payload = described_class.new(
      repository: repository, user: user, filter: filter,
      from: (now - 1.day).iso8601, to: now.iso8601, now: now
    ).call

    expect(payload[:ticks]).to be_empty
    expect(payload.dig(:accuracy, :status)).to eq("reconstructed")
  end

  it "keeps historical reconstruction query count constant for busy repositories" do
    measure = lambda do
      tables = []
      callback = lambda do |*, data|
        next if data[:cached] || data[:name] == "SCHEMA"

        table = data[:sql][/\bFROM ["`]?(jobs|state_transitions|job_deployment_stage_statuses)\b/i, 1]
        tables << table if table
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        described_class.new(repository: repository, user: user, filter: filter, from: (now - 1.day).iso8601, to: now.iso8601, now: now).call
      end
      tables.tally
    end

    create_job = lambda do |index|
      job = Factories.job_record(repository:, user:, state: "running", issue_number: 500 + index)
      job.update_columns(created_at: now - 2.days)
    end
    create_job.call(0)
    baseline = measure.call
    (1...100).each { |index| create_job.call(index) }

    expect(baseline).to have_key("jobs")
    expect(measure.call).to eq(baseline)
  end

  it "clamps reversed and future range boundaries" do
    payload = described_class.new(
      repository: repository, user: user, filter: filter,
      from: (now + 2.days).iso8601, to: (now + 1.day).iso8601, now: now
    ).call

    expect(payload[:from]).to eq(now.iso8601)
    expect(payload[:to]).to eq(now.iso8601)
  end

  it "reports an omitted cohort instead of silently treating it as complete" do
    stub_const("SdlcPipeline::History::MAX_JOBS", 2)
    3.times do |index|
      job = Factories.job_record(repository: repository, user: user, state: "running", issue_number: 900 + index)
      job.update_columns(created_at: now - 2.days + index.minutes)
    end

    payload = described_class.new(repository: repository, user: user, filter: filter, from: (now - 1.day).iso8601, to: now.iso8601, now: now).call

    expect(payload.dig(:accuracy, :status)).to eq("bounded")
    expect(payload.dig(:accuracy, :truncated)).to be(true)
    expect(payload.dig(:bounds, :included_jobs)).to eq(2)
    expect(payload.dig(:bounds, :omitted_jobs)).to eq(1)
  end

  it "shortens the reconstructable range when the delta bound is reached" do
    stub_const("SdlcPipeline::History::MAX_DELTAS", 1)
    job = Factories.job_record(repository: repository, user: user, state: "landing", created_at: now - 3.days)
    job.update_columns(created_at: now - 3.days)
    StateTransition.create!(subject: job, from_state: "running", to_state: "implemented", source: "aasm", created_at: now - 2.days)
    StateTransition.create!(subject: job, from_state: "implemented", to_state: "landing", source: "aasm", created_at: now - 1.day)

    payload = described_class.new(repository: repository, user: user, filter: filter, from: (now - 4.days).iso8601, to: now.iso8601, now: now).call

    expect(payload[:deltas].length).to eq(1)
    expect(Time.zone.parse(payload[:to])).to eq(Time.zone.parse(payload[:deltas].first[:at]))
    expect(payload[:ticks]).to eq([ payload[:deltas].first[:at] ])
    expect(payload.dig(:accuracy, :status)).to eq("bounded")
  end
end
