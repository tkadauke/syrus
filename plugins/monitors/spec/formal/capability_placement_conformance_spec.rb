require "rails_helper"
require_relative "../support/monitor_definitions"
require_relative "../support/monitor_runs"

RSpec.describe "CapabilityPlacement model conformance", :monitors do
  include ActiveJob::TestHelper

  cases = FormalConformance.cases("capability_placement")
  queued_at = Time.zone.local(2027, 1, 4, 12, 0, 0)

  it "covers every disable state on capable and incapable workers" do
    expect(cases.size).to eq(3 * 2)
  end

  cases.each do |example|
    it "checks #{example['disable']} on a worker that #{example['worker_offers'] ? 'offers' : 'lacks'} browser" do
      disabled = example["disable"] != "enabled"
      browser_step = {
        "id" => "shot", "type" => "browser", "enabled" => !disabled,
        "config" => { "actions" => {}, "timeout_ms" => 60_000 }, "assertions" => []
      }
      if example["disable"] == "expires_between"
        browser_step["disabled_until"] = (queued_at + 5.minutes).iso8601
      end
      monitor = create_monitor_with_version(definition: definition(health_step, browser_step))
      queued_required = Monitors::RunCapabilities.required_for(monitor.current_version, now: queued_at)
      run = create_run(monitor, required_capabilities: queued_required, queued_at: queued_at)
      capabilities = example["worker_offers"] ? { "runtime" => [ "browser" ] } : {}
      channel = instance_double(Monitors::RunChannel, call: nil)
      allow(Monitors::RunChannel).to receive(:new).and_return(channel)

      queue_snapshot_accepts = Monitors::RunCapabilities.satisfied?(run.required_capabilities, capabilities)
      travel_to(queued_at + 6.minutes) do
        register_worker("placement-worker", capabilities: capabilities)
        Monitors::ExecuteRunJob.perform_now(run.id, hostname: "placement-worker")
      end

      expect(queue_snapshot_accepts).to eq(example["queue_snapshot_accepts"])
      if example["claim_accepts"]
        expect(channel).to have_received(:call)
      else
        expect(channel).not_to have_received(:call)
      end
      execution_safe = !Monitors::StepState.enabled?(browser_step, now: queued_at + 6.minutes) || example["worker_offers"]
      expect(execution_safe).to eq(example["execution_safe"])
    end
  end
end
