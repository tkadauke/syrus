require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::RunLauncher, :monitors do
  include ActiveJob::TestHelper

  let(:monitor) { create_monitor_with_version }
  let(:launcher) { described_class.new }

  it "queues a run of the current version and offers it to a worker" do
    expect { @outcome = launcher.call(monitor, trigger: "schedule", target_revision: "abc123") }
      .to have_enqueued_job(Monitors::ExecuteRunJob)

    run = @outcome.value.run
    expect(@outcome).to be_ok
    expect(@outcome.value.skipped).to be(false)
    expect(run).to be_queued
    expect(run.trigger).to eq("schedule")
    expect(run.monitor_version).to eq(monitor.current_version)
    expect(run.target_revision).to eq("abc123")
  end

  it "records what the run needs from a worker" do
    step = health_step.merge("id" => "shot", "type" => "browser", "config" => { "actions" => {}, "timeout_ms" => 60_000 }, "assertions" => [])
    browser_monitor = create_monitor_with_version(name: "browse", definition: definition(step))

    run = launcher.call(browser_monitor, trigger: "manual").value.run

    expect(run.required_capabilities).to eq("runtime" => [ "browser" ])
  end

  it "needs a current version" do
    bare = Monitors::Monitor.create!(name: "bare", target: create_target(name: "bare-target"))

    expect(launcher.call(bare, trigger: "manual").codes).to eq([ :monitor_has_no_version ])
  end

  it "needs a known trigger, and a dry run is not launched for a monitor" do
    expect(launcher.call(monitor, trigger: "cron").codes).to eq([ :run_trigger_invalid ])
    expect(launcher.call(monitor, trigger: "dry_run").codes).to eq([ :run_trigger_invalid ])
  end

  it "can run a given version, and links a confirmation repeat to its run" do
    first = launcher.call(monitor, trigger: "manual", version: monitor.current_version).value.run
    first.record_cancellation!
    repeat = launcher.call(monitor, trigger: "confirmation_repeat", repeat_of: first)

    expect(first.monitor_version).to eq(monitor.current_version)
    expect(repeat.value.run.repeat_of_run).to eq(first)
  end

  describe "at most one run in flight" do
    it "skips a scheduled run that is due while one is in flight and counts the skip" do
      first = launcher.call(monitor, trigger: "schedule").value.run

      expect { @second = launcher.call(monitor, trigger: "schedule") }.not_to have_enqueued_job(Monitors::ExecuteRunJob)

      expect(@second).to be_ok
      expect(@second.value.skipped).to be(true)
      expect(@second.value.run).to eq(first)
      expect(monitor.reload.skipped_runs_count).to eq(1)
      expect(monitor.last_skipped_at).to be_present
      expect(Monitors::Run.where(monitor_id: monitor.id).count).to eq(1)
    end

    it "counts every skipped scheduled or deploy run" do
      launcher.call(monitor, trigger: "schedule")
      3.times { launcher.call(monitor, trigger: "deploy") }

      expect(monitor.reload.skipped_runs_count).to eq(3)
    end

    it "skips while the first run is running too" do
      first = launcher.call(monitor, trigger: "schedule").value.run
      first.begin_execution!

      expect(launcher.call(monitor, trigger: "schedule").value.skipped).to be(true)
    end

    it "refuses, without counting, a manual run in the way of one in flight" do
      first = launcher.call(monitor, trigger: "schedule").value.run

      outcome = launcher.call(monitor, trigger: "manual")

      expect(outcome.codes).to eq([ :run_in_flight ])
      expect(outcome.refusals.first.fields[:run_id]).to eq(first.id)
      expect(monitor.reload.skipped_runs_count).to eq(0)
    end

    it "starts again once the earlier run ended" do
      launcher.call(monitor, trigger: "schedule").value.run.record_cancellation!

      expect(launcher.call(monitor, trigger: "schedule").value.skipped).to be(false)
    end

    it "lets different monitors run side by side" do
      other = create_monitor_with_version(name: "other")
      launcher.call(monitor, trigger: "schedule")

      expect(launcher.call(other, trigger: "schedule").value.skipped).to be(false)
    end

    it "settles a race through the database when the pre-check saw no run" do
      winner = create_run(monitor)
      # Hide the competing row from reads while leaving its unique slot
      # occupied, just as it is when the other writer wins after the check.
      outcome = Monitors::Run.where.not(id: winner.id).scoping do
        launcher.call(monitor, trigger: "schedule")
      end

      expect(monitor.runs.reload).to contain_exactly(winner)
      expect(outcome.value.skipped).to be(true)
      expect(monitor.reload.skipped_runs_count).to eq(1)
    end
  end

  it "never creates a Job, Workflow, Step or Run of the core engine" do
    before = core_work_counts

    launcher.call(monitor, trigger: "schedule")
    launcher.call(monitor, trigger: "schedule")
    launcher.call(monitor, trigger: "manual")

    expect(core_work_counts).to eq(before)
  end
end
