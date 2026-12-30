require "rails_helper"

RSpec.describe BreakGlass::Completion do
  include_context "break-glass state tools"

  def change_pr(old, number)
    expect(invoke("set_column", job_id: job.id, column: "pr_number", old_value: old, new_value: number)).to have_key("effect_id")
  end

  def finish
    caller_run.update_columns(state: "succeeded")
    caller_run.step.update_columns(state: "succeeded")
    repair.reload.succeed!
  end

  it "rejects invalid state before the agent can hand changes to publication" do
    stale_unit(job)
    handler = Steps::ManualAgenticRun.new(caller_run)
    allow(handler).to receive(:workspace).and_return(double(setup: true))
    allow(handler).to receive(:persist_prompt_if_needed)
    allow(handler).to receive(:head_sha).and_return("a" * 40)
    allow(handler).to receive(:run_agent)
    expect(handler).not_to receive(:commit_agent_changes)
    expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
      expect(error.problem.code).to eq("break_glass_invalid_state")
      expect(error.evidence.fetch(:violations)).to include(:diagnose_reconcile)
    end
  end

  it "fails closed when the validator cannot inspect the repaired graph" do
    change_pr(nil, 54)
    allow(BreakGlass::Validator).to receive(:new).and_raise(ActiveRecord::RecordNotFound)
    finish
    expect(job.reload).to have_attributes(pr_number: nil, manual_paused: true)
    expect(repair.reload.problem_evidence).to include("violations" => [ "validation_failed" ],
      "validator_error" => "ActiveRecord::RecordNotFound")
  end

  it "restores the journaled lock projection after a later failure" do
    lock = stale_unit(job).work_unit_locks.active.sole
    expect(invoke("release_lock", lock_id: lock.id)).to have_key("effect_id")
    expect(lock.reload).not_to be_active
    repair.fail!
    expect(lock.reload).to be_active
    expect(lock.active_lock_key).to eq(lock.lock_key)
  end

  it "keeps a valid repair and requests one scoped sweep after releasing ownership" do
    change_pr(nil, 54)
    allow(WorkEngine::Reconciler).to receive(:request)
    finish
    expect(job.reload).to have_attributes(pr_number: 54, manual_paused: false)
    expect(repair.reload.work_unit).to be_succeeded
    expect(WorkEngine::Reconciler).to have_received(:request).with(source: "break_glass", job:).once
  end

  it "restores multiple writes in reverse order, compensates GitHub and holds only the repaired Job" do
    change_pr(nil, 54)
    change_pr(54, 55)
    stale_unit(job)
    inverse = { "method" => "DELETE", "path" => "/repos/#{job.repository.slug}/issues/comments/12" }
    BreakGlassEffect.create!(run: caller_run, operator:, subject: job.repository, tool: "github",
      before_value: {}, after_value: { comment_id: 12 }, inverse:)
    github = instance_double(BreakGlass::GithubInverse)
    allow(BreakGlass::GithubInverse).to receive(:new).and_return(github)
    expect(github).to receive(:call).with(inverse).once
    finish
    expect(job.reload).to have_attributes(pr_number: nil, manual_paused: true,
      needs_attention_reason: "break_glass_invalid_state", manual_paused_by_user: operator)
    expect(repair.reload.problem.code).to eq("break_glass_invalid_state")
    expect(repair.problem_evidence).to include("violations" => [ "diagnose_reconcile" ], "reverted" => true)
    expect(other.reload).not_to be_manual_paused
  end

  it "holds a failed repair even if a GitHub inverse fails and still restores database effects" do
    change_pr(nil, 54)
    effect = BreakGlassEffect.create!(run: caller_run, operator:, subject: job.repository, tool: "github",
      before_value: {}, after_value: {}, inverse: { "restore_refs" => {} })
    allow_any_instance_of(BreakGlass::GithubInverse).to receive(:call).and_raise(BreakGlass::GithubInverse::RefChanged)
    expect(WorkEngine::Reconciler).not_to receive(:request).with(source: "Workflow", job:, workflow: repair)
    repair.fail!
    expect(job.reload).to have_attributes(pr_number: nil, manual_paused: true)
    expect(repair.reload.may_reopen?).to be(false)
    expect(repair.problem_evidence).to include("reverted" => false,
      "inverse_errors" => [ { "effect_id" => effect.id, "error" => "BreakGlass::GithubInverse::RefChanged" } ])
  end

  it "detects missing runtime locks, stale descendants, illegal pairs, review violations and closed Job work" do
    repair.work_unit.work_unit_locks.active.update_all(released_at: Time.current, active_lock_key: nil)
    run_for(workflow_for(job, "initial", "succeeded"))
    job.update_columns(state: "triaging")
    allow(Workflows::ImmutableReviewHeadBarrier).to receive(:satisfied_for?).and_return(false)
    expect(BreakGlass::Validator.new(job).violations).to include(:running_holds_locks, :terminal_cleanup,
      :legal_job_workflow_pairs, :review_head_barrier, :diagnose_reconcile)
    job.update_columns(state: "closed")
    expect(BreakGlass::Validator.new(job).violations).to include(:terminal_job_active_work)
  end
end

RSpec.describe Repairs::Availability, "break-glass admission" do
  it "refuses a stale confirmation under the reservation lock" do
    job = Factories.job_record(state: "failed")
    checks = described_class.new(job)
    allow(described_class).to receive(:new).with(job).and_return(checks)
    entry = described_class::Entry.new(operation: "break_glass", status: "available", reason_code: nil, message: "ready")
    allow(checks).to receive(:break_glass).and_return(entry, entry.with(status: "disabled", reason_code: "earlier_repair_available"))
    expect {
      ManualAgenticRun::Enqueuer.call(user: Factories.user(admin: true), job:, base: "fresh_checkout",
        instructions: "Inspect.", reason: "Repair.", push: false, github_access: true, expected_outcomes: { state: "open" })
    }.to raise_error(PendingActions::PreconditionMoot) do |error|
      expect(error.reason_code).to eq("earlier_repair_available")
    end
    expect(job.workflows.where(trigger_kind: "break_glass_repair")).to be_empty
  end

  it "withdraws the offer while an earlier rung is available and honors the persisted cursor" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job:, state: "failed", trigger_kind: "initial", problem_code: "timeout", agent_provider: "claude")
    checks = described_class.new(job)
    allow(checks).to receive(:new_attempt).and_return(double(available?: true))
    expect(checks.break_glass.reason_code).to eq("earlier_repair_available")
    RepairLadderCursor.create!(job:, agent_provider: "claude", problem_code: "timeout", rung_index: 3)
    expect(checks.break_glass).to have_attributes(status: "available", reason_code: "terminal_rung")
    workflow.update_columns(trigger_kind: "break_glass_repair")
    expect(described_class.new(job).retry_step.reason_code).to eq("fresh_confirmation_required")
  end
end
