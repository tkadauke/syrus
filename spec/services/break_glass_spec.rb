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
    expect(described_class.covers_plan?(indirect)).to be(true)
    unit.mark_terminal!("cancelled")
    expect(WorkEngine::RepairPlanner.call(result:).size).to eq(3)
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

  it "records only the edited fields and a compensating request for each successful GitHub write" do
    record_intervention
    path = "/repos/#{job.repository.slug}/pulls/7"
    snapshot = double(success?: true, body: { base: { ref: "main" }, title: "private" }.to_json)
    journal = BreakGlass::GithubWrite.new(run) do |target|
      expect(target).to eq(path)
      snapshot
    end
    journal.call(method: "PATCH", path:, body: '{"base":"release"}') { double(success?: true, status: 200) }
    journal.call(method: "PATCH", path:, body: '{"base":"release"}') { double(success?: false) }
    effect = BreakGlassEffect.where(run:).sole
    expect(effect).to have_attributes(operator:, subject: job.repository, before_value: { "base" => "main" })
    expect(effect.inverse).to eq("method" => "PATCH", "path" => path, "body" => { "base" => "main" })
    expect(effect.after_value.fetch("fields")).to eq("base" => "release")
    expect { journal.call(method: "PUT", path: "#{path}/merge", body: "{}") { raise "sent" } }
      .to raise_error(BreakGlass::GithubWrite::NoInverse)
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
    body = format("%04x", command.bytesize + 4) + command + "0000PACK"
    journal.call(method: "POST", path: "/#{job.repository.slug}.git/git-receive-pack", body:) do
      double(success?: true, status: 200)
    end
    expect(BreakGlassEffect.where(run:).order(:id).last.inverse).to eq(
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
