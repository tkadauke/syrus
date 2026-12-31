require "rails_helper"

RSpec.describe "Break-glass worker and budget conformance" do
  let(:workflow) { Workflow.create!(job: Factories.job, trigger_kind: "break_glass_repair", agent_provider: "codex") }
  let(:step) { Step.create!(workflow: workflow, kind: "break_glass_repair", position: 0) }

  def resolver_for(toolchain, healthy: true)
    resolver = RunQueueResolver.new(workflow: workflow, step: step)
    # Model the live heartbeat at the Solid Queue boundary, including a
    # worker that consumes the queue but lacks the required class.
    allow(resolver).to receive(:live_worker_payloads).and_return([ {
      hostname: "candidate", queues: [ "runs_gh_broker" ],
      capabilities: { "os" => [ "linux" ], "toolchain" => toolchain },
      capability_diagnostics: { WorkerEnvironmentSmoke::DIAGNOSTIC_KEY => { "failed" => healthy ? [] : [ "gh" ] } }
    } ])
    resolver
  end

  let(:prepare) { Step.create!(workflow: workflow, kind: "prepare", position: 1) }
  let(:grader) do
    Step.create!(workflow: workflow, kind: "grader", position: 2,
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "name" => "mac", "required_capabilities" => { "os" => [ "macos" ], "arch" => [ "arm64" ] } })
  end

  it "routes the workspace and retries to Linux brokers while independent graders use their own Mac queue" do
    allow(Feature).to receive(:distributed_workflow_dag_enabled?).and_return(true)
    rows = FormalConformance.cases("break_glass")
    expect(rows.size).to eq(64)
    rows.uniq { |row| row.values_at("distributed", "repair", "workflow", "broker", "healthy") }.each do |row|
      workflow.trigger_kind = row.fetch("workflow") ? "break_glass_repair" : "retry"
      candidate = row.fetch("repair") ? step : prepare
      candidate = grader if row.fetch("distributed")
      resolver = RunQueueResolver.new(workflow: workflow, step: candidate)
      check = row.fetch("repair") ? "gh" : "git"
      diagnostics = { WorkerEnvironmentSmoke::DIAGNOSTIC_KEY => { "failed" => row.fetch("healthy") ? [] : [ check ] } }
      # Stub the live Solid Queue heartbeat boundary in the single-database test environment.
      allow(resolver).to receive(:live_worker_payloads).and_return([
        { hostname: "linux", queues: [ "runs_gh_broker" ], capability_diagnostics: diagnostics,
          capabilities: { "os" => [ "linux" ], "toolchain" => row.fetch("broker") ? [ "gh_broker" ] : [] } },
        { hostname: "mac", queues: [ "runs-macos-arm64" ], capability_diagnostics: diagnostics,
          capabilities: { "os" => [ "macos" ], "arch" => [ "arm64" ] } }
      ])
      decision = resolver.resolve
      expect(decision.queue_name).to eq(row.fetch("needsBroker") ? "runs_gh_broker" : "runs-macos-arm64")
      expect(Array(decision.requirements["toolchain"]).include?("gh_broker")).to eq(row.fetch("needsBroker"))
      expect(decision.blocked?).to eq(!row.fetch("eligible")), row.inspect
    end
  end

  it "matches stop polls and classified failures at both budget boundaries" do
    freeze_time do
      run = Run.new(step: step)
      FormalConformance.cases("break_glass").uniq { |row| row.values_at("elapsed", "calls", "requested", "timedOut") }.each do |row|
        budget = ManualAgenticRun::Budget.new(started_at: row.fetch("elapsed").seconds.ago, calls: row.fetch("calls"))
        run.agent_budget = budget
        runner = ProcessRunner.new(env: {}, command: [ "true" ], mounts: ProcessRunner.probe_mounts,
          network: "grader", timeout: 1, kind: "agent", run: run, stop_requested: -> { row.fetch("requested") })
        expect(runner.instance_variable_get(:@stop_requested).call).to eq(row.fetch("stop"))
        expect(budget.exhausted?).to eq(!row.fetch("remaining"))
        expect(failure_limit(budget, row.fetch("timedOut"))).to eq(row.fetch("failure"))
      end
    end
  end

  def failure_limit(budget, timed_out)
    budget.check!(timed_out: timed_out)
    "none"
  rescue Steps::Base::StepFailed => error
    expect(error.problem.code).to eq("repair_budget_exhausted")
    error.evidence.fetch(:limit)
  end

  it "requires explicit broker membership even on a wildcard or local worker" do
    resolver = resolver_for([ "any" ])
    expect(resolver.resolve).to be_blocked
    allow(WorkerCapabilities).to receive(:current).and_return(capabilities: { "os" => [ "linux" ] })
    expect(resolver.locally_satisfied?).to be(false)
  end

  it "keeps the class requirement when the repair step runs under a retry trigger" do
    workflow.update!(trigger_kind: "retry")
    expect(resolver_for([]).resolve).to be_blocked
    expect(resolver_for([ "gh_broker" ]).resolve).not_to be_blocked
  end

  it "only subscribes the broker class to the repair queue" do
    expect(WorkerCapabilities.queue_names_for("runs", capabilities: { os: "linux" })).not_to include("runs_gh_broker")
    expect(WorkerCapabilities.queue_names_for("runs", capabilities: { os: "linux", toolchain: "gh_broker" }))
      .to include("runs_gh_broker")
  end
end

RSpec.describe "Break-glass reservation conformance" do
  it "discovers a secondary member from each indirect subject and at retry time" do
    rows = FormalConformance.cases("break_glass_fence")
    rows.uniq { |row| row.values_at("repair", "affected") }.each do |row|
      primary = Factories.job_record
      member = Factories.job_record(repository: primary.repository, user: primary.user, issue_number: 704)
      stack = Workflow.create!(job: primary, trigger_kind: "stack_rebase", agent_provider: "claude")
      members = row.fetch("affected") ? [ primary, member ] : [ primary ]
      attach_work_unit(stack, member_jobs: members)
      step = Step.create!(workflow: stack, kind: "prepare", position: 0)
      run = Run.create!(job: primary, step:, trigger_kind: stack.trigger_kind, agent_provider: "claude")
      if row.fetch("repair")
        attach_work_unit(Workflow.create!(job: member, trigger_kind: "break_glass_repair", agent_provider: "claude"))
      end

      subjects = [ { workflow_ids: [ stack.id ] }, { step_ids: [ step.id ] }, { run_ids: [ run.id ] } ]
      issues = subjects.map { |ids| double(affected_ids: ids) }
      expect(BreakGlass::Fence.unfenced(issues)).to eq(row.fetch("allowMutation") ? issues : [])
      allowed = BreakGlass::Fence.synchronize([ primary.id ], workflow: stack) { |active| !active }
      expect(allowed).to eq(row.fetch("allowMutation"))
    end
  end

  it "matches aggregate membership, the locked recheck, transfer refusal and key union" do
    rows = FormalConformance.cases("break_glass_fence")
    expect(rows.size).to eq(16)
    unrelated = Factories.job_record
    rows.each do |row|
      job = Factories.job_record
      kind = row.fetch("repair") ? "break_glass_repair" : "initial"
      source = Workflow.create!(job:, trigger_kind: kind, agent_provider: "claude")
      owner = attach_work_unit(source, state: row.fetch("running") ? "running" : "queued")
      keys = [ "job:#{job.id}", "maintenance:rebase:job:#{job.id}", "repository:#{job.repository_id}" ]
      owner.work_unit_locks.create!(lock_key: keys.last) if row.fetch("extra")
      ids = [ unrelated.id ]
      ids << job.id if row.fetch("affected")
      issue = double(affected_ids: { job_ids: ids })
      expect(BreakGlass::Fence.unfenced([ issue ]).any?).to eq(row.fetch("allowMutation"))
      expect(BreakGlass::Fence.synchronize(ids) { |active| !active }).to eq(row.fetch("allowMutation"))

      unless row.fetch("allowTransfer")
        expect { BreakGlass::Fence.take_keys!(job) }.to raise_error(WorkUnits::Launcher::LockConflict)
        next
      end

      held = BreakGlass::Fence.take_keys!(job)
      actual = WorkDefinitions.for("break_glass_repair").lock_keys_for(job:, member_jobs: [ job ],
        artifacts: { "break_glass_lock_keys" => held })
      expect(actual).to match_array(keys.values_at(*row.fetch("reservedKeys")))
    end
  end
end

RSpec.describe "Break-glass state effect conformance" do
  include_context "break-glass state tools"

  let(:job_start_states) do
    {
      "retry_after_failure" => "failed", "queue_reopened_retry" => "triaging",
      "mark_implemented" => "running", "mark_failed" => "running",
      "mark_no_change_needed" => "running", "force_fail" => "queued",
      "approve" => "implemented", "unapprove" => "approved", "start_landing" => "approved",
      "defer_landing" => "landing", "fail_landing" => "landing", "close" => "failed",
      "reopen" => "closed", "reset_from_scratch" => "failed"
    }
  end

  FormalConformance.cases("break_glass_effects").each do |row|
    name = row.fetch("tool")
    field = row.fetch("field")

    it "matches the committed journal delta for #{row.except('entries')}" do
      key, defaults, build = BreakGlassStateExamples::TOOLS.fetch(name)
      owners = row.fetch("owners")
      owner = owners.first == 1 ? job : other
      target = instance_exec(owner, &build)
      if name == "job_transition"
        state = job_start_states.fetch(field)
        metadata = %w[approved landing].include?(state) ? { approved_at: Time.current, approved_via: "operator" } : {}
        target.update_columns(state:, validity: "valid", **metadata)
      end
      if name == "workflow_transition"
        target.update_columns(state: "blocked") if %w[dismiss resume_for_execution_takeover].include?(field)
        target.set_artifact!(Workflow::PENDING_JOB_CLOSURES_ARTIFACT, { owner.id.to_s => "not_needed" }) unless row.fetch("ready")
      end
      if row.fetch("activeChildren")
        parent = target.is_a?(WorkUnit) ? target : stale_unit(owner)
        parent.update!(workflow: target, state: "queued") unless target == parent
        stale_unit(other).update!(state: "queued", parent_work_unit: parent)
      end
      target.work_unit_members.create!(job: other, role: "member") if owners.size > 1
      repair.delete_artifacts!("break_glass_state_mutations") unless row.fetch("confirmed")
      repair.work_unit.work_unit_locks.active.each(&:release!) unless row.fetch("authorized")

      args = defaults.dup
      args[:event] = field if args.key?(:event)
      if args.key?(:column)
        args[:column] = field
        args[:old_value] = row.fetch("ready") ? target[field] : "stale"
        args[:new_value] = "repair/branch" if field == "branch_name"
      end
      before = target.reload.attributes.deep_dup
      result = nil
      expect { result = invoke(name, **args, key => target.id) }
        .to change(BreakGlassEffect, :count).by(row.fetch("entries"))
      if row.fetch("entries").zero?
        expect(result).to have_key("error")
        expect(result.dig("error", "code")).to eq("ineligible") if row.fetch("activeChildren")
        expect(target.reload.attributes).to eq(before)
      else
        expect(BreakGlassEffect.find(result.fetch("effect_id"))).to have_attributes(tool: name, subject: target)
        expect(target.reload).to have_attributes(approved_via: "operator", approved_by_user: operator) if field == "approve"
        if args.key?(:event)
          revision = target.reload.entity_revision
          expect(BreakGlass::Revert.new(repair).call).to be_empty
          expect(target.reload.entity_revision).to be > revision
          audit = %w[updated_at entity_revision]
          expect(target.attributes.except(*audit)).to eq(before.except(*audit))
        end
      end
    end
  end

  it "samples every registered Workflow event including those refused by the repair tool" do
    samples = FormalConformance.cases("break_glass_effects").select { |row| row.fetch("tool") == "workflow_transition" }
    expect(samples.pluck("field").uniq).to include(*Workflow.aasm.events.map { |event| event.name.to_s })
  end

  it "matches the model's tool inventory, Job events, AASM samples and closed column set" do
    tools = BreakGlass::StateTools::TOOLS.index_by(&:tool_name)
    rows = FormalConformance.cases("break_glass_effects")
    expect(rows.pluck("tool").uniq).to match_array(tools.keys)
    rows.group_by { |row| row.fetch("tool") }.each do |name, cases|
      tool = tools.fetch(name)
      allowed = cases.select { |row| row.fetch("entries") == 1 }.pluck("field")
      if tool == BreakGlass::StateTools::SetColumn
        expect(tool::COLUMNS.keys).to match_array(allowed)
      elsif [ BreakGlass::StateTools::JobTransition, BreakGlass::StateTools::WorkflowTransition ].include?(tool)
        expect(tool.events).to match_array(allowed)
      elsif tool.respond_to?(:events)
        expect(tool.events & cases.pluck("field")).to match_array(allowed)
      else
        expect(allowed).to eq([ "" ])
      end
    end
  end
end

RSpec.describe "Break-glass terminal decision conformance" do
  include_context "break-glass state tools"

  FormalConformance.cases("break_glass_completion").each_with_index do |row, index|
    it "compares offer and reverse replay with the oracle for sample #{index}" do
      candidate = Factories.job_record(state: row.fetch("typed") && row.fetch("current") ? "failed" : "implemented",
        auto_merge_enabled: row.fetch("approval"))
      candidate.repository.update!(auto_merge_enabled: false)
      if row.fetch("typed")
        workflow_for(candidate, "initial", "failed").update_columns(problem_code: "timeout")
        RepairLadderCursor.create!(job: candidate, agent_provider: "claude", problem_code: "timeout", rung_index: row.fetch("used"))
        workflow_for(candidate, "retry", "succeeded") unless row.fetch("current")
      end
      expect(Repairs::Availability.new(candidate).break_glass.available?).to eq(row.fetch("offered"))

      stale_unit(job) unless row.fetch("clean")
      attempted = []
      github = instance_double(BreakGlass::GithubInverse)
      allow(BreakGlass::GithubInverse).to receive(:new).and_return(github)
      allow(github).to receive(:call) do |inverse|
        attempted << inverse.fetch("index")
        raise BreakGlass::GithubInverse::RefChanged if row.fetch("refused") && attempted.last == 2
      end
      [ 1, 2 ].each do |id|
        BreakGlassEffect.create!(run: caller_run, operator:, subject: job.repository, tool: "github",
          before_value: {}, after_value: {}, inverse: { index: id })
      end
      caller_run.update_columns(state: "succeeded")
      caller_run.step.update_columns(state: "succeeded")
      row.fetch("success") ? repair.reload.succeed! : repair.reload.fail!
      expect(attempted).to eq(row.fetch("attempted"))
      expect(job.reload.manual_paused?).to eq(row.fetch("held"))
      expect(repair.reload.problem_evidence.fetch("reverted")).to eq(row.fetch("reverted")) if row.fetch("held")
    end
  end
end
