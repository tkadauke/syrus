require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::Interruption, :monitors do
  let(:monitor) { create_monitor_with_version }

  describe ".interrupt!" do
    it "interrupts a running run with a reason and frees the monitor" do
      run = create_run(monitor, state: "running")

      expect(described_class.interrupt!(run, reason: "worker_lost")).to be(true)
      expect(run.reload).to be_interrupted
      expect(run.interruption_reason).to eq("worker_lost")
      expect(run.finished_at).to be_present
      expect(run.in_flight_monitor_id).to be_nil
    end

    it "leaves a run that already ended alone" do
      run = create_run(monitor, state: "passed")

      expect(described_class.interrupt!(run, reason: "worker_lost")).to be(false)
      expect(run.reload).to be_passed
    end
  end

  describe ".sweep!" do
    it "interrupts running runs whose worker is gone" do
      register_worker("alive")
      gone = create_run(monitor, state: "running", worker_hostname: "gone")
      alive = create_run(create_monitor_with_version(name: "other"), state: "running", worker_hostname: "alive")

      expect(described_class.sweep!).to eq([ gone ])
      expect(gone.reload).to be_interrupted
      expect(gone.interruption_reason).to eq("worker_lost")
      expect(alive.reload).to be_running
    end

    it "interrupts running runs when no worker is live" do
      run = create_run(monitor, state: "running", worker_hostname: "gone")

      expect(described_class.sweep!).to eq([ run ])
    end

    it "interrupts a running run with no recorded worker" do
      register_worker("alive")
      run = create_run(monitor, state: "running", worker_hostname: nil)

      expect(described_class.sweep!).to eq([ run ])
      expect(run.reload.interruption_reason).to eq("worker_lost")
    end

    it "treats a worker whose heartbeat went stale as gone" do
      register_worker("quiet").update_columns(last_heartbeat_at: 1.hour.ago)
      run = create_run(monitor, state: "running", worker_hostname: "quiet")

      described_class.sweep!

      expect(run.reload).to be_interrupted
    end

    it "interrupts a run whose runner stopped reporting on a live worker" do
      register_worker("alive")
      run = create_run(monitor, state: "running", worker_hostname: "alive")
      run.update_columns(last_heartbeat_at: 1.hour.ago)

      described_class.sweep!

      expect(run.reload).to be_interrupted
      expect(run.interruption_reason).to eq("runner_stalled")
    end

    it "interrupts a queued run no capable worker took in time" do
      register_worker("plain")
      run = create_run(monitor, required_capabilities: { "feature" => [ "browser" ] })
      run.update_columns(queued_at: 1.hour.ago)

      described_class.sweep!

      expect(run.reload).to be_interrupted
      expect(run.interruption_reason).to eq("no_capable_worker")
    end

    it "calls a queued run nobody picked up not dispatched when a capable worker exists" do
      register_worker("capable", capabilities: { "feature" => [ "browser" ] })
      run = create_run(monitor, required_capabilities: { "feature" => [ "browser" ] })
      run.update_columns(queued_at: 1.hour.ago)

      described_class.sweep!

      expect(run.reload.interruption_reason).to eq("not_dispatched")
    end

    it "never interrupts a fresh queued run or ended runs" do
      queued = create_run(monitor)
      ended = create_run(create_monitor_with_version(name: "done"), state: "failed", worker_hostname: "gone")

      expect(described_class.sweep!).to eq([])
      expect(queued.reload).to be_queued
      expect(ended.reload).to be_failed
    end

    it "never counts what it interrupts as a failure" do
      run = create_run(monitor, state: "running", worker_hostname: "gone")

      described_class.sweep!

      expect(Monitors::Run.failures).to be_empty
      expect(run.reload.counts_as_failure?).to be(false)
    end
  end

  describe ".worker_restarted!" do
    it "interrupts what the restarted worker was running, and only that" do
      mine = create_run(monitor, state: "running", worker_hostname: "w1")
      other = create_run(create_monitor_with_version(name: "other"), state: "running", worker_hostname: "w2")

      expect(described_class.worker_restarted!("w1")).to eq([ mine ])
      expect(other.reload).to be_running
    end
  end
end
