require "rails_helper"

RSpec.describe "Break-glass worker and budget conformance" do
  let(:workflow) { Workflow.create!(job: Factories.job, trigger_kind: "break_glass_repair", agent_provider: "codex") }
  let(:step) { Step.create!(workflow: workflow, kind: "break_glass_repair", position: 0) }

  let(:prepare) { Step.create!(workflow: workflow, kind: "prepare", position: 1) }
  let(:grader) do
    Step.create!(workflow: workflow, kind: "grader", position: 2,
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "name" => "mac", "required_capabilities" => { "os" => [ "macos" ], "arch" => [ "arm64" ] } })
  end

  it "routes the workspace and retries to standard Linux workers while independent graders use their own Mac queue" do
    allow(Feature).to receive(:distributed_workflow_dag_enabled?).and_return(true)
    rows = FormalConformance.cases("break_glass")
    expect(rows.size).to eq(64)
    rows.uniq { |row| row.values_at("distributed", "repair", "workflow", "ghPassed", "healthy") }.each do |row|
      workflow.trigger_kind = row.fetch("workflow") ? "break_glass_repair" : "retry"
      candidate = row.fetch("repair") ? step : prepare
      candidate = grader if row.fetch("distributed")
      resolver = RunQueueResolver.new(workflow: workflow, step: candidate)
      failed = []
      failed << "git" unless row.fetch("healthy")
      failed << "gh" unless row.fetch("ghPassed")
      diagnostics = { WorkerEnvironmentSmoke::DIAGNOSTIC_KEY => { "failed" => failed } }
      # Stub the live Solid Queue heartbeat boundary in the single-database test environment.
      allow(resolver).to receive(:live_worker_payloads).and_return([
        { hostname: "linux", queues: [ "runs" ], capability_diagnostics: diagnostics,
          capabilities: { "os" => [ "linux" ] } },
        { hostname: "mac", queues: [ "runs-macos-arm64" ], capability_diagnostics: diagnostics,
          capabilities: { "os" => [ "macos" ], "arch" => [ "arm64" ] } }
      ])
      decision = resolver.resolve
      expect(decision.queue_name).to eq(row.fetch("distributed") ? "runs-macos-arm64" : "runs")
      expect(decision.requirements).not_to have_key("toolchain")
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
end
