require "rails_helper"

# A stacked Job whose pr_open failed on the stack base barrier has no PR, so
# nothing PR-driven will re-drive it. Regression: two Epic children whose
# clean replay onto a parent that held still failed a review-phase grader
# were reported as awaiting_stable_base, retried unchanged until the budget
# ran out, and sat failed with no PR and no pending retry.
RSpec.describe StackedPublicationRedrive do
  include ActiveJob::TestHelper

  let_it_be(:repository) { Factories.repository }
  let_it_be(:parent) do
    Factories.job_record(repository: repository, issue_number: 41).tap do |job|
      job.update!(branch_name: "syrus/issue-41-#{job.id}", pr_number: 41, state: "approved")
    end
  end
  let_it_be(:child) do
    Factories.job_record(repository: repository, issue_number: 42).tap do |job|
      job.update!(parent_job: parent, state: "failed")
    end
  end
  # The chain template a Workflow persisted before pr_open could hand over a
  # failed validation: its pr_open Try only knows the conflict branch.
  let(:legacy_template) do
    node = Workflows::Base.stack_aware_pr_open.to_chain_template
    node["on_failure"] = node["on_failure"].slice("stack_base_rebase_conflict")
    [ { "type" => "step", "kind" => "implement" }, node ]
  end
  let(:workflow) do
    child.workflows.create!(trigger_kind: "initial", agent_provider: "claude", state: "failed", chain_template: legacy_template)
  end
  let!(:implement_step) { Step.create!(workflow: workflow, kind: "implement", position: 0, state: "succeeded") }
  let!(:pr_open_step) do
    Step.create!(workflow: workflow, kind: "pr_open", position: 1, state: "failed",
                 details: { "try_id" => legacy_template.last["id"] })
  end

  def fail_pr_open!(error_class:, message:, classification: "awaiting_stable_base", finished_at: 1.hour.ago)
    Run.create!(job: child, step: pr_open_step, trigger_kind: "initial", agent_provider: "claude", state: "failed",
                finished_at: finished_at).tap do |run|
      RunDiagnostic.create!(run: run, error_class: error_class, error_message: message, problem_code: classification)
      RunFailureClassification.find_or_initialize_by(run: run).update!(classification: classification, retryable: true, confidence: 1.0,
                                        reason: "seeded", classified_at: finished_at)
    end
  end

  def legacy_validation_failure!
    workflow.set_artifact!(StackBaseFreshness::AWAITING_ARTIFACT, {
      "parent_ref" => parent.branch_name, "live_sha" => "c" * 40, "reason" => "validation_failed",
      "message" => "post-rebase validation failed after rebasing onto #{parent.branch_name} (cccccccc)"
    })
    fail_pr_open!(error_class: "Steps::PrOpen::AwaitingStableBase",
                  message: "post-rebase validation failed after rebasing onto #{parent.branch_name} (cccccccc)")
  end

  def moving_parent_failure!(finished_at: 1.hour.ago)
    workflow.set_artifact!(StackBaseFreshness::AWAITING_ARTIFACT, {
      "parent_ref" => parent.branch_name, "live_sha" => "c" * 40, "reason" => "awaiting_stable_base"
    })
    fail_pr_open!(error_class: "Steps::PrOpen::AwaitingStableBase",
                  message: "#{parent.branch_name} moved 4 times while rebasing", finished_at: finished_at)
  end

  describe ".candidate" do
    it "finds a validation failure reported the old way as an unrepaired validation failure" do
      run = legacy_validation_failure!

      candidate = described_class.candidate(child)

      expect(candidate).to have_attributes(reason: :validation_failure_unrepaired, run: run, step: pr_open_step)
    end

    it "finds a validation failure whose persisted template had no branch to expand" do
      pr_open_step.update!(details: pr_open_step.details.merge("failure_code" => "stack_base_validation_failed"))
      fail_pr_open!(error_class: "Steps::PrOpen::StackBaseValidationFailed", message: "post-rebase validation failed",
                    classification: "stack_base_validation_failed")

      expect(described_class.candidate(child)&.reason).to eq(:validation_failure_unrepaired)
    end

    it "leaves the trailing plain pr_open of a repair branch alone: its failure is final by design" do
      pr_open_step.update!(details: { StepDispatcher::BRANCH_PLAIN_STEP => true, "failure_code" => "stack_base_validation_failed" })
      fail_pr_open!(error_class: "Steps::PrOpen::StackBaseValidationFailed", message: "post-rebase validation failed",
                    classification: "stack_base_validation_failed")

      expect(described_class.candidate(child)).to be_nil
    end

    it "keeps waiting while the parent has not changed since a moving-parent failure" do
      moving_parent_failure!

      expect(described_class.candidate(child)).to be_nil
      expect(described_class.candidate(child, parent_event: true)&.reason).to eq(:stack_base_changed)
    end

    it "re-drives a moving-parent failure once the parent has finished new work" do
      moving_parent_failure!(finished_at: 2.hours.ago)
      parent.workflows.create!(trigger_kind: "rebase", agent_provider: "claude", state: "succeeded", finished_at: 1.hour.ago)

      expect(described_class.candidate(child)&.reason).to eq(:stack_base_changed)
    end

    it "re-drives a moving-parent failure once the parent has landed and the child's base moved off it" do
      moving_parent_failure!
      child.update!(parent_job: nil)

      expect(described_class.candidate(child)&.reason).to eq(:stack_base_changed)
    end

    it "waits while a merge train is landing the stack" do
      legacy_validation_failure!
      train = MergeTrain.create!(repository: repository, base_branch: "main", state: "landing", priority: "medium")
      train.members.create!(job: parent, position: 0, state: "included")

      expect(described_class.candidate(child)).to be_nil
      train.update!(state: "succeeded")
      expect(described_class.candidate(child)&.reason).to eq(:validation_failure_unrepaired)
    end

    # Regression: the trailing pr_open of a repair branch ran on a worker
    # without the replayed head, rebuilt the branch from the first implement's
    # checkpoint, replayed that onto the parent again, and conflicted. pr_open
    # now restores the repaired head first; a Workflow that already failed
    # that way gets that pr_open once more.
    describe "a trailing pr_open that replayed older work instead of the repaired head" do
      let!(:replay_step) { Step.create!(workflow: workflow, kind: "stack_base_agent_rebase", position: 2, state: "succeeded") }
      let!(:trailing_pr_open) do
        Step.create!(workflow: workflow, kind: "pr_open", position: 3, state: "failed",
                     details: { StepDispatcher::BRANCH_PLAIN_STEP => true, "failure_code" => "stack_base_rebase_conflict" })
      end
      let!(:trailing_run) do
        Run.create!(job: child, step: trailing_pr_open, trigger_kind: "initial", agent_provider: "claude", state: "failed",
                    finished_at: 10.minutes.ago)
      end

      before do
        pr_open_step.update!(details: pr_open_step.details.merge("try_branch_expanded" => true, "failure_code" => "stack_base_validation_failed"))
        Run.create!(job: child, step: replay_step, trigger_kind: "initial", agent_provider: "claude", state: "succeeded",
                    head_sha: "2" * 40, finished_at: 20.minutes.ago)
      end

      it "re-drives that pr_open once" do
        expect(described_class.candidate(child)).to have_attributes(reason: :repaired_head_unpublished, step: trailing_pr_open, run: trailing_run)

        result = described_class.call(described_class.candidate(child))

        expect(result).to be_started
        expect(trailing_pr_open.reload.state).to eq("queued")
        expect(workflow.reload.artifact(described_class::ARTIFACT)).to include("reason" => "repaired_head_unpublished")
        trailing_pr_open.update!(state: "failed")
        workflow.update!(state: "failed")
        Run.create!(job: child, step: trailing_pr_open, trigger_kind: "initial", agent_provider: "claude", state: "failed", finished_at: Time.current)
        expect(described_class.candidate(child.reload)).to be_nil
      end

      it "leaves it alone when no replay produced a head" do
        replay_step.update!(state: "failed")

        expect(described_class.candidate(child)).to be_nil
      end
    end

    it "ignores a Job that already has a PR" do
      legacy_validation_failure!
      child.update!(pr_number: 77, branch_name: "syrus/issue-42")

      expect(described_class.candidate(child)).to be_nil
    end
  end

  describe ".call" do
    it "gives a legacy Workflow the validation repair branch and retries its pr_open" do
      legacy_validation_failure!
      pending = AutoRetryAttempt.create!(
        job: child, workflow: workflow, run: pr_open_step.latest_run, agent_provider: "claude",
        failure_classification: "awaiting_stable_base", retry_kind: "failed_step", attempt_number: 3,
        scheduled_at: 1.hour.from_now
      )

      result = described_class.call(described_class.candidate(child))

      expect(result).to be_started
      expect(pr_open_step.reload.state).to eq("queued")
      expect(result.run.step).to eq(pr_open_step)
      expect(workflow.reload.state).to eq("running")
      try_node = workflow.chain_template.find { |node| node["type"] == "try" && node["step"] == "pr_open" }
      expect(try_node.dig("on_failure", "stack_base_validation_failed")).to eq(stack_base_recovery_branch_nodes)
      expect(try_node.dig("on_failure", "stack_base_rebase_conflict")).to eq(stack_base_recovery_branch_nodes)
      expect(pending.reload.skipped_reason).to eq(described_class::SUPERSEDED_RETRY_REASON)
      expect(workflow.artifact(described_class::ARTIFACT)).to include("reason" => "validation_failure_unrepaired")
    end

    it "does not retry over a pending retry of another classification" do
      legacy_validation_failure!
      AutoRetryAttempt.create!(
        job: child, workflow: workflow, run: pr_open_step.latest_run, agent_provider: "claude",
        failure_classification: "worker_died", retry_kind: "failed_step", attempt_number: 1,
        scheduled_at: 1.hour.from_now
      )

      result = described_class.call(described_class.candidate(child))

      expect(result).not_to be_started
      expect(pr_open_step.reload.state).to eq("failed")
    end
  end
end
