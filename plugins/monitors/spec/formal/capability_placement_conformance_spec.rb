require "rails_helper"
require "open3"
require_relative "../support/monitor_definitions"
require_relative "../support/monitor_runs"
require_relative "../support/monitor_process"

RSpec.describe "CapabilityPlacement model conformance", :monitors do
  include MonitorProcess
  include ActiveJob::TestHelper

  cases = FormalConformance.cases("capability_placement")
  queued_at = Time.zone.local(2027, 1, 4, 12, 0, 0)
  claimed_at = queued_at + 5.minutes
  executed_at = queued_at + 10.minutes

  it "covers every disable state on capable and incapable workers" do
    states = %w[permanent enabled_at_queue expires_before_claim expires_after_claim]
    expect(cases.map { |item| item.values_at("disable", "worker_offers") }).to include(*states.product([ true, false ]))
  end

  cases.each do |example|
    it "checks #{example['disable']} on a worker that #{example['worker_offers'] ? 'offers' : 'lacks'} browser" do
      disabled = example["disable"] != "enabled_at_queue"
      browser_step = {
        "id" => "shot", "type" => "browser", "enabled" => !disabled,
        "config" => { "actions" => {}, "timeout_ms" => 60_000 }, "assertions" => []
      }
      case example["disable"]
      when "expires_before_claim"
        browser_step["disabled_until"] = (queued_at + 3.minutes).iso8601
      when "expires_after_claim"
        browser_step["disabled_until"] = (queued_at + 7.minutes).iso8601
      end
      monitor = create_monitor_with_version(definition: definition(health_step, browser_step))
      queued_required = Monitors::RunCapabilities.required_for(monitor.current_version, now: queued_at)
      run = create_run(monitor, required_capabilities: queued_required, queued_at: queued_at)
      capabilities = example["worker_offers"] ? { "runtime" => [ "browser" ] } : {}
      stub_monitor_process { |options| start_monitor_process(options) }

      enabled_at_queue = Monitors::StepState.enabled?(browser_step, now: queued_at)
      enabled_at_claim = Monitors::StepState.enabled?(browser_step, now: claimed_at)
      queue_snapshot_accepts = Monitors::RunCapabilities.satisfied?(enabled_at_queue ? { "runtime" => [ "browser" ] } : {}, capabilities)
      claim_time_accepts = Monitors::RunCapabilities.satisfied?(enabled_at_claim ? { "runtime" => [ "browser" ] } : {}, capabilities)
      fixed_required = Monitors::RunCapabilities.required_for(run.execution_version, now: claimed_at)
      fixed_claim_accepts = Monitors::RunCapabilities.satisfied?(fixed_required, capabilities)
      travel_to(claimed_at) do
        register_worker("placement-worker", capabilities: capabilities)
        Monitors::ExecuteRunJob.perform_now(run.id, hostname: "placement-worker")
      end

      expect(queue_snapshot_accepts).to eq(example["queue_snapshot_accepts"])
      expect(claim_time_accepts).to eq(example["claim_time_accepts"])
      expect(fixed_claim_accepts).to eq(example["fixed_claim_accepts"])
      if example["fixed_claim_accepts"]
        expect(run.reload).to have_attributes(worker_hostname: "placement-worker", started_at: claimed_at, interruption_reason: "runner_exited")
      else
        expect(run.reload).to have_attributes(state: "queued", worker_hostname: nil, started_at: nil)
      end
      runner_input = JSON.generate(step: browser_step, now: executed_at.iso8601)
      runner_path = File.expand_path("../fixtures/capability_placement_case.mjs", __dir__)
      runner_output, runner_error, runner_status = Open3.capture3("node", runner_path, stdin_data: runner_input)
      expect(runner_status).to be_success, runner_error
      execution_enabled = JSON.parse(runner_output).fetch("execution_enabled")
      expect(execution_enabled).to eq(example["execution_enabled"])
      execution_safe = !execution_enabled || example["worker_offers"]
      expect(execution_safe).to eq(example["execution_safe"])
    end
  end
end
