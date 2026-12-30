require "rails_helper"

RSpec.describe AutoRetryAttempt, type: :model do
  let(:job) { Factories.job }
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

  describe ".budget_scope_for" do
    it "returns attempts matching job, provider, and failure classification" do
      attempt = described_class.create!(valid_attrs)
      described_class.create!(valid_attrs(agent_provider: "codex"))
      other_job = Factories.job
      described_class.create!(valid_attrs(job: other_job, workflow: other_job.latest_workflow, run: nil))

      scope = described_class.budget_scope_for(
        job: job,
        agent_provider: "claude",
        failure_classification: "worker_died"
      )

      expect(scope).to include(attempt)
      expect(scope.count).to eq(1)
    end

    # Regression: a superseded grader timeout was re-planned and skipped three
    # times, which spent the Job's whole `timeout` budget, and a later
    # transient failure of a different Run was never retried at all.
    describe "for a specific Run" do
      let(:superseded_run) do
        Run.create!(job: job, step: run.step, trigger_kind: run.trigger_kind, agent_provider: "claude", state: "skipped")
      end

      before do
        AutoRetryAttempt::SOURCE_RUN_MOOT_SKIPPED_REASON_CODES.each_with_index do |reason_code, index|
          described_class.create!(valid_attrs(run: superseded_run, failure_classification: "timeout",
                                              attempt_number: index + 1, skipped_reason: "source stopped mattering",
                                              skipped_reason_code: reason_code))
        end
      end

      def budget(for_run)
        described_class.budget_scope_for(job: job, agent_provider: "claude", failure_classification: "timeout", run: for_run)
      end

      it "does not charge a different Run for attempts whose own source Run stopped mattering" do
        expect(budget(run)).to be_empty
      end

      it "still charges those attempts to their own source Run, so its re-planning stops" do
        expect(budget(superseded_run).count).to eq(AutoRetryAttempt::SOURCE_RUN_MOOT_SKIPPED_REASON_CODES.size)
      end

      it "still charges every other Run for performed and other skipped attempts" do
        performed = described_class.create!(valid_attrs(run: superseded_run, failure_classification: "timeout",
                                                        attempt_number: 3, performed_at: Time.current))
        not_retryable = described_class.create!(valid_attrs(run: superseded_run, failure_classification: "timeout",
                                                            attempt_number: 4,
                                                            skipped_reason: "#{described_class::NOT_RETRYABLE_SKIP_PREFIX}: timeout",
                                                            skipped_reason_code: "not_retryable"))

        expect(budget(run)).to contain_exactly(performed, not_retryable)
      end

      it "counts every non-exempt attempt Job-wide when no Run is given" do
        expect(described_class.budget_scope_for(job: job, agent_provider: "claude", failure_classification: "timeout").count)
          .to eq(AutoRetryAttempt::SOURCE_RUN_MOOT_SKIPPED_REASON_CODES.size)
      end
    end

    it "excludes skipped attempts from retry budget accounting" do
      described_class.create!(valid_attrs(skipped_reason: "arbitrary copy", skipped_reason_code: "agent_unavailable"))

      scope = described_class.budget_scope_for(
        job: job,
        agent_provider: "claude",
        failure_classification: "worker_died"
      )

      expect(scope).to be_empty
    end

    # An exempt reason that is permanent rather than transient is unbounded
    # recursion: the skip does not advance the budget, the planner still sees
    # room, and it plans another. Runs 121870/121914 reached ~460,000 attempts
    # that way, at two per second, because "failure classification changed" was
    # written for a verdict that had not changed and never would.
    it "counts a not-retryable skip against the budget so the loop terminates" do
      attempt = described_class.create!(
        valid_attrs(skipped_reason: "#{described_class::NOT_RETRYABLE_SKIP_PREFIX}: worker_died_under_resource_pressure",
                    skipped_reason_code: "not_retryable")
      )

      scope = described_class.budget_scope_for(
        job: job,
        agent_provider: "claude",
        failure_classification: "worker_died"
      )

      expect(scope).to include(attempt)
    end

    it "keeps the not-retryable prefix out of the budget exemptions" do
      expect(described_class::BUDGET_EXEMPT_SKIPPED_REASON_CODES).not_to include("not_retryable")
    end

    it "counts retry launch rejections against retry budget accounting" do
      attempt = described_class.create!(
        valid_attrs(skipped_reason: "The initial workflow has not run yet - start or wait for it before retrying.")
      )

      scope = described_class.budget_scope_for(
        job: job,
        agent_provider: "claude",
        failure_classification: "worker_died"
      )

      expect(scope).to include(attempt)
    end

    it "excludes skipped stale non-retryable reclassifications from retry budget accounting" do
      described_class.create!(
        valid_attrs(
          failure_classification: "turn_failed",
          skipped_reason: "copy does not drive the exemption",
          skipped_reason_code: "failure_classification_changed"
        )
      )

      scope = described_class.budget_scope_for(
        job: job,
        agent_provider: "claude",
        failure_classification: "turn_failed"
      )

      expect(scope).to be_empty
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
        expect(described_class.budget_scope_for(job: job, agent_provider: "claude", failure_classification: "worker_died")).not_to include(attempt)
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
