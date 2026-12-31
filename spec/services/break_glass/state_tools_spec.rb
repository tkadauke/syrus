require "rails_helper"

RSpec.describe BreakGlass::StateTools do
  include_context "break-glass state tools"

  it "only advertises these mutations to the dedicated repair role and Step" do
    tools = described_class::TOOLS
    expect(McpToolRegistry.tools_for_context(McpToolContext.from_run(caller_run))).to include(*tools)
    expect(McpToolRegistry.tools_for_context(McpToolContext.from_run(run_for(workflow_for(other)))) & tools).to be_empty
    expect(McpToolRegistry.tools(surface: :chat) & tools).to be_empty
  end

  it "discards the RunJob when the effect insert fails" do
    target = run_for(workflow_for(job))
    allow(BreakGlassEffect).to receive(:create!).and_raise(ActiveRecord::RecordInvalid.new)
    expect {
      expect(invoke("reenqueue_work", run_id: target.id).dig("error", "code")).to eq("invalid_record")
    }.not_to have_enqueued_job(RunJob).with(target.id)
    expect(BreakGlassEffect.count).to eq(0)
  end

  it "discards the RunJob if the enclosing transaction rolls back" do
    target = run_for(workflow_for(job))
    expect {
      ApplicationRecord.transaction(requires_new: true) do
        expect(invoke("reenqueue_work", run_id: target.id)).to have_key("effect_id")
        raise ActiveRecord::Rollback
      end
    }.not_to have_enqueued_job(RunJob).with(target.id)
    expect(BreakGlassEffect.count).to eq(0)
  end

  it "dispatches the journaled job ID once after the enclosing commit" do
    target = run_for(workflow_for(job))
    queue = RunJob.queue_adapter.enqueued_jobs
    start = queue.length
    ApplicationRecord.transaction(requires_new: true) do
      invoke("reenqueue_work", run_id: target.id)
      expect(queue.drop(start).pluck(:job)).not_to include(RunJob)
    end
    dispatched = queue.drop(start).select { |entry| entry[:job] == RunJob }.sole
    expect(dispatched.fetch("job_id")).to eq(BreakGlassEffect.sole.after_value.fetch("queue_job_id"))
    expect(dispatched.fetch(:args)).to eq([ target.id ])
  end

  BreakGlassStateExamples::TOOLS.each do |name, (key, args, build, expected)|
    describe name do
      it "rejects another Job's subject without a write" do
        target = instance_exec(other, &build)
        before = target.attributes
        expect(invoke(name, **args, key => target.id)).to eq("error" => { "code" => "out_of_scope" })
        expect(target.reload.attributes).to eq(before)
        expect(BreakGlassEffect.count).to eq(0)
      end

      it "applies one scoped operation and journals the confirming operator" do
        target = instance_exec(job, &build)
        result = invoke(name, **args, key => target.id)
        expect(result).to include("after" => include(expected))
        effect = BreakGlassEffect.sole
        expect(effect).to have_attributes(id: result.fetch("effect_id"), tool: name, operator:, subject: target, run: caller_run)
        expect(effect.inverse).to eq(effect.before_value)
        if name.end_with?("_transition")
          transition = StateTransition.for_subject(target).order(:id).last
          expect(transition).to have_attributes(source: "operator", user: operator)
          expect(transition.metadata).to include("break_glass_run" => caller_run.id)
        end
        expect(target.reload.attributes).to include(expected)
        expect(target.work_unit_locks.active).to be_empty if name == "retire_work_unit"
        expect(effect.after_value.fetch("queue_job_id")).to be_present if name == "reenqueue_work"
        expect(caller_run.reload).to be_running
      end
    end
  end

  it "refuses the repair itself, an unrelated event, a blocked transition and a stale old value" do
    expect(invoke("run_transition", run_id: caller_run.id, event: "cancel").dig("error", "code")).to eq("out_of_scope")
    expect(invoke("job_transition", job_id: job.id, event: "reset_from_scratch").dig("error", "code")).to eq("unknown_event")
    expect(invoke("job_transition", job_id: job.id, event: "approve").dig("error", "code")).to eq("invalid_transition")
    expect(invoke("set_column", job_id: job.id, column: "pr_number", old_value: 5, new_value: 8).dig("error", "code")).to eq("stale_value")
    expect(BreakGlassEffect.count).to eq(0)
  end

  it "keeps an active holder's lock and refuses shared units" do
    unit = stale_unit(job)
    lock = unit.work_unit_locks.last
    unit.workflow.update_columns(state: "running")
    expect(invoke("release_lock", lock_id: lock.id).dig("error", "code")).to eq("ineligible")
    unit.work_unit_members.create!(job: other, role: "member")
    expect(invoke("retire_work_unit", work_unit_id: unit.id).dig("error", "code")).to eq("out_of_scope")
    expect(lock.reload).to be_active
    expect(BreakGlassEffect.count).to eq(0)
  end

  it "refuses the repair lock even when addressed directly" do
    lock = repair.work_unit.work_unit_locks.active.find_by!(lock_key: "job:#{job.id}")
    expect(invoke("release_lock", lock_id: lock.id).dig("error", "code")).to eq("out_of_scope")
    expect(lock.reload).to be_active
  end

  it "rolls back the change if the journal cannot be saved" do
    allow(BreakGlassEffect).to receive(:create!).and_raise(ActiveRecord::RecordInvalid.new)
    result = invoke("set_column", job_id: job.id, column: "branch_name", old_value: job.branch_name, new_value: "repair/test")
    expect(result.dig("error", "code")).to eq("invalid_record")
    expect(job.reload.branch_name).not_to eq("repair/test")
  end

  it "requires a live reservation even for a previously advertised tool" do
    repair.work_unit.work_unit_locks.active.each(&:release!)
    expect(invoke("job_transition", job_id: job.id, event: "retry_after_failure").dig("error", "code")).to eq("not_authorized")
    expect(job.reload.state).to eq("failed")
  end

  it "rejects invalid branch names and non-integer PR numbers" do
    { "branch_name" => "../escape", "pr_number" => "3" }.each do |column, value|
      result = invoke("set_column", job_id: job.id, column:, old_value: job[column], new_value: value)
      expect(result.dig("error", "code")).to eq("invalid_value")
    end
    expect(BreakGlassEffect.count).to eq(0)
  end
end
