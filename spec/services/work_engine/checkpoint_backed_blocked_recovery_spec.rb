require "rails_helper"

RSpec.describe "checkpoint-backed blocked Workflow recovery" do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let(:job) do
    Factories.job_with_run(user:, repository:, state: "failed", branch_name: nil,
      workflow_attrs: { state: "blocked", started_at: 10.minutes.ago, finished_at: 5.minutes.ago },
      step_attrs: { state: "succeeded" },
      run_attrs: { state: "succeeded", agent_provider: "claude", base_sha: "old-base" })
  end
  let(:workflow) { job.latest_workflow }
  let(:step) { workflow.first_step }
  let(:run) { step.runs.sole }
  let(:revision) { stub_repository_content(repository, ref: RunCheckpoint.remote_ref_for(run), files: {}) }

  before do
    stub_repository_content(repository, files: {})
    run.update!(head_sha: revision.id)
    RunCheckpoint.create!(run: run, workflow: workflow, step: step, job: job, repository: repository, user: user,
      step_kind: "implement", commit_sha: revision.id, base_sha: "old-base",
      remote_ref: RunCheckpoint.remote_ref_for(run), status: "published", published_at: Time.current)
    grader = Step.create!(workflow: workflow, kind: "grader", position: 1, state: "failed")
    failed_run = grader.runs.create!(job: job, user: user, trigger_kind: "initial", state: "failed")
    RunFailureClassification.create!(run: failed_run, classification: "worker_died",
      retryable: true, confidence: 1.0, reason: "worker disappeared", classified_at: Time.current)
  end

  it "classifies and automatically restores the checkpoint through normal admission" do
    result = WorkEngine::Reconciler.call(source: "spec", job_id: job.id, execute_repairs: true)

    issue = result.issues.find { |candidate| candidate.kind == "checkpoint_backed_blocked_workflow" }
    execution = result.repair_executions.find { |candidate| candidate.action == "refresh_base_from_blocked_checkpoint" }
    replacement = job.workflows.find_by(trigger_kind: "base_refresh_retry")

    expect(issue).to have_attributes(safe_to_auto_repair: true)
    expect(execution).to have_attributes(status: "applied")
    expect(replacement).to be_present
    expect(replacement.artifacts).to include("checkpoint_sha" => revision.id)
    expect(workflow.reload).to be_blocked
  end

  it "converges across repeated reconciler passes without another replacement" do
    2.times { WorkEngine::Reconciler.call(source: "spec", job_id: job.id, execute_repairs: true) }

    expect(job.workflows.where(trigger_kind: "base_refresh_retry").count).to eq(1)
    expect(WorkUnit.where(workflow_id: job.workflows.where(trigger_kind: "base_refresh_retry")).count).to eq(1)
  end
end
