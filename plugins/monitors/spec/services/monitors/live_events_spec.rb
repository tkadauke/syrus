require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::LiveEvents, :monitors do
  include ActionCable::TestHelper

  let(:monitor) { create_monitor_with_version(definition: definition(health_step("id" => "one"), health_step("id" => "two"))) }

  def streamed(stream)
    broadcasts(stream).map { |message| JSON.parse(message) }
  end

  it "broadcasts the run when it is queued and as it changes state" do
    run = create_run(monitor)
    expect(streamed(described_class::IN_FLIGHT_STREAM).last).to include("type" => "run")
    expect(streamed(described_class::IN_FLIGHT_STREAM).last.dig("run", "state")).to eq("queued")

    run.begin_execution!

    latest = streamed(described_class.run_stream(run.id)).last
    expect(latest.dig("run", "state")).to eq("running")
    expect(latest.dig("run", "current_step")).to include("id" => "one", "number" => 1)
  end

  it "broadcasts each recorded step with the run's next step" do
    run = create_run(monitor, state: "running")
    clear_messages(described_class::IN_FLIGHT_STREAM)

    run.step_results.create!(step_id: "one", phase: "steps", position: 0, outcome: "passed", fields: {}, duration_ms: 20)

    step_event = streamed(described_class.run_stream(run.id)).find { |message| message["type"] == "step" }
    expect(step_event).to include("run_id" => run.id)
    expect(step_event.fetch("step")).to include("step_id" => "one", "outcome" => "passed", "duration_ms" => 20)
    in_flight = streamed(described_class::IN_FLIGHT_STREAM).last
    expect(in_flight.dig("run", "current_step", "id")).to eq("two")
    expect(in_flight.dig("run", "steps_done")).to eq(1)
  end

  it "broadcasts the end of a run so a view can drop it" do
    run = create_run(monitor, state: "running")
    run.step_results.create!(step_id: "one", phase: "steps", position: 0, outcome: "passed", fields: {}, duration_ms: 1)
    run.step_results.create!(step_id: "two", phase: "steps", position: 1, outcome: "passed", fields: {}, duration_ms: 1)

    run.record_pass!

    expect(streamed(described_class::IN_FLIGHT_STREAM).last.dig("run", "state")).to eq("passed")
  end

  it "does not fail a run when the cable is broken" do
    allow(ActionCable.server).to receive(:broadcast).and_raise(StandardError, "cable down")

    expect { create_run(monitor, state: "running") }.not_to raise_error
  end

  def clear_messages(stream) = ActionCable.server.pubsub.clear
end
