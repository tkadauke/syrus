require "rails_helper"

RSpec.describe BreakGlass::Fence do
  let(:operator) { Factories.user }
  let(:job) { Factories.job_record(state: "failed") }
  let(:workflow) { Workflow.create!(job:, trigger_kind: "break_glass_repair", agent_provider: "claude") }
  let(:unit) { attach_work_unit(workflow) }
  let(:run) do
    step = Step.create!(workflow:, kind: "break_glass_repair", position: 0)
    Run.create!(job:, step:, trigger_kind: workflow.trigger_kind, agent_provider: "claude")
  end

  def issue(ids)
    WorkEngine::Reconciler::Issue.new(kind: "unknown", severity: "warning", evidence: {}, affected_ids: ids,
      safe_to_auto_repair: false, recommended_repair_action: "review", explanation: "test")
  end

  it "filters aggregate and indirect subjects, rechecks old plans and lifts the fence on completion" do
    other = Factories.job_record
    result = double(issues: [ issue(job_ids: [ other.id, job.id ]), issue(workflow_ids: [ workflow.id ]), issue(job_ids: [ other.id ]) ])
    old = WorkEngine::RepairPlanner.call(result:).first.with(auto_executable: true)
    unit
    expect(WorkEngine::RepairPlanner.call(result:).map(&:target_id)).to eq([ other.id ])
    execution = WorkEngine::RepairExecutor.call(result: double(repair_plans: [ old ])).sole
    expect(execution).to have_attributes(status: "skipped", message: "break-glass repair active")
    indirect = old.with(affected_ids: {}, target_type: "Workflow", target_id: workflow.id)
    expect(described_class.plan_jobs(indirect)).to include(job.id)
    unit.mark_terminal!("cancelled")
    expect(WorkEngine::RepairPlanner.call(result:).size).to eq(3)
  end

  it "fences a landing handoff when the main repair Job entered break-glass after planning" do
    landing = Workflows::AutoMerge.instantiate(job: Factories.job_record(repository: job.repository, state: "landing"))
    blocked = issue(workflow_ids: [ landing.id ]).with(
      kind: "landing_start_blocked", recommended_repair_action: "release_landing_slot_for_main_repair",
      safe_to_auto_repair: true, evidence: { "main_repair_job_id" => job.id }
    )
    plans = WorkEngine::RepairPlanner.call(result: double(issues: [ blocked ]))
    unit

    execution = WorkEngine::RepairExecutor.call(result: double(repair_plans: plans)).sole
    expect(execution).to have_attributes(status: "skipped", message: "break-glass repair active")
  end

  it "fences indirect stack subjects and stale plans when only a secondary member is under repair" do
    primary = Factories.job_record(repository: job.repository, user: job.user, issue_number: 702)
    stack = Workflow.create!(job: primary, trigger_kind: "stack_rebase", agent_provider: "claude")
    attach_work_unit(stack, member_jobs: [ primary, job ], state: "blocked", blocked_reason: "auto_retry_backoff")
    step = Step.create!(workflow: stack, kind: "prepare", position: 0)
    source = Run.create!(job: primary, step:, trigger_kind: stack.trigger_kind, agent_provider: "claude")
    subjects = [ issue(workflow_ids: [ stack.id ]), issue(step_ids: [ step.id ]), issue(run_ids: [ source.id ]) ]
    result = double(issues: subjects + [ issue(job_ids: [ primary.id ]) ])
    plans = WorkEngine::RepairPlanner.call(result:).first(3).map { |plan| plan.with(auto_executable: true) }

    unit
    expect(WorkEngine::RepairPlanner.call(result:).map(&:target_id)).to eq([ primary.id ])
    executions = WorkEngine::RepairExecutor.call(result: double(repair_plans: plans))
    expect(executions.map(&:message)).to eq([ "break-glass repair active" ] * 3)
  end

  it "rechecks a reservation made after resolving the plan and before locking" do
    plan = WorkEngine::RepairPlanner.call(result: double(issues: [ issue(workflow_ids: [ workflow.id ]) ])).sole
    allow(described_class).to receive(:plan_jobs).and_wrap_original do |original, candidate|
      original.call(candidate).tap { unit }
    end
    execution = WorkEngine::RepairExecutor.call(result: double(repair_plans: [ plan.with(auto_executable: true) ])).sole
    expect(execution.message).to eq("break-glass repair active")
  end

  it "holds every affected Job lock through executor mutation" do
    other = Factories.job_record
    result = double(issues: [ issue(job_ids: [ other.id ], workflow_ids: [ workflow.id ]) ])
    plan = WorkEngine::RepairPlanner.call(result:).sole.with(auto_executable: true)
    policy = WorkEngine::RepairExecutor::Policies::Base.new(plan:, now: Time.current)
    held = []
    allow(policy).to receive(:perform).and_wrap_original do |original|
      held = [ job, other ].map { |record| Syrus::LockOrder::Checker.holds?(record) }
      original.call
    end
    policy.execute
    expect(held).to eq([ true, true ])
  end

  it "allows a policy to acquire a separate intent before locking active descendants" do
    active = Workflow.create!(job:, trigger_kind: "initial", state: "running", agent_provider: "claude")
    intent = attach_work_unit(active).work_intent.dup
    intent.update!(source_id: active.id + 1, state: "waiting", wait_reason: "dependency")

    described_class.synchronize([ job.id ]) do |fenced|
      expect(fenced).to be(false)
      expect(Syrus::LockOrder::Checker.holds?(job)).to be(true)
      expect(Syrus::LockOrder::Checker.holds?(active)).to be(false)
      intent.request!
    end
    expect(intent.reload.state).to eq("requested")
  end

  it "batches indirect owners across the planning pass" do
    unit
    other = Factories.job_record
    issues = Array.new(8) do
      candidate = Workflow.create!(job: other, trigger_kind: "initial", agent_provider: "claude")
      issue(workflow_ids: [ candidate.id ])
    end
    queries = []
    capture = ->(*args) { queries << args.last[:sql] if args.last[:sql].match?(/SELECT .*FROM ["`]workflows["`]/i) }
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      expect(described_class.unfenced(issues)).to eq(issues)
    end
    expect(queries.size).to eq(1)
  end

  it "never displaces a running owner" do
    owner = attach_work_unit(Workflow.create!(job:, trigger_kind: "initial", agent_provider: "claude"), state: "running")
    expect { described_class.take_keys!(job) }.to raise_error(WorkUnits::Launcher::LockConflict)
    expect(owner.work_unit_locks.active.pluck(:lock_key)).to include("job:#{job.id}")
  end

  def record_intervention
    RecoveryIntervention.create!(job:, resulting_workflow: workflow, actor_id: operator.id, actor_type: "user",
      action: "break_glass", origin: "chat", recovery_mode: "current_pr_branch", recovery_kind: workflow.trigger_kind,
      performed_at: Time.current)
  end

  it "refuses REST ref updates before a racing fast-forward can be attributed to the repair" do
    record_intervention
    path = "/repos/#{job.repository.slug}/git/refs/heads/topic"
    remote = "a" * 40
    journal = BreakGlass::GithubWrite.new(run) do
      snapshot = double(success?: true, body: { object: { sha: remote } }.to_json)
      remote = "c" * 40
      snapshot
    end
    [ false, true ].each do |force|
      expect do
        journal.call(method: "PATCH", path:, body: { sha: "b" * 40, force: }.to_json) do
          raise "REST update forwarded without an expected old tip"
        end
      end.to raise_error(BreakGlass::GithubWrite::NoInverse)
    end
    expect(remote).to eq("a" * 40)
    expect(BreakGlassEffect.where(run:)).to be_empty
  end

  it "records only the edited fields and a compensating request for each successful GitHub write" do
    record_intervention
    path = "/repos/#{job.repository.slug}/pulls/7"
    snapshot = double(success?: true, body: { base: { ref: "main" }, title: "private" }.to_json)
    journal = BreakGlass::GithubWrite.new(run) do |target|
      expect(target).to eq(path)
      snapshot
    end
    journal.call(method: "PATCH", path:, body: '{"base":"release"}') do
      double(success?: true, status: 200, body: { base: { ref: "Release" } }.to_json)
    end
    journal.call(method: "PATCH", path:, body: '{"base":"release"}') { double(success?: false) }
    effect = BreakGlassEffect.where(run:).sole
    expect(effect).to have_attributes(operator:, subject: job.repository, before_value: { "base" => "main" })
    expect(effect.inverse).to eq("method" => "PATCH", "path" => path, "body" => { "base" => "main" },
      "expected" => { "base" => "Release" })
    expect(effect.after_value.fetch("fields")).to eq("base" => "Release")
    expect { journal.call(method: "PUT", path: "#{path}/merge", body: "{}") { raise "sent" } }
      .to raise_error(BreakGlass::GithubWrite::NoInverse)
  end

  it "records the full accepted label set for a partial label addition" do
    record_intervention
    path = "/repos/#{job.repository.slug}/issues/7/labels"
    journal = BreakGlass::GithubWrite.new(run) { double(success?: true, body: '{"labels":[{"name":"trigger"}]}') }
    journal.call(method: "POST", path:, body: '{"labels":["extra"]}') do
      double(success?: true, status: 200, body: '[{"name":"trigger"},{"name":"extra"}]')
    end
    expect(BreakGlassEffect.sole.inverse).to include("expected" => { "labels" => %w[extra trigger] })
  end

  it "records incomplete compensation when a maintainer removes a trigger before the addition reaches GitHub" do
    record_intervention
    path = "/repos/#{job.repository.slug}/issues/7/labels"
    journal = BreakGlass::GithubWrite.new(run) { double(success?: true, body: '{"labels":[{"name":"trigger"}]}') }
    journal.call(method: "POST", path:, body: '{"labels":["extra"]}') do
      double(success?: true, status: 200, body: '[{"name":"extra"}]')
    end
    effect = BreakGlassEffect.where(run:).sole
    expect(effect.after_value.fetch("fields")).to eq("labels" => [ "extra" ])
    expect_any_instance_of(BreakGlass::GithubInverse).not_to receive(:client)
    expect(BreakGlass::Revert.new(workflow).call).to eq([
      { effect_id: effect.id, error: "BreakGlass::GithubInverse::ResourceChanged" }
    ])
  end

  it "refuses to remove an unrelated label added during a single-label deletion" do
    record_intervention
    path = "/repos/#{job.repository.slug}/issues/7/labels/needs%20review"
    journal = BreakGlass::GithubWrite.new(run) { double(success?: true, body: '{"labels":[{"name":"needs review"}]}') }
    journal.call(method: "DELETE", path:, body: "") do
      double(success?: true, status: 200, body: '[{"name":"external"}]')
    end
    expect(BreakGlassEffect.where(run:).sole.inverse.fetch("expected")).to be_nil
  end

  it "can restore a single removed label when the response matches the requested change" do
    record_intervention
    path = "/repos/#{job.repository.slug}/issues/7/labels/needs%20review"
    journal = BreakGlass::GithubWrite.new(run) { double(success?: true, body: '{"labels":[{"name":"needs review"}]}') }
    journal.call(method: "DELETE", path:, body: "") do
      double(success?: true, status: 200, body: "[]")
    end
    expect(BreakGlassEffect.where(run:).sole.inverse.fetch("expected")).to eq("labels" => [])
  end

  it "refuses an empty label addition before it can clear the set" do
    record_intervention
    path = "/repos/#{job.repository.slug}/issues/7/labels"
    journal = BreakGlass::GithubWrite.new(run) { double(success?: true, body: '{"labels":[{"name":"trigger"}]}') }
    expect do
      journal.call(method: "POST", path:, body: '{"labels":[]}') { raise "sent" }
    end.to raise_error(BreakGlass::GithubWrite::NoInverse)
  end

  it "compares whole-set replacements and removals with their requested result" do
    record_intervention
    path = "/repos/#{job.repository.slug}/issues/7/labels"
    journal = BreakGlass::GithubWrite.new(run) { double(success?: true, body: '{"labels":[{"name":"trigger"}]}') }
    journal.call(method: "PUT", path:, body: '{"labels":["replacement"]}') do
      double(success?: true, status: 200, body: '[{"name":"replacement"}]')
    end
    journal.call(method: "DELETE", path:, body: "") { double(success?: true, status: 204) }
    expect(BreakGlassEffect.where(run:).order(:id).map { |effect| effect.inverse.fetch("expected") })
      .to eq([ { "labels" => [ "replacement" ] }, { "labels" => [] } ])
  end

  it "uses the created comment id and both Git tips for compensation" do
    record_intervention
    journal = BreakGlass::GithubWrite.new(run)
    root = "/repos/#{job.repository.slug}"
    journal.call(method: "POST", path: "#{root}/issues/7/comments", body: "{}") do
      double(success?: true, status: 201, body: '{"id":93}')
    end
    expect(BreakGlassEffect.where(run:).sole.inverse).to eq("method" => "DELETE", "path" => "#{root}/issues/comments/93")
    old = "a" * 40
    tip = "b" * 40
    command = "#{old} #{tip} refs/heads/main\0report-status\n"
    packet = ->(line) { format("%04x", line.bytesize + 4) + line }
    body = packet.call(command) + packet.call("#{old} #{tip} refs/heads/other\n") + "0000PACK"
    path = "/#{job.repository.slug}.git/git-receive-pack"
    expect do
      journal.call(method: "POST", path:, body: packet.call(command.delete_suffix("report-status\n")) + "0000") { raise "sent" }
    end.to raise_error(BreakGlass::GithubWrite::NoInverse)
    rejected = packet.call("unpack ok\n") + packet.call("ng refs/heads/main denied\n") + packet.call("ng refs/heads/other denied\n") + "0000"
    expect do
      journal.call(method: "POST", path:, body:) { double(success?: true, status: 200, body: rejected) }
    end.not_to change(BreakGlassEffect, :count)
    status = packet.call("unpack ok\n") + packet.call("ok refs/heads/main\n") + packet.call("ng refs/heads/other denied\n") + "0000"
    wire = packet.call("\x02progress") + packet.call("\x01" + status[0...7]) + packet.call("\x01" + status[7..]) + "0000"
    journal.call(method: "POST", path:, body:) { double(success?: true, status: 200, body: wire) }
    effect = BreakGlassEffect.where(run:).order(:id).last
    expect(effect.before_value).to eq("refs/heads/main" => old)
    expect(effect.after_value.fetch("refs")).to eq("refs/heads/main" => tip)
    expect(effect.inverse).to eq(
      "restore_refs" => { "refs/heads/main" => { "sha" => old, "expected" => tip } }
    )
  end

  it "commits the inverse with the operator transition and rolls back an unjournaled write" do
    record_intervention
    record = lambda do |inverse|
      BreakGlassEffect.record!(run:, subject: job, tool: "job_transition", before: { state: job.state }, inverse:) do
        JobStateRepair.force_transition!(job:, user: operator, event: "retry_after_failure", reason: "repair")
        { state: job.state }
      end
    end
    expect { record.call({}) }.to raise_error(ActiveRecord::RecordInvalid)
    expect(job.reload.state).to eq("failed")
    effect = record.call({ state: "failed" }).reload
    expect(effect).to have_attributes(operator:, run:, subject: job, before_value: { "state" => "failed" },
      after_value: { "state" => "queued" }, inverse: { "state" => "failed" })
    transition = StateTransition.for_subject(job).order(:id).last
    expect(transition).to have_attributes(source: "operator", user: operator)
    expect(transition.metadata).to include("break_glass_run" => run.id)
  end
end
