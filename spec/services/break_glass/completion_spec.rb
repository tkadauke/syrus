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
      expect(handler.class.recovery_for(error.problem.code)).to have_attributes(with: :escalate, automatic: false)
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

  it "loads repeated subjects once and advances the revision for each reverse write" do
    change_pr(nil, 21)
    change_pr(21, 22)
    change_pr(22, 23)
    revision = job.reload.entity_revision
    replay = BreakGlass::Revert.new(repair)
    reads = []
    callback = ->(*, payload) { reads << payload[:sql] if payload[:name] == "Job Load" }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      expect(replay.call).to be_empty
    end
    expect(reads.length).to eq(1)
    expect(job.reload).to have_attributes(pr_number: nil, entity_revision: revision + 3)
  end

  it "restores the journaled lock projection after a later failure" do
    lock = stale_unit(job).work_unit_locks.active.sole
    expect(invoke("release_lock", lock_id: lock.id)).to have_key("effect_id")
    expect(lock.reload).not_to be_active
    repair.fail!
    expect(lock.reload).to be_active
    expect(lock.active_lock_key).to eq(lock.lock_key)
  end

  it "restores lifecycle fields after closing a Job and failing the repair" do
    job.update_columns(commits_behind_base: 7)
    before = job.reload.slice(:state, :finished_at, :commits_behind_base)
    expect(invoke("job_transition", job_id: job.id, event: "close")).to have_key("effect_id")
    expect(job.reload).to have_attributes(state: "closed", finished_at: be_present, commits_behind_base: nil)
    expect(BreakGlassEffect.sole.inverse.keys).to match_array(before.keys)
    repair.reload.fail!
    expect(repair.reload.problem_evidence).to include("reverted" => true)
    expect(job.reload.slice(*before.keys)).to eq(before)
  end

  it "restores lifecycle fields across close and reopen in reverse order" do
    job.update_columns(failure_count: 4, commits_behind_base: 2,
      runaway_protection_at: 1.hour.ago, reopened_at: 2.hours.ago)
    before = job.reload.slice(:state, :finished_at, :commits_behind_base, :failure_count, :reopened_at,
      :triaging_reason, :runaway_protection_at, :closure_reason)
    %w[close reopen].each do |event|
      expect(invoke("job_transition", job_id: job.id, event:)).to have_key("effect_id")
    end
    expect(job.reload).to have_attributes(state: "triaging", failure_count: 0, runaway_protection_at: nil)
    repair.reload.fail!
    expect(repair.reload.problem_evidence).to include("reverted" => true)
    expect(job.reload.slice(*before.keys)).to eq(before)
  end

  it "restores lifecycle fields after direct Step and Run transitions" do
    target = run_for(workflow_for(job))
    step = target.step
    step_before = step.reload.slice(:state, :started_at, :finished_at)
    run_before = target.reload.slice(:state, :started_at, :finished_at, :effective_at, :app_revision, :provider_credential_generation)
    expect(invoke("step_transition", step_id: step.id, event: "start")).to have_key("effect_id")
    expect(step.reload.started_at).to be_present
    %w[start cancel].each do |event|
      expect(invoke("run_transition", run_id: target.id, event:)).to have_key("effect_id")
    end
    expect(target.reload).to have_attributes(state: "cancelled", started_at: be_present, finished_at: be_present)
    repair.reload.fail!
    expect(repair.reload.problem_evidence).to include("reverted" => true)
    expect(target.reload.slice(*run_before.keys)).to eq(run_before)
    expect(step.reload.slice(*step_before.keys)).to eq(step_before)
  end

  it "undoes direct cancellation of a queued Run without retaining a finish time" do
    target = run_for(workflow_for(job))
    before = target.reload.slice(:state, :started_at, :finished_at, :effective_at)
    expect(invoke("run_transition", run_id: target.id, event: "cancel")).to have_key("effect_id")
    expect(target.reload.finished_at).to be_present
    repair.reload.fail!
    expect(repair.reload.problem_evidence).to include("reverted" => true)
    expect(target.reload.slice(*before.keys)).to eq(before)
  end

  it "restores lifecycle fields and inline failure evidence after a direct Step failure" do
    step = run_for(workflow_for(job)).step
    before = step.reload.slice(:state, :finished_at, :details)
    expect(invoke("step_transition", step_id: step.id, event: "fail")).to have_key("effect_id")
    expect(step.reload.failure_problem).to be_present
    repair.reload.fail!
    expect(repair.reload.problem_evidence).to include("reverted" => true)
    expect(step.reload.slice(*before.keys)).to eq(before)
  end

  def committed_call
    committed = false
    result = ApplicationRecord.transaction(requires_new: true) do
      ActiveRecord.after_all_transactions_commit { committed = true }
      yield
    end
    expect(committed).to be(true)
    result
  end

  def persisted_graph(rows)
    rows.map { |row| row.reload.attributes.except("updated_at", "entity_revision").deep_dup }
  end

  it "keeps provisional Job closure from retiring an owner before validation" do
    unit = stale_unit(job)
    unit.update!(state: "queued")
    rows = [ unit, unit.work_intent, unit.work_unit_locks.active.sole ]
    before = persisted_graph(rows)
    result = committed_call { invoke("job_transition", job_id: job.id, event: "close") }
    expect(result.fetch("after")).to include("state" => "closed")
    expect(persisted_graph(rows)).to eq(before)
    repair.reload.fail!
    expect(job.reload).to be_failed
    expect(persisted_graph(rows)).to eq(before)
  end

  %w[step_transition run_transition].each do |tool|
    it "keeps #{tool} failure local through commit and restores the queued graph" do
      unit = stale_unit(job)
      unit.update!(state: "queued")
      workflow = unit.workflow
      workflow.update_columns(state: "queued")
      target = run_for(workflow)
      sibling = run_for(workflow, "adversarial_review")
      rows = [ workflow, unit, unit.work_intent, unit.work_unit_locks.active.sole, target.step, target, sibling.step, sibling ]
      before = persisted_graph(rows)
      initial_state = job.reload.state
      args = tool == "step_transition" ? { step_id: target.step_id } : { run_id: target.id }
      result = committed_call { invoke(tool, **args, event: "fail") }
      expect(result.fetch("after")).to include("state" => "failed")
      expect(workflow.reload).to be_queued
      expect(job.reload.state).to eq(initial_state)
      repair.reload.fail!
      expect(repair.reload.problem_evidence).to include("reverted" => true)
      expect(persisted_graph(rows)).to eq(before)
      expect(job.reload.state).to eq(initial_state)
    end
  end

  it "suppresses propagation even when Rails retains dirty state until commit" do
    target = run_for(workflow_for(job))
    step = target.step
    expect(Steps::LifecyclePropagation).not_to receive(:failed!)
    expect(Runs::LifecyclePropagation).not_to receive(:failed!)
    committed_call do
      StateTransition.with_source("operator", user: operator, metadata: { break_glass_run: caller_run.id }) do
        step.fail!
        target.fail!
      end
      expect([ step, target ]).to all(be_saved_change_to_state)
    end
    expect([ step, target ]).to all(satisfy { |row| !row.break_glass_transition? })
  end

  it "allows ordinary propagation on the same record after a repair transaction rolls back" do
    step = run_for(workflow_for(job)).step
    ApplicationRecord.transaction(requires_new: true) do
      StateTransition.with_source("operator", user: operator, metadata: { break_glass_run: caller_run.id }) do
        step.fail!
        expect(step).to be_break_glass_transition
      end
      raise ActiveRecord::Rollback
    end
    expect(step.reload).not_to be_break_glass_transition
    expect(Steps::LifecyclePropagation).to receive(:failed!).with(step).once
    committed_call { step.fail! }
  end

  %w[retire_work_unit workflow_transition cancel_stale_work].each do |tool|
    it "refuses #{tool} before commit can cancel a different Job's active child" do
      parent = stale_unit(job)
      parent.update!(state: "queued")
      workflow = parent.workflow
      workflow.update_columns(state: "queued") unless tool == "retire_work_unit"
      child = stale_unit(other)
      child.update!(parent_work_unit: parent, state: "queued")
      child.workflow.update_columns(state: "queued")
      child_run = run_for(child.workflow)
      rows = [ parent, workflow, parent.work_intent, parent.work_unit_locks.active.sole,
        other, child, child.workflow, child.work_intent, child.work_unit_locks.active.sole, child_run.step, child_run ]
      before = persisted_graph(rows)
      args = tool == "retire_work_unit" ? { work_unit_id: parent.id } : { workflow_id: workflow.id }
      args[:event] = "cancel" if tool == "workflow_transition"
      result = committed_call { invoke(tool, **args) }
      expect(result.dig("error", "code")).to eq("ineligible")
      expect(BreakGlassEffect.count).to eq(0)
      expect(persisted_graph(rows)).to eq(before)
      repair.reload.fail!
      expect(persisted_graph(rows)).to eq(before)
    end
  end

  it "keeps a cancelled Workflow checkout available for rollback" do
    target = workflow_for(job)
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original
    expect(WorkflowWorkspace).not_to receive(:cleanup_for).with(target)
    expect(invoke("workflow_transition", workflow_id: target.id, event: "cancel")).to have_key("effect_id")
    expect(target.reload).to be_cancelled
    repair.reload.fail!
    expect(target.reload).to have_attributes(state: "queued", cleaned_up_at: nil, finished_at: nil)
    expect(repair.reload.problem_evidence).to include("reverted" => true)
  end

  it "restores approval backing on invalid repair after unapproval" do
    job.update_columns(state: "approved", approved_at: 1.hour.ago, approved_via: "operator",
      approved_by_user_id: operator.id, approval_evidence: { "reason" => "accepted" })
    before = job.reload.slice(:state, :approved_at, :approved_via, :approved_by_user_id, :approval_evidence, :approval_withdrawn_at)
    result = invoke("job_transition", job_id: job.id, event: "unapprove")
    expect(result.fetch("after")).to eq("state" => "implemented")
    expect(job.reload).to be_approval_withdrawn
    stale_unit(job)
    finish
    expect(repair.reload.problem_evidence).to include("reverted" => true)
    expect(job.reload.slice(*before.keys)).to eq(before)
    expect(job).to be_approval_recorded
  end

  it "restores blocked ownership after retiring a stale unit and failing the repair" do
    unit = stale_unit(job)
    unit.block!(reason: "manual_pause", user: operator, blocked_until: 1.hour.from_now, details: { "reason" => "inspect" })
    lock = unit.work_unit_locks.active.sole
    before = unit.reload.slice(:state, :active_dedup_key, :blocked_reason, :blocked_details, :blocked_at,
      :blocked_until, :blocked_by_user_id, :finished_at, :preemption_reason)
    expect(unit.active_dedup_key).to be_present
    result = invoke("retire_work_unit", work_unit_id: unit.id)
    expect(result.fetch("after").keys).to match_array(%w[state preemption_reason finished_at locks])
    expect(unit.reload).to have_attributes(state: "cancelled", blocked_reason: nil, active_dedup_key: nil)
    expect(lock.reload).not_to be_active
    repair.fail!
    expect(repair.reload.problem_evidence).to include("reverted" => true)
    expect(unit.reload.slice(*before.keys)).to eq(before)
    expect(lock.reload).to be_active
    expect(unit.work_intent.reload).to be_requested
  end

  it "refuses an irreversible Workflow failure and replays a safe cancellation across the queued graph" do
    unit = stale_unit(job)
    unit.update!(state: "queued")
    target = unit.workflow
    target.update_columns(state: "queued")
    child = run_for(target)
    intent = unit.work_intent
    lock = unit.work_unit_locks.active.sole
    expect(intent).to be_requested
    rows = [ target, unit, intent, lock, child.step, child ]
    before = persisted_graph(rows)
    expect(target.may_fail?).to be(true)
    %w[fail succeed block].each do |event|
      expect(invoke("workflow_transition", workflow_id: target.id, event:).dig("error", "code")).to eq("unknown_event")
    end
    expect(BreakGlassEffect.count).to eq(0)
    expect(persisted_graph(rows)).to eq(before)

    expect(invoke("workflow_transition", workflow_id: target.id, event: "cancel")).to have_key("effect_id")
    expect(unit.reload).to be_cancelled
    expect(child.reload).to be_cancelled
    expect(lock.reload).not_to be_active
    repair.reload.fail!
    expect(repair.reload.problem_evidence).to include("reverted" => true)
    expect(persisted_graph(rows)).to eq(before)
    expect(target.artifact("cancellation")).to be_nil
  end

  it "reverts a cancellation propagated to the parent Job" do
    job.update_columns(state: "running")
    target = workflow_for(job)
    expect(invoke("workflow_transition", workflow_id: target.id, event: "cancel")).to have_key("effect_id")
    expect(job.reload).to be_failed
    expect(BreakGlassEffect.sole.inverse.fetch("parent_state")).to eq("running")
    repair.reload.fail!
    expect(repair.reload.problem_evidence).to include("reverted" => true)
    expect(target.reload).to be_queued
    expect(job.reload).to have_attributes(state: "running", manual_paused: true)
  end

  it "refuses cancellation hooks outside the journal for both Workflow tools" do
    target = workflow_for(job, "pr_comment")
    expect(invoke("workflow_transition", workflow_id: target.id, event: "cancel").dig("error", "code")).to eq("ineligible")
    expect(invoke("cancel_stale_work", workflow_id: target.id).dig("error", "code")).to eq("ineligible")
    expect(target.reload).to be_queued
    expect(BreakGlassEffect.count).to eq(0)
  end

  it "leaves live processes untouched when cancellation cannot be undone" do
    target = workflow_for(job)
    child = run_for(target)
    process = SpawnedProcess.create!(run: child, workflow: target, kind: "grader", command: "bin/rspec-ci",
      hostname: "worker-1", started_at: 1.minute.ago)
    expect(invoke("workflow_transition", workflow_id: target.id, event: "cancel").dig("error", "code")).to eq("ineligible")
    expect(process.reload.kill_requested_at).to be_nil
    expect(target.reload).to be_queued
    expect(BreakGlassEffect.count).to eq(0)
  end

  it "does not send cancellation notifications for pending feedback" do
    target = workflow_for(job)
    feedback = job.job_chat_feedbacks.create!(feedback: "Keep this change.", status: "pending", workflow: target)
    expect(invoke("cancel_stale_work", workflow_id: target.id).dig("error", "code")).to eq("ineligible")
    expect(feedback.reload.cancellation_notified_at).to be_nil
    expect(target.reload).to be_queued
    expect(BreakGlassEffect.count).to eq(0)
  end

  it "restores a cancelled tree together with its intent, owner, locks and timestamps" do
    unit = stale_unit(job)
    unit.update!(state: "queued")
    dedup_key = unit.active_dedup_key
    target = unit.workflow
    target.update_columns(state: "queued")
    child = run_for(target)
    lock = unit.work_unit_locks.active.sole
    expect(invoke("cancel_stale_work", workflow_id: target.id)).to have_key("effect_id")
    expect(unit.reload).to be_cancelled
    expect(lock.reload).not_to be_active
    expect(unit.work_intent.reload).to be_cancelled
    expect(child.reload).to be_cancelled
    repair.fail!
    expect(repair.reload.problem_evidence).to include("reverted" => true)
    expect(unit.reload).to have_attributes(state: "queued", active_dedup_key: dedup_key, finished_at: nil, preemption_reason: nil)
    expect(unit.work_intent.reload).to have_attributes(state: "requested", cancelled_at: nil)
    expect(lock.reload).to be_active
    expect(target.reload.artifact("cancellation")).to be_nil
    [ target, child.step, child ].each { |row| expect(row.reload).to have_attributes(state: "queued", finished_at: nil) }
    expect(child.step.cancellation_reason).to be_nil
  end

  it "keeps retryable queued tails but detects an already failed publication" do
    failed = workflow_for(job, "initial", "failed")
    publication = run_for(failed, "pr_open")
    publication.update_columns(state: "failed")
    publication.step.update_columns(kind: "implement")
    expect(BreakGlass::Validator.new(job).violations).not_to include(:terminal_cleanup)
    publication.step.update_columns(kind: "pr_open")
    expect(BreakGlass::Validator.new(job).violations).to include(:terminal_cleanup, :diagnose_reconcile)
  end

  it "detects a live Run on a terminal Step even when the Workflow is running" do
    caller_run.step.update_columns(state: "succeeded")
    expect(BreakGlass::Validator.new(job).violations).to include(:diagnose_reconcile)
  end

  it "checks historical terminal descendants with a bounded number of queries" do
    8.times { workflow_for(job, "initial", "succeeded") }
    queries = []
    collect = ->(*args) { queries << args.last[:sql] if args.last[:sql].match?(/SELECT .*FROM ["`]?steps["`]?/i) }
    ActiveSupport::Notifications.subscribed(collect, "sql.active_record") do
      expect(BreakGlass::Validator.new(job).violations).to be_empty
    end
    expect(queries.size).to be < 8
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

  it "replays publication pushes through the same conditional inverse as broker pushes" do
    inverse = { "restore_refs" => { "refs/heads/topic" => { "sha" => "1" * 40, "expected" => "2" * 40 } } }
    BreakGlassEffect.create!(run: caller_run, operator:, subject: job.repository, tool: "git_push",
      before_value: {}, after_value: {}, inverse:)
    github = instance_double(BreakGlass::GithubInverse)
    allow(BreakGlass::GithubInverse).to receive(:new).and_return(github)
    expect(github).to receive(:call).with(inverse)
    repair.fail!
    expect(repair.reload.problem_evidence).to include("reverted" => true)
  end

  it "holds the Job and reports incomplete replay when a maintainer edited a PR" do
    change_pr(nil, 54)
    path = "/repos/#{job.repository.slug}/pulls/54"
    effect = BreakGlassEffect.create!(run: caller_run, operator:, subject: job.repository, tool: "github",
      before_value: { title: "original" }, after_value: { fields: { title: "repair" } },
      inverse: { method: "PATCH", path:, body: { title: "original" }, expected: { title: "repair" } })
    client = instance_double(Octokit::Client)
    allow_any_instance_of(BreakGlass::GithubInverse).to receive(:client).and_return(client)
    expect(client).to receive(:get).with(path).and_return({ title: "maintainer" })
    expect(client).not_to receive(:patch)

    repair.fail!
    expect(job.reload).to have_attributes(pr_number: nil, manual_paused: true)
    expect(repair.reload.problem_evidence).to include("reverted" => false,
      "inverse_errors" => [ { "effect_id" => effect.id, "error" => "BreakGlass::GithubInverse::ResourceChanged" } ])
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
  it "checks approval before offering or reserving an unclassified repair" do
    job = Factories.job_record(state: "implemented", auto_merge_enabled: true)
    checks = described_class.new(job)
    expect(checks.approve).to be_available
    expect(checks.break_glass.reason_code).to eq("earlier_repair_available")
    expect {
      ManualAgenticRun::Enqueuer.call(user: Factories.user(admin: true), job:, base: "fresh_checkout",
        instructions: "Inspect.", reason: "Repair.", push: false, github_access: true, expected_outcomes: { state: "open" })
    }.to raise_error(PendingActions::PreconditionMoot)
  end

  it "ignores a superseded failure when offering and confirming a repair" do
    job = Factories.job_record(state: "implemented", auto_merge_enabled: true)
    prior = Workflow.create!(job:, trigger_kind: "initial", state: "failed", problem_code: "base_moved")
    checks = described_class.new(job)
    expect(checks.break_glass).to be_available
    Workflow.create!(job:, trigger_kind: "retry", state: "succeeded")
    expect(checks.approve).to be_available
    expect(checks.break_glass.reason_code).to eq("earlier_repair_available")
    expect(described_class.new(job, workflow: prior).break_glass).to be_disabled
    expect {
      ManualAgenticRun::Enqueuer.call(user: Factories.user(admin: true), job:, base: "fresh_checkout",
        instructions: "Inspect.", reason: "Repair.", push: false, github_access: true, expected_outcomes: { state: "open" })
    }.to raise_error(PendingActions::PreconditionMoot) { |error| expect(error.reason_code).to eq("earlier_repair_available") }
    expect(job.workflows.where(trigger_kind: "break_glass_repair")).to be_empty
  end

  it "checks ordinary retries when the failed workflow has no typed problem" do
    job = Factories.job_record(state: "failed")
    Workflow.create!(job:, trigger_kind: "initial", state: "failed", agent_provider: "claude")
    checks = described_class.new(job)
    expect(checks.new_attempt).to be_available
    expect(checks.break_glass.reason_code).to eq("earlier_repair_available")
  end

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
