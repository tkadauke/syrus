require "rails_helper"

RSpec.describe Repairs::Availability do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:, auto_merge_enabled: true) }

  def failed_job
    job = Factories.job_record(user:, repository:, state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "initial", agent_provider: job.agent_provider, state: "failed")
    step = workflow.steps.create!(kind: "implement", position: 1, state: "failed")
    [ job, workflow, step ]
  end

  before do
    decision = RunQueueResolver::Decision.new(queue_name: "runs", requirements: {}, sticky_resume: false, blocked_reason: nil, details: {})
    allow(RunQueueResolver).to receive(:resolve_candidate).and_return(decision)
  end

  it "has no resume source when all workflows succeeded" do
    job = Factories.job_record(user:, repository:, state: "implemented")
    Workflow.create!(job:, trigger_kind: "initial", state: "succeeded")
    expect(described_class.new(job).resume_source_run).to be_nil
  end

  it "queries for a missing provider session once across serialized Runs" do
    job, workflow, = failed_job
    availability = described_class.new(job, workflow:)
    queries = []
    capture = lambda do |*args|
      payload = args.last
      queries << payload[:sql] if payload[:name] != "SCHEMA" && payload[:sql].include?("provider_sessions")
    end
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      3.times { expect(availability.resume_source_run).to be_nil }
    end
    expect(queries.size).to eq(1), queries.inspect
  end

  it "holds a pending automatic retry without consuming the attempt" do
    job, workflow, step = failed_job
    run = step.runs.create!(job:, trigger_kind: "initial", agent_provider: job.agent_provider, state: "failed")
    attempt = AutoRetryAttempt.create!(
      job:, workflow:, run:, agent_provider: job.agent_provider, failure_classification: "worker_died",
      retry_kind: "failed_step", attempt_number: 1, scheduled_at: 1.minute.from_now
    )
    expect(described_class.new(job).hold).to be_available
    Repairs::JobOperation.call(job:, operation: "hold", user:, origin: "UI")
    expect(job.recovery_interventions.last.reason).to eq("scheduled_retry")
    expect(StepDispatcher.manually_paused?(workflow.reload)).to be(true)
    expect(AutoRetryAttempt.pending).to include(attempt)
  end

  it "does not treat a blocked primary workflow or a running holder as stale" do
    job, workflow, = failed_job
    unit = attach_work_unit(workflow, state: "blocked")
    %w[blocked running].each do |state|
      workflow.update_columns(state:)
      expect(described_class.new(job).release_lock).to be_hidden
      expect(unit.work_unit_locks.active).not_to be_empty
    end
  end

  it "checks all landing lanes in one batch and skips live holders" do
    job = Factories.job_record(user:, repository:, state: "approved", issue_number: 100)
    keys = WorkDefinitions.landing_all_lane_keys_for(job)
    single_lane_queries = nil
    holders = keys.each_with_index.map do |key, index|
      owner = Factories.job_record(user:, repository:, state: "failed", issue_number: 101 + index)
      workflow = Workflow.create!(job: owner, trigger_kind: "initial", agent_provider: owner.agent_provider, state: "failed")
      unit = attach_work_unit(workflow, state: "running")
      unit.work_unit_locks.create!(lock_key: key)
      unless key == keys.last
        step = workflow.steps.create!(kind: "implement", position: 1, state: "running")
        step.runs.create!(job: owner, trigger_kind: "initial", agent_provider: owner.agent_provider, state: "running")
      end
      if index.zero?
        first = described_class.new(job)
        single_lane_queries = capture_inspection_sql { first.releasable_unit }
      end
      unit
    end

    availability = described_class.new(job)
    queries = capture_inspection_sql do
      expect(availability.releasable_unit).to eq(holders.last)
    end
    expect(queries.size).to be <= single_lane_queries.size
  end

  %i[external_pr_number fork_review_pr_number].each do |reference|
    it "preserves an existing #{reference} on an empty publication" do
      job, _workflow, step = failed_job
      step.update!(details: { "failure_code" => "pr_open_no_commits_between" })
      expect(described_class.new(job).close_no_change).to be_available
      job.update!(reference => 42)
      expect(described_class.new(job).close_no_change.reason_code).to eq("existing_pull_request")
    end
  end

  it "refuses closure evidence from a superseded attempt" do
    job, _workflow, step = failed_job
    step.declare_failure_problem(Problem.resolve("empty_commit"))
    step.save!
    expect(described_class.new(job).close_no_change).to be_available
    Workflow.create!(job:, trigger_kind: "initial", state: "queued", agent_provider: job.agent_provider)
    expect(described_class.new(job).close_no_change).to be_hidden
  end

  it "returns one typed entry for every repair vocabulary operation" do
    entries = described_class.for(Factories.job_record(user:, repository:))

    expect(entries.keys).to eq(described_class::OPERATIONS)
    expect(entries.values).to all(be_a(described_class::Entry))
    expect(entries.values.map(&:status)).to all(be_in(%w[available disabled hidden]))
  end

  it "disables retry when the recovery branch still has an active Run" do
    job, _workflow, step = failed_job
    step.runs.create!(job:, trigger_kind: "initial", state: "running")

    expect(described_class.new(job).retry_step).to have_attributes(status: "disabled", reason_code: "active_run")
  end

  it "disables retry with the placement reason when no live worker can run it" do
    job, = failed_job
    blocked = RunQueueResolver::Decision.new(queue_name: "runs-macos", requirements: { "os" => [ "macos" ] }, sticky_resume: false,
      blocked_reason: "no_live_worker_for_capabilities", details: {})
    allow(RunQueueResolver).to receive(:resolve_candidate).and_return(blocked)

    expect(described_class.new(job).retry_step).to have_attributes(status: "disabled", reason_code: "no_capable_worker")
  end

  it "requires a failed latest workflow and a captured provider session for resume" do
    job, workflow, step = failed_job
    run = step.runs.create!(job:, trigger_kind: "initial", state: "failed")
    availability = described_class.new(job)
    expect(availability.resume_session).to have_attributes(status: "hidden", reason_code: "session_missing")

    ProviderSession.create!(resumable: run, run:, session_id: "session-1", provider: run.agent_provider || job.agent_provider)
    expect(described_class.new(job).resume_session).to be_available

    workflow.update!(cleaned_up_at: Time.current)
    expect(described_class.new(job).resume_session).to have_attributes(status: "disabled", reason_code: "workspace_lost")
  end

  it "offers answer_question only for a live parked workflow question" do
    job, _workflow, step = failed_job
    run = step.runs.create!(job:, trigger_kind: "initial", state: "failed")
    expect(described_class.new(job).answer_question).to be_hidden

    AgentQuestion.create!(run:, questions: [ { "question" => "Which database?", "options" => nil, "multiple" => false } ], asked_at: Time.current)
    expect(described_class.new(job).answer_question).to be_available
  end

  it "gates approval on auto-merge and reopen on the AASM transition" do
    job = Factories.job_record(user:, repository:, state: "implemented")
    expect(described_class.new(job).approve).to be_available

    repository.update!(auto_merge_enabled: false)
    expect(described_class.new(job.reload).approve).to have_attributes(status: "disabled", reason_code: "auto_merge_disabled")

    closed = Factories.job_record(user:, repository:, state: "closed")
    expect(described_class.new(closed).reopen.available?).to eq(closed.may_reopen?)
  end

  it "disables approval when the loaded Job revision is stale" do
    job = Factories.job_record(user:, repository:, state: "implemented")
    stale_job = Job.find(job.id)
    job.update!(branch_name: "changed-after-render")

    expect(described_class.new(stale_job).approve).to have_attributes(status: "disabled", reason_code: "revision_stale")
  end
end
