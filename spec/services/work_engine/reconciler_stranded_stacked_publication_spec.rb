require "rails_helper"

# Regression: a stacked Epic child replayed cleanly onto a parent that held
# still, but the combined tree failed a review-phase grader. pr_open reported
# it as awaiting_stable_base; the retry ladder replayed the same rebase until
# the budget ran out and then planned operator_review_retry_budget_exhausted.
# The Job had no PR, so nothing else would ever re-drive it.
RSpec.describe WorkEngine::Reconciler do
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
  let(:legacy_template) do
    node = Workflows::Base.stack_aware_pr_open.to_chain_template
    node["on_failure"] = node["on_failure"].slice("stack_base_rebase_conflict")
    [ node ]
  end
  let(:workflow) do
    child.workflows.create!(trigger_kind: "initial", agent_provider: "claude", state: "failed", chain_template: legacy_template)
  end
  let!(:pr_open_step) do
    Step.create!(workflow: workflow, kind: "pr_open", position: 0, state: "failed",
                 details: { "try_id" => legacy_template.first["id"] })
  end
  let(:message) { "post-rebase validation failed after rebasing onto #{parent.branch_name} (89fe275f)" }

  around do |example|
    clear_enqueued_jobs
    example.run
    clear_enqueued_jobs
  end

  before do
    workflow.set_artifact!(StackBaseFreshness::AWAITING_ARTIFACT, {
      "parent_ref" => parent.branch_name, "live_sha" => "8" * 40, "reason" => "validation_failed", "message" => message
    })
    # The same failure three times: the retry budget for it is spent.
    3.times do |index|
      Run.create!(job: child, step: pr_open_step, trigger_kind: "initial", agent_provider: "claude", state: "failed",
                  finished_at: (3 - index).hours.ago).tap do |run|
        RunDiagnostic.create!(run: run, error_class: "Steps::PrOpen::AwaitingStableBase", error_message: message,
                              problem_code: "awaiting_stable_base")
        RunFailureClassification.find_or_initialize_by(run: run).update!(classification: "awaiting_stable_base", retryable: true,
                                          confidence: 1.0, reason: "seeded", classified_at: run.finished_at)
      end
    end
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)
  end

  it "detects the stranded publication instead of holding it for an operator" do
    result = described_class.call(source: "spec", job_id: child.id)

    kinds = result.issues.map(&:kind)
    expect(kinds).to include("stranded_stacked_publication")
    expect(kinds).not_to include("retryable_run_failure")
    plan = result.repair_plans.find { |candidate| candidate.issue_kind == "stranded_stacked_publication" }
    expect(plan).to have_attributes(action: "redrive_stacked_publication", auto_executable: true)
  end

  it "re-drives its pr_open with the validation repair branch in place" do
    expect {
      described_class.call(source: "spec", job_id: child.id, execute_repairs: true)
    }.to change { pr_open_step.runs.count }.by(1)

    expect(pr_open_step.reload.state).to eq("queued")
    expect(pr_open_step.runs.active.sole).to be_queued
    try_node = workflow.reload.chain_template.first
    expect(try_node.dig("on_failure", "stack_base_validation_failed")).to eq(stack_base_recovery_branch_nodes)
  end

  it "does not re-drive the same failure twice" do
    described_class.call(source: "spec", job_id: child.id, execute_repairs: true)
    # The re-driven pr_open now fails the new way and its branch expands, so
    # the Workflow keeps running rather than coming back here.
    latest = pr_open_step.reload.latest_run
    latest.update_columns(state: "failed", finished_at: Time.current)
    pr_open_step.update_columns(state: "failed", details: pr_open_step.details.merge(
      "failure_code" => "stack_base_validation_failed", "try_branch_expanded" => true
    ))
    RunDiagnostic.create!(run: latest, error_class: "Steps::PrOpen::StackBaseValidationFailed", error_message: message,
                          problem_code: "stack_base_validation_failed")
    workflow.update_columns(state: "failed")

    result = described_class.call(source: "spec", job_id: child.id)

    expect(result.issues.map(&:kind)).not_to include("stranded_stacked_publication")
  end
end
