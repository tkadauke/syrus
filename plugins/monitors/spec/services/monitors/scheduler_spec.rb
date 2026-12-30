require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::Scheduler, :monitors do
  include ActiveJob::TestHelper

  let(:now) { Time.zone.local(2027, 1, 4, 12, 0, 0) }
  let(:scheduler) { described_class.new }
  let!(:monitor) { create_monitor_with_version.tap { |created| created.update!(interval_minutes: 5) } }

  before { travel_to(now) }
  after { travel_back }

  def tick(at = Time.current) = scheduler.call(now: at)

  def scheduled_runs(of = monitor) = Monitors::Run.where(monitor_id: of.id, trigger: "schedule")

  it "starts a run for a monitor that has never run" do
    expect { @tick = tick }.to have_enqueued_job(Monitors::ExecuteRunJob)

    expect(@tick.started).to eq(1)
    expect(scheduled_runs(monitor).count).to eq(1)
    expect(scheduled_runs(monitor).first).to be_queued
  end

  it "starts a run once its interval has passed since the last scheduled run" do
    create_run(monitor, state: "passed", trigger: "schedule", queued_at: 5.minutes.ago)

    expect(tick.started).to eq(1)
    expect(scheduled_runs.count).to eq(2)
  end

  it "does not load each monitor's version separately" do
    version_reads = lambda do
      queries = []
      counter = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/SELECT.*monitors_monitor_versions/i) }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { tick }
      queries
    end

    one = version_reads.call
    expect(scheduled_runs.sole).to be_queued
    extras = Array.new(5) { create_monitor_with_version }
    many = version_reads.call
    extras.each { |extra| expect(scheduled_runs(extra).sole).to be_queued }
    expect(many.size).to be <= one.size, many.join("\n")
  end

  it "does not start a run before the interval has passed" do
    create_run(monitor, state: "passed", trigger: "schedule", queued_at: 4.minutes.ago)

    expect(tick.started).to eq(0)
    expect(scheduled_runs.count).to eq(1)
  end

  it "treats a tick that lands a few seconds early as due" do
    create_run(monitor, state: "passed", trigger: "schedule", queued_at: 5.minutes.ago + 5.seconds)

    expect(tick.started).to eq(1)
  end

  it "starts a run on every fifth minute as time passes and none in between" do
    starts = (0..11).map do |minute|
      travel_to(now + minute.minutes)
      started = tick.started
      # The run ends before the next tick.
      scheduled_runs.in_flight.each { |run| run.update_columns(state: "passed", in_flight_monitor_id: nil) }
      started
    end

    expect(starts).to eq([ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0 ])
  end

  it "is not moved by a manual run" do
    create_run(monitor, state: "passed", trigger: "schedule", queued_at: 6.minutes.ago)
    create_run(monitor, state: "passed", trigger: "manual", queued_at: 1.minute.ago)

    expect(tick.started).to eq(1)
  end

  it "starts exactly one run for each due monitor and none for the others" do
    other = create_monitor_with_version(name: "other")
    other.update!(interval_minutes: 10)
    create_run(other, state: "passed", trigger: "schedule", queued_at: 6.minutes.ago)

    result = tick

    expect(result.started).to eq(1)
    expect(scheduled_runs(monitor).count).to eq(1)
    expect(scheduled_runs(other).count).to eq(1)
  end

  describe "a disabled monitor" do
    it "is not started" do
      monitor.update!(enabled: false, disabled_reason: "maintenance")

      expect(tick.started).to eq(0)
      expect(scheduled_runs.count).to eq(0)
    end

    it "is not started before its disable expires" do
      monitor.update!(enabled: false, disabled_reason: "maintenance", disabled_until: 10.minutes.from_now)

      expect(tick.started).to eq(0)
      expect(monitor.reload.enabled).to be(false)
    end

    it "is turned back on and started once its disable expires" do
      monitor.update!(enabled: false, disabled_reason: "maintenance", disabled_until: 2.minutes.from_now)

      travel_to(now + 3.minutes)
      result = tick

      expect(result.reenabled).to eq(1)
      expect(result.started).to eq(1)
      expect(monitor.reload.read_attribute(:enabled)).to be(true)
      expect(monitor.disabled_reason).to be_nil
      expect(monitor.disabled_until).to be_nil
    end
  end

  describe "a monitor with a run in flight" do
    %w[queued running].each do |state|
      it "skips a due run while a #{state} run is in flight and counts it" do
        create_run(monitor, state: state, trigger: "schedule", queued_at: 20.minutes.ago)

        result = tick

        expect(result.started).to eq(0)
        expect(result.skipped).to eq(1)
        expect(scheduled_runs.count).to eq(1)
        expect(monitor.reload.skipped_runs_count).to eq(1)
        expect(monitor.last_skipped_at).to be_within(1.second).of(now)
      end
    end

    it "counts a run that stays in flight once per interval, not on every tick" do
      create_run(monitor, state: "running", trigger: "schedule", queued_at: 20.minutes.ago)

      3.times do |minute|
        travel_to(now + minute.minutes)
        tick
      end

      expect(monitor.reload.skipped_runs_count).to eq(1)

      travel_to(now + 6.minutes)
      tick

      expect(monitor.reload.skipped_runs_count).to eq(2)
    end
  end

  it "ignores a monitor with no current version" do
    bare = Monitors::Monitor.create!(name: "bare", target: create_target(name: "bare-target"))

    expect(tick.started).to eq(1)
    expect(Monitors::Run.where(monitor_id: bare.id)).to be_empty
  end

  it "keeps going when one monitor cannot be launched" do
    broken = create_monitor_with_version(name: "broken")
    launcher = Monitors::RunLauncher.new
    launch = lambda do |candidate, **args|
      raise "boom" if candidate.id == broken.id

      launcher.call(candidate, **args)
    end

    result = described_class.new(launcher: launch).call

    expect(result.started).to eq(1)
    expect(scheduled_runs(monitor).count).to eq(1)
  end

  it "never creates a Job, Workflow, Step or Run of the core engine" do
    expect { tick }.not_to change { core_work_counts }
  end

  describe "an http monitor of a version endpoint every 5 minutes against a stubbed target" do
    require_relative "../../support/http_stub"

    let(:stub) { HttpStub.new { |_request| [ 200, { "content-type" => "application/json" }, { version: "1.2.3" } ] } }
    let(:target) { create_target(name: "version-target", base_url: stub.base_url, allowed_hosts: [], credential_refs: []) }
    let(:version_step) do
      { "id" => "version", "type" => "http", "config" => { "method" => "GET", "path" => "/version", "timeout_ms" => 5_000 },
        "assertions" => [ { "id" => "ok", "type" => "status", "op" => "equals", "value" => 200 } ], "extracts" => [] }
    end

    before { skip "node is not available" unless system("node --version", out: File::NULL, err: File::NULL) }
    after { stub.stop }

    it "runs it every fifth minute and records each run as passed" do
      version_monitor = create_monitor_with_version(name: "version", target: target, definition: definition(version_step))
      version_monitor.update!(interval_minutes: 5)

      [ 0, 1, 5, 6, 10 ].each do |minute|
        travel_to(now + minute.minutes)
        tick
        Monitors::Run.in_flight.where(monitor_id: version_monitor.id).each do |run|
          Monitors::RunChannel.new(run, worker_hostname: "worker-1").call
        end
      end

      runs = Monitors::Run.where(monitor_id: version_monitor.id).order(:queued_at)
      expect(runs.map(&:state)).to eq(%w[passed passed passed])
      expect(runs.map(&:queued_at).map(&:to_i)).to eq([ 0, 5, 10 ].map { |minute| (now + minute.minutes).to_i })
      expect(stub.requests.map(&:path)).to eq(%w[/version /version /version])
    end
  end
end
