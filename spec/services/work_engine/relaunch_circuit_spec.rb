require "rails_helper"

RSpec.describe WorkEngine::RelaunchCircuit do
  let_it_be(:job) { Factories.job_record(agent_provider: "claude", state: "failed") }

  def fail_run(kind, step_kind, code, provider: "claude", job: self.job)
    workflow = Workflow.create!(job:, trigger_kind: kind, state: "failed", agent_provider: provider)
    step = Step.create!(workflow:, kind: step_kind, state: "failed", position: 1)
    run = Run.create!(job:, step:, trigger_kind: kind, state: "failed", agent_provider: provider)
    run.create_run_failure_classification!(classification: code, retryable: true, provenance: "structured", classified_at: Time.current,
      reason: "request #{run.id} failed")
    run
  end

  def plan_for(run)
    WorkEngine::Reconciler.call(source: "spec", run_id: run.id).repair_plans.find do |plan|
      plan.issue_kind == "retryable_run_failure"
    end
  end

  it "stops auto-merge after the quota rung even when provider and failure details change" do
    first = fail_run("auto_merge", "auto_merge", "provider_usage_limit")
    expect(described_class.new(first.workflow, "provider_usage_limit")).not_to be_open
    last = fail_run("auto_merge", "auto_merge", "provider_usage_limit", provider: "codex")
    expect(described_class.open?(job, definition: "auto_merge")).to be(true)
    expect(described_class.new(last.workflow, "provider_auth_expired")).not_to be_open
    processor = LandingQueueProcessor.new
    allow(processor).to receive(:landing_approval_satisfied?).and_return(true)
    expect(processor.send(:blockage_for, job)[:blocked_reason]).to eq(key: "landing_repair_exhausted")
  end

  it "batches landing histories once for the queue listing" do
    jobs = Array.new(3) { Factories.job_record(agent_provider: "claude", state: "failed") }
    jobs.each do |target|
      2.times { fail_run("auto_merge", "auto_merge", "provider_usage_limit", job: target) }
    end
    definition = "auto_merge"
    queries = lambda do |ids|
      sql = []
      capture = ->(*args) { sql << args.last[:sql] unless args.last[:name] == "SCHEMA" }
      ActiveRecord::Base.uncached do
        ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
          expect(described_class.open_job_ids(ids, definition:)).to eq(ids.to_set)
        end
      end
      sql.size
    end
    # Warm the work-definition registry before comparing database reads.
    described_class.open_job_ids([ jobs.first.id ], definition:)
    expect(queries.call(jobs.map(&:id))).to be <= queries.call([ jobs.first.id ])
    jobs.each { |target| target.update_columns(state: "approved") }
    processor = LandingQueueProcessor.new
    allow(processor).to receive(:landing_approval_satisfied?).and_return(true)
    expect(described_class).to receive(:open_job_ids).once.and_call_original
    entries = processor.entries(Job.where(id: jobs))
    expect(entries.map(&:job_id)).to match_array(jobs.map(&:id))
    expect(entries.map(&:blocked_reason)).to all(eq(key: "landing_repair_exhausted"))
  end

  it "batches stack membership and circuit reads through the landing listing for dirty and behind PRs" do
    jobs = Array.new(4) do |i|
      target = Factories.job_record(state: "failed", branch_name: "topic", pr_number: 12)
      kind = i.even? ? "rebase" : "stack_rebase"
      if i.odd?
        Factories.job_record(repository: target.repository, issue_number: 43, parent_job: target,
          branch_name: "child", pr_number: 13, state: "implemented")
      end
      2.times { fail_run(kind, "force_push", "handoff_fix_missing", job: target) }
      target.update_columns(state: "approved", approved_at: Time.current, approved_via: "operator",
        auto_merge_enabled: true, github_mergeable_state: i.even? ? "dirty" : "behind")
      target
    end
    processor = LandingQueueProcessor.new
    reads = lambda do |targets|
      sql = []
      capture = ->(*args) { sql << args.last[:sql] unless args.last[:name] == "SCHEMA" }
      ActiveRecord::Base.uncached do
        ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
          entries = processor.entries(Job.where(id: targets))
          expect(entries.map(&:job_id)).to match_array(targets.map(&:id))
          expect(entries.map(&:blocked_reason)).to all(eq(key: "rebase_cap_reached"))
        end
      end
      # Other queue gates perform independent checks. Count the stack edge
      # reads and the per-definition terminal history lookups specifically.
      [ sql.grep(/WHERE .*["`]jobs["`]\.["`]parent_job_id["`] (?:=|IN)/i).size,
        sql.grep(/COALESCE\(work_units.kind, workflows.trigger_kind\)/i).size ]
    end
    baseline = reads.call(jobs.first(2))
    expect(baseline).to all(be_positive)
    expect(reads.call(jobs)).to eq(baseline)

    Workflow.create!(job: jobs.first, trigger_kind: "rebase", state: "succeeded")
    expect(processor.send(:blockage_for, jobs.first.reload, consume_override: true)[:blocked_reason]).to be_nil
  end

  it "rechecks the circuit at dispatch and starts a new history after success" do
    2.times { fail_run("auto_merge", "auto_merge", "provider_usage_limit") }
    definition = "auto_merge"
    expect(described_class.open_job_ids([ job.id ], definition:)).to include(job.id)
    Workflow.create!(job:, trigger_kind: "auto_merge", state: "succeeded")
    fail_run("auto_merge", "auto_merge", "provider_usage_limit")
    expect(described_class.open?(job, definition:)).to be(false)
  end

  it "allows solo landing after a bundle exhausts its own circuit" do
    2.times do
      run = fail_run("merge_train", "landing_fix", "required_commit_unavailable")
      attach_work_unit(run.workflow, kind: "job_bundle").work_unit_locks.active.each(&:release!)
    end
    job.update_columns(state: "approved", approved_at: Time.current, approved_via: "operator",
      auto_merge_enabled: true, pr_number: 12, github_mergeable_state: "clean", mergeability_checked_at: Time.current)
    processor = LandingQueueProcessor.new
    allow(StepDispatcher).to receive(:start_workflow)
    expect(processor.entries(Job.where(id: job.id)).sole).to be_eligible
    expect(processor.send(:land, job).work_unit.kind).to eq("auto_merge")
  end

  it "keeps solo landing exhausted after another definition succeeds" do
    2.times { fail_run("auto_merge", "auto_merge", "provider_usage_limit") }
    Workflow.create!(job:, trigger_kind: "merge_train", state: "succeeded")
    job.update_columns(state: "approved")
    processor = LandingQueueProcessor.new
    allow(processor).to receive(:landing_approval_satisfied?).and_return(true)
    expect(processor.entries(Job.where(id: job.id)).sole.blocked_reason).to eq(key: "landing_repair_exhausted")
    expect(processor.send(:blockage_for, job, consume_override: true)[:blocked_reason]).to eq(key: "landing_repair_exhausted")
  end

  it "selects the external PR circuit alongside ordinary auto-merge in one listing" do
    external = Job.create!(user: job.user, owner_user: job.user, repository: job.repository,
      kind: "external_pr", external_pr_number: 7, state: "implemented")
    external.approve!(via: "operator")
    job.update_columns(state: "approved", approved_at: Time.current, approved_via: "operator")
    [ [ job, "auto_merge" ], [ external, "external_pr_merge" ] ].each do |target, kind|
      2.times { Workflow.create!(job: target, trigger_kind: kind, state: "failed", problem_code: "provider_usage_limit") }
    end

    entries = LandingQueueProcessor.entries(Job.where(id: [ job.id, external.id ]))
    expect(entries.map(&:job_id)).to match_array([ job.id, external.id ])
    expect(entries.map(&:blocked_reason)).to all(eq(key: "landing_repair_exhausted"))
  end

  it "uses the selected rebase definition even after an unrelated success" do
    2.times { fail_run("rebase", "force_push", "handoff_fix_missing") }
    Workflow.create!(job:, trigger_kind: "base_refresh_retry", state: "succeeded")
    guards = %i[cap_reached? permanently_blocked? cooling_down?]
    expect(guards.map { |guard| RebaseAttemptGuard.public_send(guard, job) }).to all(be(true))

    fail_run("rebase", "force_push", "handoff_fix_missing")
    parent = Factories.job_record(repository: job.repository, user: job.user, issue_number: 43, branch_name: "parent", state: "implemented")
    job.update_columns(parent_job_id: parent.id)
    expect(RebaseWorkflowSelector.stack_rebase?(job.reload)).to be(true)
    expect(guards.map { |guard| RebaseAttemptGuard.public_send(guard, job) }).to all(be(false))
    2.times { fail_run("stack_rebase", "force_push", "handoff_fix_missing") }
    Workflow.create!(job:, trigger_kind: "rebase", state: "succeeded")
    expect(guards.map { |guard| RebaseAttemptGuard.public_send(guard, job) }).to all(be(true))
  end

  it "advances past an unavailable resume after a refused whole-workflow fallback" do
    run = fail_run("initial", "implement", "provider_transient")
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(run.workflow)).and_return(false)
    plan = plan_for(run)
    expect(plan.action).to eq("retry_workflow")
    expect(plan.preconditions).to include("rung_index" => 1)
    policy = WorkEngine::RepairExecutor::Policies::RetryWorkflow.new(plan:, now: Time.current)
    expect(policy.execute.status).to eq("applied")
    attempt = run.workflow.auto_retry_attempts.sole
    expect(attempt.retry_kind).to eq("retry_workflow")
    attempt.skip!("refused", reason_code: "repair_unavailable")
    expect(described_class.new(run.workflow, "provider_transient").used).to eq(2)
    expect(plan_for(run).preconditions.fetch("rung_index")).to be >= 2
    expect { policy.execute }.not_to change(AutoRetryAttempt, :count)
  end

  it "stops automatic rebases after a failed handoff recovery without charging another definition" do
    fail_run("auto_merge", "force_push", "handoff_fix_missing")
    first = fail_run("rebase", "force_push", "handoff_fix_missing")
    expect(described_class.new(first.workflow, "handoff_fix_missing")).not_to be_open
    fail_run("rebase", "force_push", "handoff_fix_missing")
    expect(RebaseAttemptGuard.cap_reached?(job)).to be(true)
    Workflow.create!(job:, trigger_kind: "rebase", state: "succeeded")
    expect(described_class.open?(job, definition: "rebase")).to be(false)
  end

  it "shares a landing fix's preserved relaunch with the next queue and reconciler decision" do
    run = fail_run("merge_train", "landing_fix", "required_commit_unavailable")
    attempt = AutoRetryAttempt.create!(job:, workflow: run.workflow, run:, agent_provider: "claude",
      failure_classification: "required_commit_unavailable", retry_kind: "preserved_merge_train",
      attempt_number: 1, scheduled_at: Time.current, performed_at: Time.current)
    expect(described_class.open?(job, definition: "merge_train")).to be(true)
    replacement = fail_run("merge_train", "landing_fix", attempt.failure_classification, provider: "codex")
    expect(described_class.new(replacement.workflow, attempt.failure_classification).used).to eq(1)
    expect(plan_for(replacement).preconditions).to include("operator_rung" => "rebuild_train")
  end

  it "does not replay a fresh session when the resume rung was unavailable" do
    run = fail_run("initial", "implement", "provider_transient")
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(run.workflow)).and_return(true)
    plan = plan_for(run)
    expect(plan.preconditions).to include("operation" => "retry_step", "rung_index" => 1)
    AutoRetryAttempt.create!(job:, workflow: run.workflow, run:, agent_provider: "claude",
      failure_classification: "provider_transient", retry_kind: "fresh_session",
      attempt_number: 1, scheduled_at: Time.current, skipped_reason: "rejected")
    expect(described_class.new(run.workflow, "provider_transient").used).to eq(2)
    expect(plan_for(run).preconditions["rung_index"]).to be >= 2
  end

  it "selects a routed alternate once and then requires an operator to recheck credentials" do
    run = fail_run("initial", "implement", "provider_auth_expired")
    run.run_failure_classification.update!(retryable: false)
    candidate = ProviderRouting::Resolver::Candidate.new(provider: "codex", model: nil, effort_level: nil)
    allow(ProviderRouting::Resolver).to receive(:call).and_return([ candidate ])
    allow(App::ProviderAvailability).to receive(:for_user).and_return({ open: false })
    result = WorkEngine::Reconciler.call(source: "spec", run_id: run.id, execute_repairs: true)
    expect(result.repair_plans.map(&:action)).to include("switch_provider")
    attempt = run.workflow.auto_retry_attempts.sole
    expect(attempt).to have_attributes(agent_provider: "codex", retry_kind: "switch_provider")
    attempt.skip!("alternate unavailable", reason_code: "repair_unavailable")
    again = WorkEngine::Reconciler.call(source: "spec", run_id: run.id, execute_repairs: true)
    expect(again.repair_plans.map(&:preconditions)).to include(hash_including("operator_rung" => "recheck_external"))
    expect(run.workflow.auto_retry_attempts.count).to eq(1)
  end

  it "charges a refused train rebuild once per variant and stops at member ejection" do
    run = fail_run("merge_train", "merge_train_build", "merge_train_rebuild_required")
    run.run_failure_classification.update!(retryable: false)
    # The train is gone by execution time, so no replacement Workflow starts.
    2.times do |index|
      result = WorkEngine::Reconciler.call(source: "spec", run_id: run.id, execute_repairs: true)
      expect(result.repair_plans.map(&:preconditions)).to include(hash_including("operation" => "rebuild_train", "rung_index" => index))
      attempt = run.workflow.auto_retry_attempts.pending.sole
      expect(attempt.retry_kind).to eq("rebuild_train")
      AutoRetryJob.perform_now(attempt.id)
      expect(attempt.reload.skipped_reason).to be_present
    end
    result = WorkEngine::Reconciler.call(source: "spec", run_id: run.id, execute_repairs: true)
    expect(result.repair_plans.map(&:preconditions)).to include(hash_including("operator_rung" => "eject_member"))
    expect(job.auto_retry_attempts.count).to eq(2)
  end

  it "pre-checks a recovered step before recording an attempt" do
    run = fail_run("initial", "implement", "timeout")
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(run.workflow)).and_return(true)
    plan = plan_for(run)
    expect(plan.auto_executable).to be(true)
    run.step.update_columns(state: "succeeded")
    expect do
      2.times { WorkEngine::RepairExecutor::Policies::Base.for(plan.action).new(plan:, now: Time.current).execute }
    end.not_to change(AutoRetryAttempt, :count)
  end

  it "waits on the grader rung until it can dispatch the grader executor" do
    run = fail_run("initial", "grader_collect", "grader_infra")
    availability = instance_double(Repairs::Availability)
    allow(Repairs::Availability).to receive(:new).and_return(availability)
    blocked = Repairs::Availability::Entry.new("rerun_graders", "disabled", "active_work_lock", "Busy")
    allow(availability).to receive(:rerun_graders).and_return(blocked)

    waiting = plan_for(run)
    expect(waiting.action).to eq("wait_for_repair")
    expect(waiting.preconditions).to include("operation" => "rerun_graders", "rung_index" => 0)
    expect(waiting.preconditions).not_to have_key("operator_rung")

    allow(availability).to receive(:rerun_graders).and_return(blocked.with(status: "available", reason_code: nil, message: nil))
    expect(plan_for(run)).to have_attributes(action: "rerun_graders", auto_executable: true)
  end

  it "surfaces the operator only after automatic repair and skips repeated scheduling" do
    run = fail_run("initial", "implement", "timeout")
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(run.workflow)).and_return(true)
    plan = plan_for(run)
    expect(plan.auto_executable).to be(true)
    expect(plan.preconditions).not_to have_key("operator_rung")
    execute = -> { WorkEngine::RepairExecutor::Policies::Base.for(plan.action).new(plan:, now: Time.current).execute }
    expect(execute.call).to have_attributes(status: "applied")
    expect { execute.call }.not_to change(AutoRetryAttempt, :count)
    job.auto_retry_attempts.last.skip!("source refused", reason_code: "source_unavailable")
    availability = instance_double(Repairs::Availability)
    allow(Repairs::Availability).to receive(:new).and_return(availability)
    entry = Repairs::Availability::Entry.new("retry_from_source", "available", nil, nil)
    allow(availability).to receive(:retry_from_source).and_return(entry)
    second = plan_for(run)
    expect(second.action).to eq("retry_from_source")
    expect(second.preconditions).to include("operation" => "retry_from_source", "rung_index" => 1)
    expect(second.preconditions).not_to have_key("operator_rung")
    expect { WorkEngine::RepairExecutor::Policies::RetryFromSource.new(plan: second, now: Time.current).execute }
      .to change(AutoRetryAttempt, :count).by(1)
    job.auto_retry_attempts.last.skip!("source refused", reason_code: "source_unavailable")
    expect(plan_for(run).preconditions).to include("operator_rung" => "new_attempt")
    expect { execute.call }.not_to change(AutoRetryAttempt, :count)
  end
end
