require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/monitor_ui"

RSpec.describe Monitors::RunProgress, :monitors do
  let(:now) { Time.current }
  let(:steps) do
    [
      health_step("id" => "one", "config" => { "method" => "GET", "path" => "/a", "timeout_ms" => 1_000 }),
      { "id" => "pause", "type" => "wait", "config" => { "duration_ms" => 2_000 }, "assertions" => [] },
      health_step("id" => "three", "config" => { "method" => "GET", "path" => "/c", "timeout_ms" => 4_000 })
    ]
  end
  let(:teardown) { [ health_step("id" => "cleanup", "config" => { "method" => "GET", "path" => "/x", "timeout_ms" => 500 }) ] }
  let(:monitor) { create_monitor_with_version(definition: definition(*steps, teardown: teardown)) }
  let(:run) { create_run(monitor, state: "running").tap { |created| created.update_columns(started_at: now - 10) } }

  def progress = described_class.new(run.reload, now: now)

  it "sums the deadlines of the steps that will run, a wait counting how long it waits" do
    expect(progress.deadline_ms).to eq(1_000 + 2_000 + 4_000 + 500)
    expect(progress.total_steps).to eq(4)
  end

  it "leaves out a disabled step" do
    disabled = steps.dup
    disabled[2] = steps[2].merge("enabled" => false, "disabled_reason" => "off")
    skipping = create_monitor_with_version(name: "skipping", definition: definition(*disabled, teardown: teardown))
    other_run = create_run(skipping, state: "running")

    other = described_class.new(other_run, now: now)

    expect(other.total_steps).to eq(3)
    expect(other.deadline_ms).to eq(3_500)
  end

  it "is on the first step without a result, then on teardown" do
    expect(progress.current).to have_attributes(step_id: "one", phase: "steps", position: 0, deadline_ms: 1_000)

    record_result(run, "one", position: 0)
    expect(progress.current).to have_attributes(step_id: "pause", position: 1, deadline_ms: 2_000)
    expect(progress.completed_steps).to eq(1)

    record_result(run, "pause", position: 1)
    record_result(run, "three", position: 2)
    expect(progress.current).to have_attributes(step_id: "cleanup", phase: "teardown", position: 0)

    record_result(run, "cleanup", phase: "teardown")
    expect(progress.current).to be_nil
    expect(progress.completed_steps).to eq(4)
  end

  it "has no current step before the run starts or after it ends" do
    expect(described_class.new(create_run(create_monitor_with_version(name: "q")), now: now).current).to be_nil

    run.update_columns(state: "passed", finished_at: now)
    expect(progress.current).to be_nil
  end

  it "measures the step's elapsed time from the end of the previous step" do
    result = record_result(run, "one", position: 0, duration_ms: 3_000)
    result.update_columns(started_at: now - 8)

    expect(progress.current.elapsed_ms).to be_between(4_900, 5_100)
  end

  it "measures elapsed time from the start, and to the end for a finished run" do
    expect(progress.elapsed_ms).to be_between(9_900, 10_100)

    run.update_columns(state: "failed", finished_at: now - 4)
    expect(progress.elapsed_ms).to be_between(5_900, 6_100)
  end
end
