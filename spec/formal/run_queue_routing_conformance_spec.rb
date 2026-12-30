require "rails_helper"
require "json"

# The fixture enumerates two worker observations from both the Solid Queue and
# legacy heartbeat sources. The resolver runs against those observations, and
# Candidate performs the real affinity liveness decision for every case.
RSpec.describe "Run queue routing model conformance" do
  cases = FormalConformance.cases("run_queue_routing")

  Worker = Data.define(:source, :status) do
    def live? = !status.in?(%w[dead draining])
    def draining? = status == "draining"
    def capable? = status.in?(%w[base_only resume_only eligible])
    def base? = status.in?(%w[incapable base_only eligible])
    def resume? = status.in?(%w[incapable resume_only eligible])

    def payload
      {
        hostname: "#{source}-#{object_id}",
        worker_storage_key: nil,
        queues: [ ("runs" if base?), ("resume-affinity" if resume?) ].compact,
        capabilities: capable? ? { "toolchain" => [ "x" ] } : {},
        capability_diagnostics: {},
        macos_worker: false
      }
    end
  end

  it "checks every immutable candidate against the same worker observations" do
    allow(Feature).to receive(:distributed_workflow_dag_enabled?).and_return(true)
    workflow = Factories.job.latest_workflow
    step = Struct.new(:placement_policy, :details, :kind, :id)
    target = step.new(Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      { "required_capabilities" => { "toolchain" => [ "x" ] } }, "grader", 1)
    other = step.new(target.placement_policy, { "required_capabilities" => { "toolchain" => [ "y" ] } }, "grader", 2)
    cases.reject { |row| row.fetch("resume_requested") }.each do |row|
      workers = %w[first second].map { |key| Worker.new(row.fetch("#{key}_source"), row.fetch("#{key}_status")) }
      resolver = RunQueueResolver.new(workflow:)
      allow(resolver).to receive(:live_worker_payloads).and_return(workers.select(&:live?).map(&:payload))
      allow(resolver).to receive(:worker_gaps).and_return(WorkerEnvironmentGap::Inventory.new({}, {}))
      expect(resolver.all_candidates_placeable?([ target ])).to eq(row.fetch("route") == "base"), row.inspect
      expect(resolver.all_candidates_placeable?([ target, other ])).to be(false), row.inspect
    end
  end

  it "matches all source, liveness, drain, queue and capability combinations" do
    sources = %w[solid legacy]
    statuses = %w[dead draining incapable wrong_queue base_only resume_only eligible]
    expect_input_coverage(cases, flags: %w[resume_requested], first_source: sources, second_source: sources,
      first_status: statuses, second_status: statuses)

    cases.each do |example|
      workers = [
        Worker.new(source: example.fetch("first_source"), status: example.fetch("first_status")),
        Worker.new(source: example.fetch("second_source"), status: example.fetch("second_status"))
      ]
      workflow = Struct.new(:worker_storage_key, :worker_hostname, :job, :id, :trigger_kind)
        .new(example.fetch("resume_requested") ? "affinity" : nil, nil, nil, nil, "initial")
      step = Struct.new(:placement_policy, :details, :kind, :id)
        .new(Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE, {}, "prepare", nil)
      candidate = RunQueueResolver::Candidate.new(workflow: workflow, step: step, trigger_kind: "initial")
      queue_live = workers.any? { |worker| worker.live? && !worker.draining? && worker.resume? }
      allow(InstanceVersion).to receive(:worker_queue_live?).with("resume-affinity").and_return(queue_live)
      resolver = RunQueueResolver.new(run: candidate)
      allow(resolver).to receive(:required_capabilities).and_return({ "toolchain" => [ "x" ] })
      allow(resolver).to receive(:base_queue_name).and_return("runs")
      allow(resolver).to receive(:required_environment_checks).and_return([])
      allow(resolver).to receive(:live_worker_payloads).and_return(workers.select(&:live?).map(&:payload))

      decision = resolver.resolve
      actual = decision.blocked? ? "blocked" : (decision.sticky_resume ? "resume" : "base")

      expect(actual).to eq(example.fetch("route")), -> { "model divergence for #{example.inspect}" }
    end
  end
end
