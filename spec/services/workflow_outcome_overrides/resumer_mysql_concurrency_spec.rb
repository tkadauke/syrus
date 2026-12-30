require "rails_helper"

RSpec.describe WorkflowOutcomeOverrides::Resumer, "MySQL review supersession concurrency", :ci_only do
  self.use_transactional_tests = false

  before do
    skip "MySQL row locking is required" unless ActiveRecord::Base.connection.adapter_name == "Mysql2"
  end

  after do
    @job&.destroy!
    complete_memory_offboarding!(@user)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "serializes a repair Run claim behind review supersession without deadlocking" do
    @user = Factories.user
    @job = Factories.job(user: @user)
    workflow = @job.workflows.last
    reviewed_sha = "d" * 40
    vote = {
      "iteration" => 1, "step_id" => 46, "run_id" => 47,
      "provider" => "codex", "model" => "gpt-5", "verdict" => "needs_work",
      "critique" => "False positive."
    }
    workflow.set_artifact!("adversarial_review_iterations", [ vote ])
    review = Step.create!(workflow:, kind: "adversarial_review", position: 40, state: "succeeded",
      iteration: 1, loop_id: "claim-race", details: { "reviewed_head_sha" => reviewed_sha })
    repair = Step.create!(workflow:, kind: "implement", position: 41, state: "queued",
      iteration: 2, loop_id: "claim-race")
    continuation = Step.create!(workflow:, kind: "summarize", position: 42)
    run = Run.create!(job: @job, step: repair, trigger_kind: workflow.trigger_kind)
    review.update!(next_step_id: repair.id)
    repair.update!(next_step_id: continuation.id)
    continuation.update!(depends_on_ids: [ repair.id ])
    override = record_review_override(workflow:, step: review, vote:, reviewed_sha:)

    supersession_locked = Queue.new
    release_supersession = Queue.new
    claim_started = Queue.new
    initial_attempt = run.execution_attempt
    allow(ReviewEvidence::ArtifactUpdate).to receive(:call!).and_wrap_original do |original, **args, &block|
      if args[:workflow] == workflow && args[:artifact_key] == "adversarial_review_iterations"
        supersession_locked << true
        await_signal(release_supersession, "release of review supersession")
      end
      original.call(**args, &block)
    end
    allow(Lineage).to receive(:lock!).and_wrap_original do |original, record|
      claim_started << true if record == run && record.queued?
      original.call(record)
    end

    supersession = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        described_class.call(override: WorkflowOutcomeOverride.find(override.id))
      end
    ensure
      supersession_locked.close
    end
    await_signal(supersession_locked, "review supersession to lock the repair")

    claimant = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        RunJob.new.tap { |executor| executor.queue_name = "runs" }.perform(run.id)
      end
    ensure
      claim_started.close
    end
    await_signal(claim_started, "repair claimant to attempt the lock")

    # Probe from a third connection while supersession holds the repair.
    # A slow claimant alone cannot make this assertion pass.
    unlocked = Run.transaction { Run.lock("FOR UPDATE SKIP LOCKED").find_by(id: run.id) }
    expect(unlocked).to be_nil, "the repair run must stay locked until supersession commits"
    release_supersession << true
    expect(supersession.join(60)&.value).to eq(override), "review supersession did not finish"
    expect(claimant.join(60)).to be_present, "repair claimant did not finish"

    expect(run.reload.execution_attempt).to eq(initial_attempt)
    expect(override.reload).to be_consumed
    expect(repair.reload).to be_skipped
    expect(run.reload).to be_cancelled
    expect(continuation.reload.runs.count).to eq(1)
  ensure
    release_supersession << true if supersession&.alive?
    [ supersession, claimant ].compact.each { |thread| thread.kill unless thread.join(60) }
  end

  private

  def await_signal(queue, participant)
    queue.pop(timeout: 60) || raise("Did not observe #{participant}")
  end

  def record_review_override(workflow:, step:, vote:, reviewed_sha:)
    identity = WorkflowOutcomeOverrides::ReviewVerdict.gate_identity(
      review_kind: "adversarial_review", panel_id: nil, vote:
    )
    digest = WorkflowOutcomeOverrides::ReviewVerdict.evidence_digest(vote)
    WorkflowOutcomeOverride.record!(
      gate_failure: { outcome: "failed", technically_overridable: true, structural: false,
                      gate_identity: identity, evidence_digest: digest },
      job: @job, workflow:, step:, actor: @user, gate_kind: "review", gate_identity: identity,
      candidate_head_sha: reviewed_sha, prompt_version: "adversarial_review", evidence_digest: digest,
      channel: "ui", reason: "Confirmed false positive", permission_decision: { "policy" => "allow" }
    )
  end
end
