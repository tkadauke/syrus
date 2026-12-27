require "rails_helper"

RSpec.describe Repairs::Availability do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:, auto_merge_enabled: true) }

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

  it "keeps reconcile_job_state as the structured operation identity" do
    job = Factories.job_record(user:, repository:, state: "running")
    allow(RepairPreflight).to receive(:reconcile_job_state).and_return(
      RepairEligibility.new(status: "noop", operation: "reconcile_job_state")
    )

    entry = described_class.check(job, :reconcile_job_state, mode: "auto")

    expect(entry).to have_attributes(operation: "reconcile_job_state", status: "disabled", reason_code: "state_already_consistent")
  end
end
