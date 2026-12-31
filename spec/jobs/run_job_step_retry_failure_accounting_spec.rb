require "rails_helper"

# A retryable Step failure that StepDispatcher reruns in place is not the
# Workflow's failure. Counted toward max_job_failures, a Workflow one failure
# short of the limit reopened the Step with a fresh Run and then failed in the
# same second, cancelling that Run and leaving its failing Step queued.
RSpec.describe RunJob, "failure accounting for a dispatcher step retry" do
  let_it_be(:job) { Factories.job(issue_number: 4242) }
  let_it_be(:workflow) { Workflow.create!(job: job, trigger_kind: "initial") }
  let_it_be(:implement) { Step.create!(workflow: workflow, kind: "implement", position: 0) }
  let_it_be(:pr_open) { Step.create!(workflow: workflow, kind: "pr_open", position: 1) }

  let(:missing_tool_handler) do
    Class.new(Steps::Base) do
      def call
        fail_with!(:missing_required_tool_call, "agent didn't call submit_report")
      end
    end
  end

  before do
    implement.update!(next_step_id: pr_open.id)
    allow(Steps).to receive(:handler_for).and_return(missing_tool_handler)
    allow(RunHostAdmission).to receive(:call) do |run:, **|
      RunHostAdmission::Decision.new(action: "admit", reason: "test", delay: nil, details: { "run_id" => run.id })
    end
  end

  it "does not fail the Workflow out from under the rerun it just queued" do
    StepDispatcher.start_workflow(workflow)
    failed_run = implement.runs.sole
    workflow.update_columns(failure_count: AppSetting.max_job_failures - 1)

    expect { described_class.perform_now(failed_run.id) }.to raise_error(Steps::Base::StepFailed)

    expect(failed_run.reload).to be_failed
    expect(failed_run.run_failure_classification.classification).to eq("missing_required_tool_call")
    expect(workflow.reload).not_to be_failed
    expect(workflow.failure_count).to eq(AppSetting.max_job_failures - 1)
    expect(implement.reload).to be_queued
    retry_run = implement.runs.where.not(id: failed_run.id).sole
    expect(retry_run).to be_queued
  end

  it "counts the failure once the Step's own rerun budget is spent" do
    StepDispatcher.start_workflow(workflow)
    # Spend the in-place reruns: StepDispatcher stops after
    # INFRASTRUCTURE_STEP_RETRY_LIMIT reruns and hard-fails the Workflow.
    run = implement.runs.sole
    (StepDispatcher::INFRASTRUCTURE_STEP_RETRY_LIMIT + 1).times do
      expect { described_class.perform_now(run.id) }.to raise_error(Steps::Base::StepFailed)
      run = implement.reload.runs.where(state: Run::ACTIVE_STATES).first
      break unless run
    end

    expect(workflow.reload).to be_failed
    expect(implement.reload).to be_failed
    expect(implement.runs.reorder(:id).last).to be_failed
    expect(workflow.failure_count).to eq(1)
  end
end
