require "rails_helper"

# Interleaving conformance for JobResetSafety.lean. The real reset operation
# and LandingQueueProcessor#land are released together immediately before they
# contend for the same Job row. Exactly one may commit destructive reset or
# landing admission; a merged Job is also checked through the real reset call.
RSpec.describe "Job reset landing safety model conformance", :ci_only do
  self.use_transactional_tests = false

  let(:user) { Factories.user(admin: true, github_token: "ghp_test") }
  let(:repository) { Factories.repository(user:) }
  let(:client) { instance_double(GithubClient, close_pull_request: true, delete_branch: true, delete_ref: true) }

  before do
    allow(GithubClient).to receive(:for).and_return(client)
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_return(true)
  end

  after do
    previous_lock_order_mode = Syrus::LockOrder::Checker.mode
    begin
      Syrus::LockOrder::Checker.mode = :record
      complete_memory_offboarding!(user)
    ensure
      Syrus::LockOrder::Checker.reset!
      Syrus::LockOrder::Checker.mode = previous_lock_order_mode
      ActiveRecord::Base.connection_handler.clear_all_connections!
    end
  end

  it "serializes reset destruction against landing admission" do
    job = Factories.job_with_run(
      user:, repository:, state: "approved", pr_number: 71,
      branch_name: "syrus/reset-race", github_mergeable_state: "clean",
      mergeability_checked_at: Time.current
    )
    run = job.runs.sole
    checkpoint = RunCheckpoint.create!(
      run:, workflow: run.workflow, step: run.step,
      job:, repository:, user:, step_kind: run.step.kind,
      commit_sha: "a" * 40, remote_ref: "refs/syrus/checkpoints/reset-race", status: "published"
    )
    processor = LandingQueueProcessor.new
    landing_workflow = instance_double(Workflow, trigger_kind: "auto_merge", slug: "WF-model")

    allow(processor).to receive(:blockage_for).and_return({ blocked_reason: nil })
    allow(processor).to receive(:mergeability_admits_landing?).and_return(true)
    allow(processor).to receive(:delivery_policy_for).and_return(instance_double(DeliveryPolicy))
    allow(processor).to receive(:landing_lock_key_for).and_return(nil)
    allow(processor).to receive(:active_landing_workflow_for_job?).and_return(false)
    allow(WorkDefinitions).to receive(:free_landing_lane_for).and_return(nil)
    allow(WorkUnits::Launcher).to receive(:instantiate).and_return(landing_workflow)
    allow(WorkUnits::Launcher).to receive(:start!)
    allow(WorkflowActivity).to receive(:landing_workflow_dispatched!)
    allow(processor).to receive(:audit)

    reset = ResetJobs::Operation.new(job:, user:, reason: "conformance")
    allow(Lineage).to receive(:lock_all!).and_wrap_original do |original, records|
      Thread.current[:job_reset_safety_barrier]&.wait(:job_lock)
      original.call(records)
    end
    allow(job).to receive(:lock!).and_wrap_original do |original|
      Thread.current[:job_reset_safety_barrier]&.wait(:job_lock)
      original.call
    end

    callers = [
      ->(barrier) { with_barrier(barrier) { reset.call } },
      ->(barrier) { with_barrier(barrier) { processor.send(:land, job) } }
    ]

    run_concurrent_writers(callers, timeout: 60, barrier_timeout: 60)

    job.reload
    if job.landing?
      expect(client).not_to have_received(:close_pull_request)
      expect(client).not_to have_received(:delete_branch)
      expect(client).not_to have_received(:delete_ref)
      expect(RunCheckpoint.where(id: checkpoint.id)).to exist
    else
      expect(job).to be_queued
      expect(client).to have_received(:close_pull_request).with(repository.slug, 71)
      expect(client).to have_received(:delete_branch).with(repository.slug, "syrus/reset-race")
      expect(client).to have_received(:delete_ref).with(repository.slug, checkpoint.remote_ref)
    end
  end

  it "refuses a merged Job without touching its PR, branch, or checkpoint" do
    job = Factories.job_record(user:, repository:, state: "closed", closure_reason: "pr_merged",
      pr_number: 72, branch_name: "syrus/already-merged")

    expect {
      ResetJobs::Operation.new(job:, user:, reason: "conformance").call
    }.to raise_error(ArgumentError)

    expect(client).not_to have_received(:close_pull_request)
    expect(client).not_to have_received(:delete_branch)
    expect(client).not_to have_received(:delete_ref)
    expect(job.reload).to have_attributes(state: "closed", closure_reason: "pr_merged")
  end

  private

  def with_barrier(barrier)
    Thread.current[:job_reset_safety_barrier] = barrier
    yield
  ensure
    Thread.current[:job_reset_safety_barrier] = nil
  end
end
