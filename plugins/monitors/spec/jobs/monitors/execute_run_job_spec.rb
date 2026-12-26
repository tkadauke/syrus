require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::ExecuteRunJob, :monitors do
  include ActiveJob::TestHelper

  let(:monitor) { create_monitor_with_version }
  let(:run) { create_run(monitor) }
  let(:channel) { instance_double(Monitors::RunChannel, call: nil) }

  before do
    allow(Monitors::RunChannel).to receive(:new).and_return(channel)
    register_worker("worker-1")
  end

  def perform(run) = described_class.perform_now(run.id, hostname: "worker-1")

  def browser_step
    { "id" => "shot", "type" => "browser", "config" => { "actions" => {}, "timeout_ms" => 60_000 }, "assertions" => [] }
  end

  it "runs on the runs queue" do
    expect(described_class.new.queue_name).to eq("runs")
  end

  it "hands a queued run to the runner on a worker that can take it" do
    perform(run)

    expect(Monitors::RunChannel).to have_received(:new).with(run, worker_hostname: "worker-1")
    expect(channel).to have_received(:call)
  end

  it "ignores a run that is gone or no longer queued" do
    run.begin_execution!

    perform(run)
    described_class.perform_now(0, hostname: "worker-1")

    expect(channel).not_to have_received(:call)
  end

  it "offers the run again when this worker lacks a needed capability" do
    needy_monitor = create_monitor_with_version(name: "needy", definition: definition(health_step, browser_step))
    needy = create_run(needy_monitor, required_capabilities: { "runtime" => [ "browser" ] })

    expect { perform(needy) }.to have_enqueued_job(described_class).with(needy.id)
    expect(channel).not_to have_received(:call)
    expect(needy.reload).to be_queued
  end

  it "runs a run on a worker that has the capability" do
    InstanceVersion.where(hostname: "worker-1").update_all(capabilities: { "runtime" => [ "browser" ] }.to_json)
    needy_monitor = create_monitor_with_version(name: "needy", definition: definition(health_step, browser_step))
    needy = create_run(needy_monitor, required_capabilities: { "runtime" => [ "browser" ] })

    perform(needy)

    expect(channel).to have_received(:call)
  end

  it "rechecks capabilities when a temporary disable expires before execution" do
    queued_at = Time.zone.local(2027, 1, 4, 12, 0, 0)
    browser_step = {
      "id" => "shot", "type" => "browser", "enabled" => false,
      "disabled_until" => (queued_at + 5.minutes).iso8601,
      "config" => { "actions" => {}, "timeout_ms" => 60_000 }, "assertions" => []
    }
    monitor = create_monitor_with_version(definition: definition(health_step, browser_step))
    needy = create_run(monitor, required_capabilities: {}, queued_at: queued_at)

    travel_to(queued_at + 6.minutes) do
      expect { perform(needy) }.to have_enqueued_job(described_class).with(needy.id)
    end

    expect(channel).not_to have_received(:call)
    expect(needy.reload).to be_queued
  end

  it "reserves capabilities when a temporary disable expires after the worker claim" do
    claimed_at = Time.zone.local(2027, 1, 4, 12, 0, 0)
    browser_step = {
      "id" => "shot", "type" => "browser", "enabled" => false,
      "disabled_until" => (claimed_at + 1.second).iso8601,
      "config" => { "actions" => {}, "timeout_ms" => 60_000 }, "assertions" => []
    }
    monitor = create_monitor_with_version(definition: definition(health_step, browser_step))
    needy = create_run(monitor, required_capabilities: {}, queued_at: claimed_at - 1.minute)

    travel_to(claimed_at) do
      expect { perform(needy) }.to have_enqueued_job(described_class).with(needy.id)
    end

    expect(channel).not_to have_received(:call)
    expect(needy.reload).to be_queued
  end

  describe "the runner pool" do
    def configure_pool(size)
      record = Syrus::Host::PluginRecords.ensure!("monitors")
      record.update!(config: record.config.to_h.merge("settings" => { "runner_pool_size" => size }))
    end

    it "defaults to two runs per worker" do
      expect(Monitors::RunSettings.pool_size).to eq(2)
    end

    it "is an instance setting" do
      configure_pool(5)

      expect(Monitors::RunSettings.pool_size).to eq(5)
    end

    it "waits for a free slot when the worker is running as many runs as the pool allows" do
      configure_pool(1)
      create_run(create_monitor_with_version(name: "busy"), state: "running", worker_hostname: "worker-1")

      expect { perform(run) }.to have_enqueued_job(described_class).with(run.id)
      expect(channel).not_to have_received(:call)
    end

    it "does not count runs on other workers against this one" do
      configure_pool(1)
      create_run(create_monitor_with_version(name: "elsewhere"), state: "running", worker_hostname: "worker-2")
      register_worker("worker-2")

      perform(run)

      expect(channel).to have_received(:call)
    end

    it "counts a claimed queued run against the pool so concurrent claims cannot exceed it" do
      configure_pool(1)
      other = create_run(create_monitor_with_version(name: "claimed"))
      other.update_columns(worker_hostname: "worker-1")

      expect { perform(run) }.to have_enqueued_job(described_class).with(run.id)
      expect(run.reload.worker_hostname).to be_nil
      expect(channel).not_to have_received(:call)
    end

    it "claims the slot for the run before handing it to the runner" do
      configure_pool(1)

      perform(run)

      expect(run.reload.worker_hostname).to eq("worker-1")
    end

    it "takes a slot again once a run ended" do
      configure_pool(1)
      create_run(create_monitor_with_version(name: "done"), state: "passed", worker_hostname: "worker-1")

      perform(run)

      expect(channel).to have_received(:call)
    end
  end

  it "does not start a run the sweep just interrupted" do
    run.update_columns(queued_at: 1.hour.ago)

    perform(run)

    expect(run.reload).to be_interrupted
    expect(channel).not_to have_received(:call)
  end
end
