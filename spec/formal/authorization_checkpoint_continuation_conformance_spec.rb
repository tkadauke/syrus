require "rails_helper"

# Interleaving conformance for AuthorizationCheckpointContinuation: duplicate
# RunJob deliveries contend through the real checkpoint row lock while the
# reconciler observes whether the Run is still resolving authorization.
RSpec.describe "authorization checkpoint continuation model conformance", :ci_only do
  self.use_transactional_tests = false

  let(:email) { "authorization-checkpoint-#{SecureRandom.hex(6)}@example.com" }
  let(:user) { Factories.user(email_address: email) }
  let(:repository) { Factories.repository(user:) }

  after do
    complete_memory_offboarding!(User.find_by(email_address: email)) if User.exists?(email_address: email)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  def checkpointed_run
    job = Factories.job(user:, repository:)
    workflow = job.workflows.first
    run = workflow.runs.first
    workflow.update!(state: "running")
    run.step.update!(state: "running")
    run.update!(state: "running", started_at: Time.current, prompt: "original", parent_session_id: "session")
    [ checkpoint_request(run), run ]
  end

  def checkpoint_request(run)
    request = ChatPendingAction.create!(
      request_kind: "authorization_request", user:, repository:, origin: run,
      subject: user, runtime_role: "implementer", purpose: "Protected operation",
      deduplication_key: "authorization-checkpoint-#{SecureRandom.hex(6)}"
    )
    request.checkpoint_authorization!(payload: { provider: "codex", cursor: "checkpoint" })
    request
  end

  it "allows exactly one duplicate RunJob delivery to claim the continuation" do
    request, run = checkpointed_run
    AuthorizationContinuations::Coordinator.call(request:, outcome: :approved, tool_result: { "value" => 7 })

    results = Queue.new
    callers = 2.times.map do
      lambda do |barrier|
        runner = RunJob.new
        runner.instance_variable_set(:@run, Run.find(run.id))
        barrier.wait(:claim)
        results << runner.send(:claim_authorization_continuation!)
      end
    end

    run_concurrent_writers(callers, timeout: 60, barrier_timeout: 60)

    expect(2.times.map { results.pop }).to contain_exactly(true, false)
    expect(request.reload).to have_attributes(checkpoint_state: "resumed", resume_attempts: 1)
  end

  it "claims only the identifiable response when another checkpoint lacks evidence" do
    request, run = checkpointed_run
    missing = checkpoint_request(run)
    missing.begin_authorization_resume!
    allow(RunJob).to receive(:set).and_return(double(perform_later: true))
    AuthorizationContinuations::Coordinator.call(request:, outcome: :approved, tool_result: "ready result")

    expect(AuthorizationContinuations::RunOrigin.claim!(run)).to be(true)
    expect(request.reload.checkpoint_state).to eq("resumed")
    expect(missing.reload.checkpoint_state).to eq("resume_failed")
    expect(run.reload.prompt).to include("ready result")
    expect(run.prompt).not_to include("original")
    expect(AuthorizationContinuations::RunOrigin.claim!(run)).to be(false)
  end

  it "keeps every unresolved checkpoint protected from orphan classification" do
    request, run = checkpointed_run
    reconciler = WorkEngine::Reconciler.new(source: "formal_conformance")

    expect(reconciler.send(:authorization_checkpoint_waiting?, run.reload)).to be(true)
    request.begin_authorization_resume!
    expect(reconciler.send(:authorization_checkpoint_waiting?, run.reload)).to be(true)
    request.fail_authorization_resume!(RuntimeError.new("queue unavailable"))
    expect(reconciler.send(:authorization_checkpoint_waiting?, run.reload)).to be(true)
  end

  it "restores the old prompt when dispatch fails" do
    request, run = checkpointed_run
    outage = ActiveJob::EnqueueError.new("queue unavailable")
    allow(RunJob).to receive(:set).and_raise(outage)

    expect do
      AuthorizationContinuations::Coordinator.call(request:, outcome: :approved, tool_result: { "value" => 7 })
    end.to raise_error(ActiveJob::EnqueueError) { |error| expect(error).to equal(outage) }

    expect(run.reload).to have_attributes(prompt: "original", parent_session_id: "session")
    expect(request.reload.checkpoint_state).to eq("resume_failed")
  end
end
