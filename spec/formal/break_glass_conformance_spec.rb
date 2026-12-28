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

  it "matches the Lean admission and exhaustion decisions at both boundaries" do
    freeze_time do
      rows = FormalConformance.cases("break_glass")
      expect(rows.size).to eq(16)
      rows.each do |row|
        tools = row.fetch("broker") ? [ "gh_broker" ] : []
        decision = resolver_for(tools, healthy: row.fetch("healthy")).resolve
        expect(decision.queue_name).to eq("runs_gh_broker")
        expect(decision.requirements.fetch("toolchain")).to include("gh_broker")
        expect(decision.blocked?).to eq(!row.fetch("eligible")), row.inspect
        budget = ManualAgenticRun::Budget.new(started_at: row.fetch("elapsed").seconds.ago, calls: row.fetch("calls"))
        expect(budget.exhausted?).to eq(!row.fetch("remaining")), row.inspect
      end
    end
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
