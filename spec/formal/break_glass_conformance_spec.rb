require "rails_helper"

RSpec.describe "Break-glass worker and budget conformance" do
  let(:workflow) { Workflow.create!(job: Factories.job, trigger_kind: "break_glass_repair", agent_provider: "codex") }
  let(:step) { Step.create!(workflow: workflow, kind: "break_glass_repair", position: 0) }

  let(:prepare) { Step.create!(workflow: workflow, kind: "prepare", position: 1) }
  let(:summary) { Step.create!(workflow: workflow, kind: "summarize_amend", position: 2) }

  it "uses normal placement and gates authenticated agents on the GitHub CLI" do
    rows = FormalConformance.cases("break_glass")
    expect(rows.size).to eq(64)
    rows.uniq { |row| row.values_at("agentic", "repair", "granted", "gh", "healthy") }.each do |row|
      workflow.set_artifact!("manual_agentic_run_github_access", row.fetch("granted"))
      candidate = row.fetch("repair") ? step : summary
      candidate = prepare unless row.fetch("agentic")
      failed = []
      failed << "gh" unless row.fetch("gh")
      failed << "git" unless row.fetch("healthy")
      resolver = RunQueueResolver.new(workflow: workflow, step: candidate)
      # The test database has no Solid Queue worker heartbeats.
      allow(resolver).to receive(:live_worker_payloads).and_return([ {
        hostname: "linux", queues: [ "runs" ], capabilities: { "os" => [ "linux" ] },
        capability_diagnostics: { WorkerEnvironmentSmoke::DIAGNOSTIC_KEY => { "failed" => failed } }
      } ])
      decision = resolver.resolve
      expect(decision.queue_name.to_s).to eq("runs")
      expect(decision.requirements).to eq("os" => [ "linux" ])
      expect(decision.blocked?).to eq(!row.fetch("eligible")), row.inspect
      expect(WorkerEnvironmentSmoke::Requirements.for(workflow:, step: candidate).include?("gh")).to eq(row.fetch("needsGh"))
      expect(ManualAgenticRun::GithubAccess.for(Run.new(step: candidate)).enabled?).to eq(row.fetch("brokerEnabled"))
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
