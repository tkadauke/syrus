require "rails_helper"

RSpec.describe AutoRetryAttempt, type: :model do
  let_it_be(:job) { Factories.job }
  let(:workflow) { job.latest_workflow }
  let(:run) { workflow.runs.first }

  def valid_attrs(overrides = {})
    {
      job: job,
      workflow: workflow,
      run: run,
      agent_provider: "claude",
      failure_classification: "worker_died",
      retry_kind: "failed_step",
      attempt_number: 1,
      scheduled_at: 5.minutes.from_now
    }.merge(overrides)
  end

  # perform_later answers false, without raising, when the queue refuses the
  # job. The attempt then stayed pending with nothing scheduled to run it, and
  # every later retry of its Workflow was refused as "retry already pending",
  # with nothing left to unblock it (F171).
  describe "#enqueue_retry_job!" do
    include ActiveJob::TestHelper

    it "enqueues the AutoRetryJob that drives the attempt" do
      attempt = described_class.create!(valid_attrs)

      expect { expect(attempt.enqueue_retry_job!).to be(true) }.to have_enqueued_job(AutoRetryJob).with(attempt.id)
      expect(attempt.reload.skipped_reason).to be_nil
    end

    it "skips the attempt when the queue does not accept its job" do
      attempt = described_class.create!(valid_attrs)
      adapter = AutoRetryJob.queue_adapter
      allow(adapter).to receive(:enqueue_at).and_call_original
      allow(adapter).to receive(:enqueue_at).with(an_instance_of(AutoRetryJob), anything).and_raise(ActiveJob::EnqueueError)

      expect(attempt.enqueue_retry_job!).to be(false)
      expect(attempt.reload.skipped_reason).to eq(described_class::ENQUEUE_FAILED_SKIP_REASON)
      expect(described_class.pending.where(id: attempt.id)).to be_empty
    end
  end

  it "is valid with all required attributes" do
    attempt = described_class.new(valid_attrs)
    expect(attempt).to be_valid
  end

  it "requires an agent_provider" do
    expect(described_class.new(valid_attrs(agent_provider: nil))).not_to be_valid
  end

  it "rejects unknown agent providers" do
    expect(described_class.new(valid_attrs(agent_provider: "gpt-4"))).not_to be_valid
  end

  it "accepts all known agent providers" do
    User.agent_providers.each do |provider|
      expect(described_class.new(valid_attrs(agent_provider: provider))).to be_valid
    end
  end

  it "requires a failure_classification" do
    expect(described_class.new(valid_attrs(failure_classification: nil))).not_to be_valid
  end

  it "requires a retry_kind" do
    expect(described_class.new(valid_attrs(retry_kind: nil))).not_to be_valid
  end

  it "rejects unknown retry kinds" do
    expect(described_class.new(valid_attrs(retry_kind: "teleport"))).not_to be_valid
  end

  it "accepts all known retry kinds" do
    AutoRetryAttempt::RETRY_KINDS.each do |kind|
      expect(described_class.new(valid_attrs(retry_kind: kind))).to be_valid
    end
  end

  it "requires attempt_number to be a positive integer" do
    expect(described_class.new(valid_attrs(attempt_number: 0))).not_to be_valid
    expect(described_class.new(valid_attrs(attempt_number: -1))).not_to be_valid
    expect(described_class.new(valid_attrs(attempt_number: 1))).to be_valid
  end

  it "requires scheduled_at" do
    expect(described_class.new(valid_attrs(scheduled_at: nil))).not_to be_valid
  end

  it "permits a nil run (optional association)" do
    expect(described_class.new(valid_attrs(run: nil))).to be_valid
  end

  describe ".charged_for" do
    def charged
      described_class.charged_for(job: job, agent_provider: "claude", failure_classification: "worker_died")
    end

    it "returns attempts matching job, provider, and failure classification" do
      attempt = described_class.create!(valid_attrs)
      described_class.create!(valid_attrs(agent_provider: "codex"))
      other_job = Factories.job
      described_class.create!(valid_attrs(job: other_job, workflow: other_job.latest_workflow, run: nil))

      expect(charged).to contain_exactly(attempt)
    end

    it "leaves out an attempt skipped as a wait" do
      attempt = described_class.create!(valid_attrs)
      attempt.skip!("job is terminal", disposition: described_class::WAIT_DISPOSITION)

      expect(attempt.reload.skip_disposition).to eq("wait")
      expect(charged).to be_empty
    end

    # The disposition is written where the skip happens. A reason that merely
    # reads like a transient one is charged: nothing parses the text.
    it "charges a skip that states no disposition, whatever its reason says" do
      attempt = described_class.create!(valid_attrs(skipped_reason: "That agent is not available for retry."))

      expect(attempt.skip_disposition).to eq("charged")
      expect(charged).to include(attempt)
    end

    # An unbounded exemption is unbounded recursion: the skip does not advance
    # the budget, the planner still sees room, and it plans another. About
    # 460,000 attempts at two per second came from one permanent reason that was
    # treated as transient. A not-retryable verdict is charged.
    it "counts a not-retryable skip so the loop terminates" do
      attempt = described_class.create!(
        valid_attrs(skipped_reason: "#{described_class::NOT_RETRYABLE_SKIP_PREFIX}: worker_died_under_resource_pressure")
      )

      expect(charged).to include(attempt)
    end

    it "counts retry launch rejections" do
      attempt = described_class.create!(
        valid_attrs(skipped_reason: "The initial workflow has not run yet - start or wait for it before retrying.")
      )

      expect(charged).to include(attempt)
    end

    it "rejects a disposition outside the declared set" do
      expect(described_class.new(valid_attrs(skip_disposition: "exempt"))).not_to be_valid
    end
  end

  describe "the ladder cursor" do
    def cursor
      RepairLadderCursor.find_by!(job: job, agent_provider: "claude", problem_code: "worker_died")
    end

    it "advances with every attempt created, whichever path creates it" do
      described_class.create!(valid_attrs)
      described_class.create!(valid_attrs(attempt_number: 2))

      expect(cursor.rung_index).to eq(2)
      expect(RepairLadderCursor.next_attempt_number(job: job, agent_provider: "claude", problem_code: "worker_died")).to eq(3)
    end

    it "starts a cursor seeded from the attempts that predate it, without counting a new attempt twice" do
      described_class.create!(valid_attrs)
      RepairLadderCursor.delete_all
      described_class.create!(valid_attrs(attempt_number: 2))

      expect(cursor.rung_index).to eq(2)
    end

    it "gives the rung back for a wait" do
      attempt = described_class.create!(valid_attrs)

      attempt.skip!("job is terminal", disposition: described_class::WAIT_DISPOSITION)

      expect(cursor.rung_index).to eq(0)
      expect(cursor.waits_used).to eq(1)
    end

    it "keeps a charged skip's rung" do
      attempt = described_class.create!(valid_attrs)

      attempt.skip!("auto-retry execution failed")

      expect(cursor.rung_index).to eq(1)
      expect(cursor.waits_used).to eq(0)
    end

    # Bounded waits (RepairLadder.lean `ladder_terminates`): after MAX_WAITS a
    # wait charges like any skip, so a permanent reason cannot spin forever.
    it "charges a wait once the scope's waits are spent" do
      (RepairLadder::MAX_WAITS + 2).times do |i|
        described_class.create!(valid_attrs(attempt_number: i + 1))
          .skip!("job is terminal", disposition: described_class::WAIT_DISPOSITION)
      end

      expect(cursor.waits_used).to eq(RepairLadder::MAX_WAITS)
      expect(cursor.rung_index).to eq(2)
      expect(described_class.where(skip_disposition: "charged").count).to eq(2)
    end

    it "does not restart when the failure is classified differently on a later Run" do
      described_class.create!(valid_attrs)
      described_class.create!(valid_attrs(failure_classification: "timeout"))
      described_class.create!(valid_attrs(attempt_number: 2))

      expect(cursor.rung_index).to eq(2)
      expect(RepairLadderCursor.find_by!(job: job, agent_provider: "claude", problem_code: "timeout").rung_index).to eq(1)
    end
  end

  describe ".skip_reason_category" do
    it "categorizes a nil skipped_reason_code as none" do
      expect(described_class.skip_reason_category(nil)).to eq("none")
      expect(described_class.skip_reason_category("")).to eq("none")
    end

    it "categorizes a not-retryable skip separately from the budget-exempt categories" do
      expect(described_class.skip_reason_category("not_retryable")).to eq("not_retryable")
    end

    it "categorizes every budget-exempt code into its own bounded slug" do
      expect(described_class.skip_reason_category("agent_unavailable")).to eq("agent_unavailable")
      expect(described_class.skip_reason_category("job_terminal")).to eq("job_terminal")
    end

    it "categorizes an unrecognized skipped_reason as other" do
      expect(described_class.skip_reason_category("retry budget exhausted for claude/worker_died")).to eq("other")
    end

    # The regression this metric exists to guard: "failure classification
    # changed" was written for a verdict that had not actually changed, and
    # -- because that exact string sat in BUDGET_EXEMPT_SKIPPED_REASON_PREFIXES
    # -- every skip categorized here into "failure_classification_changed"
    # rather than counting against the retry budget, producing ~460,000
    # attempts at two per second before anyone noticed (see
    # CLAUDE.md "Failure resilience"). A rate spike on this exact category is
    # the direct instrument for that regression recurring.
    it "categorizes the historically-buggy 'failure classification changed' skip into its own budget-exempt category" do
      expect(described_class.skip_reason_category("failure_classification_changed")).to eq("failure_classification_changed")
      expect(AutoRetryAttempt::BUDGET_EXEMPT_SKIPPED_REASON_CODES).to include("failure_classification_changed")
    end
  end

  describe ".retry_workflow_scheduled_for?" do
    it "treats performed retry_workflow attempts as scheduled ownership for the source workflow" do
      attempt = described_class.create!(
        valid_attrs(retry_kind: "retry_workflow", performed_at: Time.current)
      )

      expect(described_class.retry_workflow_scheduled_for?(workflow)).to eq(true)

      attempt.update!(skipped_reason: "source workflow was already superseded by a successful workflow")

      expect(described_class.retry_workflow_scheduled_for?(workflow)).to eq(false)
    end

    it "enforces at most one unskipped retry_workflow attempt for a source workflow" do
      attempt = described_class.create!(valid_attrs(retry_kind: "retry_workflow", performed_at: Time.current))

      expect(attempt.retry_workflow_uniqueness_key).to eq("retry_workflow")

      expect {
        described_class.create!(valid_attrs(retry_kind: "retry_workflow", failure_classification: "timeout"))
      }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    it "allows skipped retry_workflow attempts to coexist with active retry_workflow ownership" do
      skipped = described_class.create!(
        valid_attrs(retry_kind: "retry_workflow", skipped_reason: "retry target is missing")
      )

      expect(skipped.retry_workflow_uniqueness_key).to be_nil
      expect {
        described_class.create!(valid_attrs(retry_kind: "retry_workflow", failure_classification: "timeout"))
      }.to change(described_class, :count).by(1)
    end
  end

  describe ".prune_stale_pending!" do
    it "skips pending attempts for terminal jobs" do
      attempt = described_class.create!(valid_attrs)
      job.update_columns(state: "closed", closure_reason: "pr_merged")

      expect {
        expect(described_class.prune_stale_pending!).to eq(1)
      }.to change { attempt.reload.skipped_reason_code }.from(nil).to("job_terminal")
      expect(attempt.skipped_reason).to be_present
    end

    it "skips pending attempts superseded by a newer successful workflow" do
      attempt = described_class.create!(valid_attrs)
      workflow.update_columns(state: "failed", finished_at: 10.minutes.ago)
      Workflow.create!(
        job: job,
        trigger_kind: "retry",
        state: "succeeded",
        created_at: 5.minutes.ago,
        started_at: 5.minutes.ago,
        finished_at: 4.minutes.ago
      )

      expect {
        expect(described_class.prune_stale_pending!).to eq(1)
      }.to change { attempt.reload.skipped_reason_code }.from(nil).to("source_workflow_superseded")
      expect(attempt.skipped_reason).to be_present
    end

    it "skips pending attempts whose source step has already recovered" do
      attempt = described_class.create!(valid_attrs)
      run.step.update_columns(state: "succeeded", finished_at: Time.current)

      expect {
        expect(described_class.prune_stale_pending!).to eq(1)
      }.to change { attempt.reload.skipped_reason_code }.from(nil).to("source_step_recovered")
      expect(attempt.skipped_reason).to be_present
    end

    # Regression: a failed grader_collect in a loop's first iteration kept its
    # pending retry after the loop moved on to later iterations (and then
    # stopped on no progress). The retry later re-ran that superseded collect,
    # which reopened the stopped Workflow; it failed again and scheduled the
    # next retry, hourly, for eight hours.
    it "skips pending attempts whose source step a later loop iteration superseded" do
      attempt = described_class.create!(valid_attrs)
      run.step.update_columns(kind: "grader_collect", loop_id: "grade", iteration: 1, state: "failed")
      workflow.steps.create!(kind: "grader_collect", loop_id: "grade", iteration: 2, position: 50, state: "failed")

      expect {
        expect(described_class.prune_stale_pending!).to eq(1)
      }.to change { attempt.reload.skipped_reason_code }.from(nil).to("source_step_superseded")
      expect(attempt.skipped_reason).to be_present
    end

    it "keeps pending attempts for the latest iteration of a loop" do
      run.step.update_columns(kind: "grader_collect", loop_id: "grade", iteration: 2, state: "failed")
      workflow.steps.create!(kind: "grader_collect", loop_id: "grade", iteration: 1, position: 1, state: "failed")
      attempt = described_class.create!(valid_attrs)

      expect(attempt.stale_pending_reason).to be_nil
    end

    it "does not prune active repair attempts superseded only by successful maintenance" do
      attempt = described_class.create!(valid_attrs(retry_kind: "retry_workflow"))
      workflow.update_columns(trigger_kind: "ci_failure", state: "failed", finished_at: 10.minutes.ago)
      Workflow.create!(
        job: job,
        trigger_kind: "rebase",
        state: "succeeded",
        created_at: 5.minutes.ago,
        started_at: 5.minutes.ago,
        finished_at: 4.minutes.ago
      )

      expect(described_class.prune_stale_pending!).to eq(0)
      expect(attempt.reload.skipped_reason).to be_nil
    end

    it "prunes active repair attempts superseded by newer successful validation" do
      attempt = described_class.create!(valid_attrs(retry_kind: "retry_workflow"))
      workflow.update_columns(trigger_kind: "ci_failure", state: "failed", finished_at: 10.minutes.ago)
      validated = Workflow.create!(
        job: job,
        trigger_kind: "retry",
        state: "succeeded",
        created_at: 5.minutes.ago,
        started_at: 5.minutes.ago,
        finished_at: 4.minutes.ago
      )
      validated.steps.create!(kind: "grader_collect", position: 0, state: "succeeded")

      expect {
        expect(described_class.prune_stale_pending!).to eq(1)
      }.to change { attempt.reload.skipped_reason_code }.from(nil).to("source_workflow_superseded")
      expect(attempt.skipped_reason).to be_present
    end

    context "when the job branch head moved" do
      before do
        run.update_columns(head_sha: "a" * 40, finished_at: 10.minutes.ago)
      end

      it "skips the attempt and routes the job to re-evaluation" do
        attempt = described_class.create!(valid_attrs)
        job.update_columns(mergeability_head_sha: "b" * 40, mergeability_checked_at: 1.minute.ago)

        expect { expect(described_class.prune_stale_pending!).to eq(1) }
          .to have_enqueued_job(WorkEngine::ReconcileJob).with(hash_including(job_id: job.id))

        expect(attempt.reload.skipped_reason_code).to eq("branch_rewritten")
        expect(attempt.skipped_reason).to be_present
        expect(attempt.skip_disposition).to eq(described_class::WAIT_DISPOSITION)
        expect(described_class.charged_for(job: job, agent_provider: "claude", failure_classification: "worker_died")).not_to include(attempt)
      end

      it "leaves the attempt pending when the head is unchanged" do
        attempt = described_class.create!(valid_attrs)
        job.update_columns(mergeability_head_sha: "a" * 40, mergeability_checked_at: 1.minute.ago)

        expect(described_class.prune_stale_pending!).to eq(0)
        expect(attempt.reload.skipped_reason).to be_nil
      end

      it "skips the attempt when only the effective base moved" do
        run.update_columns(base_sha: "c" * 40)
        attempt = described_class.create!(valid_attrs)
        job.update_columns(mergeability_head_sha: "a" * 40, mergeability_base_sha: "d" * 40, mergeability_checked_at: 1.minute.ago)

        expect(attempt.stale_pending_reason_code).to eq("branch_rewritten")
        expect { attempt.skip_stale_pending!(attempt.stale_pending_reason) }
          .to have_enqueued_job(WorkEngine::ReconcileJob).with(hash_including(job_id: job.id))
      end

      it "leaves the attempt pending when head and base are both unchanged" do
        run.update_columns(base_sha: "c" * 40)
        attempt = described_class.create!(valid_attrs)
        job.update_columns(mergeability_head_sha: "a" * 40, mergeability_base_sha: "c" * 40, mergeability_checked_at: 1.minute.ago)

        expect(attempt.stale_pending_reason).to be_nil
      end

      it "ignores a head recorded before the source run finished" do
        attempt = described_class.create!(valid_attrs)
        job.update_columns(mergeability_head_sha: "b" * 40, mergeability_checked_at: 20.minutes.ago)

        expect(attempt.stale_pending_reason).to be_nil
      end
    end

    it "leaves still-actionable pending attempts alone" do
      attempt = described_class.create!(valid_attrs)

      expect(described_class.prune_stale_pending!).to eq(0)
      expect(attempt.reload.skipped_reason).to be_nil
    end
  end
end
