RSpec.shared_context "break-glass state tools" do
  let(:operator) { Factories.user(admin: true) }
  let(:job) { Factories.job_record(state: "failed") }
  let(:other) { Factories.job_record(state: "failed") }
  let(:repair) { workflow_for(job, "break_glass_repair", "running") }
  let(:caller_run) { run_for(repair, "break_glass_repair", "running") }
  let(:entries) { McpToolRegistry.entries(surface: :workflow).index_by(&:tool_name) }

  def workflow_for(owner, kind = "initial", state = "queued")
    Workflow.create!(job: owner, trigger_kind: kind, agent_provider: "claude", state:)
  end

  def run_for(workflow, kind = "implement", state = "queued")
    step = Step.create!(workflow:, kind:, state:, position: 0)
    Run.create!(job: workflow.job, step:, state:, trigger_kind: workflow.trigger_kind, agent_provider: "claude")
  end

  def stale_unit(owner)
    scope = { kind: "initial", scope_type: "job", scope_id: owner.id, repository: owner.repository }
    intent = WorkIntent.create!(**scope, state: "requested")
    unit = WorkUnit.create!(**scope, work_intent: intent, workflow: workflow_for(owner, "initial", "failed"), state: "failed")
    unit.work_unit_members.create!(job: owner, role: "primary")
    unit.work_unit_locks.create!(lock_key: "repo:test:#{owner.id}")
    unit
  end

  def invoke(name, **args)
    response = entries.fetch(name).tool.call(server_context: { run_id: caller_run.id }, **args)
    JSON.parse(response.content.first.fetch(:text))
  end

  before do
    # The single-database test environment has no live Solid Queue broker.
    allow_any_instance_of(RunQueueResolver).to receive(:live_worker_payloads).and_return([ {
      hostname: "broker", capability_diagnostics: {}, queues: %w[runs runs_gh_broker],
      capabilities: { "os" => [ "linux" ], "toolchain" => [ "gh_broker" ] }
    } ])
    repair.set_artifact!("break_glass_state_mutations", true)
    attach_work_unit(repair, state: "running")
    RecoveryIntervention.create!(job:, resulting_workflow: repair, actor_id: operator.id, actor_type: "operator",
      action: "break_glass", origin: "chat", recovery_mode: "current_pr_branch", recovery_kind: repair.trigger_kind,
      performed_at: Time.current)
    caller_run
  end
end

module BreakGlassStateExamples
  TOOLS = {
    "job_transition" => [ :job_id, { event: "retry_after_failure" }, ->(owner) { owner }, { "state" => "queued" } ],
    "workflow_transition" => [ :workflow_id, { event: "cancel" }, ->(owner) { workflow_for(owner) }, { "state" => "cancelled" } ],
    "step_transition" => [ :step_id, { event: "cancel" }, ->(owner) { run_for(workflow_for(owner)).step }, { "state" => "cancelled" } ],
    "run_transition" => [ :run_id, { event: "cancel" }, ->(owner) { run_for(workflow_for(owner)) }, { "state" => "cancelled" } ],
    "release_lock" => [ :lock_id, {}, ->(owner) { stale_unit(owner).work_unit_locks.last }, { "active_lock_key" => nil } ],
    "retire_work_unit" => [ :work_unit_id, {}, ->(owner) { stale_unit(owner) }, { "state" => "failed" } ],
    "cancel_stale_work" => [ :workflow_id, {}, ->(owner) { workflow_for(owner) }, { "state" => "cancelled" } ],
    "reenqueue_work" => [ :run_id, {}, ->(owner) { run_for(workflow_for(owner)) }, { "state" => "queued" } ],
    "set_column" => [ :job_id, { column: "pr_number", old_value: nil, new_value: 73 }, ->(owner) { owner }, { "pr_number" => 73 } ]
  }.freeze
end
