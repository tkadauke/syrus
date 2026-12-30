require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/monitor_process"

# Drives a fake definition through the real Node runner and the runner API.
RSpec.describe Monitors::RunChannel, :monitors do
  include MonitorProcess
  let(:executors) { File.expand_path("../../fixtures/runner_executors.mjs", __dir__) }

  def step(id, behavior, **extra)
    { "id" => id, "type" => "fake", "config" => { "behavior" => behavior }, "assertions" => [] }.merge(extra)
  end

  def run_for(*steps, teardown: [])
    monitor = create_monitor_with_version(definition: definition(*steps, teardown: teardown))
    create_run(monitor)
  end

  def drive(run, **options)
    described_class.new(run, worker_hostname: "worker-1", env: { "MONITORS_RUNNER_EXECUTORS" => executors }, **options).tap(&:call)
    run.reload
  end

  before { skip "node is not available" unless system("node --version", out: File::NULL, err: File::NULL) }

  it "executes a run start to finish and records a result per step" do
    run = drive(run_for(step("one", "pass"), step("two", "screenshot"), teardown: [ step("cleanup", "pass") ]))

    expect(run).to be_passed
    expect(run.worker_hostname).to eq("worker-1")
    expect(run.step_results.map { |result| [ result.phase, result.step_id, result.outcome ] })
      .to eq([ %w[steps one passed], %w[steps two passed], %w[teardown cleanup passed] ])
    expect(run.step_results.map(&:position)).to eq([ 0, 1, 2 ])
    expect(run.step_results.second.artifacts.first).to have_attributes(kind: "screenshot", payload_blob: "png-bytes", content_type: "image/png")
  end

  it "fails the run on a failing step, skips the rest and still runs teardown" do
    run = drive(run_for(step("one", "fail"), step("two", "pass"), teardown: [ step("cleanup", "pass") ]))

    expect(run).to be_failed
    results = run.step_results.index_by(&:step_id)
    expect(results["one"].outcome).to eq("assertion_failed")
    expect(results["one"].fields).to eq("assertion" => "status_ok", "expected" => 200, "actual" => 503, "observed_at" => "response")
    expect(results["two"].outcome).to eq("skipped")
    expect(results["two"].fields).to eq("reason" => "earlier_step_failed")
    expect(results["cleanup"].outcome).to eq("passed")
  end

  it "keeps failure evidence as redacted artifacts" do
    run = drive(run_for(step("one", "fail")))

    artifact = run.step_results.first.artifacts.first
    expect(artifact.kind).to eq("response_body")
    expect(artifact.content).to eq("upstream said: Bearer [REDACTED]")
  end

  it "skips a disabled step and runs it again once its disable expired" do
    disabled = step("off", "fail", "enabled" => false, "disabled_reason" => "flaky")
    expired = step("again", "pass", "enabled" => false, "disabled_reason" => "flaky", "disabled_until" => 1.day.ago.iso8601)
    run = drive(run_for(disabled, expired))

    expect(run).to be_passed
    expect(run.step_results.map { |result| [ result.step_id, result.outcome ] }).to eq([ %w[off skipped], %w[again passed] ])
    expect(run.step_results.first.fields).to eq("reason" => "step_disabled")
  end

  it "classifies a throwing step as a script error at its source" do
    run = drive(run_for(step("one", "throw")))

    expect(run).to be_failed
    result = run.step_results.first
    expect(result.outcome).to eq("script_error")
    expect(result.fields["error_class"]).to eq("TypeError")
    expect(result.fields["stack"]).to include("boom")
  end

  it "records setup_failed for a step type the runner cannot execute" do
    unknown = { "id" => "one", "type" => "not_a_step", "config" => {}, "assertions" => [] }
    run = drive(run_for(unknown))

    expect(run).to be_failed
    expect(run.step_results.first).to have_attributes(outcome: "setup_failed", fields: { "subject" => "step_type:not_a_step" })
  end

  it "interrupts before the next step result when cancellation is already requested" do
    run = run_for(step("one", "pass"), step("two", "pass"))
    run.update_columns(cancel_requested_at: Time.current)
    run.update_columns(state: "queued")

    drive(run)

    expect(run).to be_interrupted
    expect(run.interruption_reason).to eq("cancel_requested")
    expect(run.step_results).to be_empty
  end

  it "interrupts, and does not fail, a run whose runner dies without finishing" do
    run = drive(run_for(step("one", "exit")))

    expect(run).to be_interrupted
    expect(run.interruption_reason).to eq("runner_exited")
    expect(run.counts_as_failure?).to be(false)
  end

  it "interrupts a runner that stops reporting" do
    run = drive(run_for(step("one", "hang")), stall_seconds: 1)

    expect(run).to be_interrupted
    expect(run.interruption_reason).to eq("runner_stalled")
    expect(run.counts_as_failure?).to be(false)
  end

  # Regression: a valid operation may take longer than the channel's silence
  # threshold. The runner must distinguish that work from a dead process.
  it "keeps a long step alive with heartbeats" do
    run = drive(run_for(step("one", "delay", "config" => { "behavior" => "delay", "duration_ms" => 1_500 })),
      stall_seconds: 1)

    expect(run).to be_passed
    expect(run.interruption_reason).to be_nil
  end

  # A validated step can spend one full budget observing and another in each
  # script assertion, so heartbeats cannot expire after one field budget.
  it "keeps reporting across sequential step and assertion work" do
    budgeted = {
      "id" => "one", "type" => "wait", "config" => { "duration_ms" => 750 },
      "assertions" => [ {
        "id" => "slow", "type" => "script", "timeout_ms" => 1_000,
        "source" => "export default async (ctx: ScriptAssertionContext) => { await ctx.sleep(750); };"
      } ], "extracts" => []
    }
    run = drive(run_for(budgeted), stall_seconds: 1)

    expect(run).to be_passed
    expect(run.interruption_reason).to be_nil
  end

  it "interrupts the run when the worker is stopped under it" do
    run = run_for(step("one", "pass"))
    channel = described_class.new(run, worker_hostname: "worker-1", env: { "MONITORS_RUNNER_EXECUTORS" => executors })
    stub_monitor_process { raise SignalException, "TERM" }

    expect { channel.call }.to raise_error(SignalException)
    expect(run.reload).to be_interrupted
    expect(run.interruption_reason).to eq("worker_lost")
  end

  it "answers only the runner operations" do
    run = run_for(step("one", "pass"))
    channel = described_class.new(run, worker_hostname: "worker-1")

    replies = []
    stub_monitor_process do |options|
      File.open(options.fetch(:env).fetch("MONITOR_IN"), "r") do |input|
        [ { id: 9, op: "destroy_everything", args: {} }, { id: 10, op: "start", args: { run_id: 99 } } ].each do |request|
          options.fetch(:on_output_line).call(request.to_json)
          expect(input.wait_readable(60)).to be_truthy, "no channel reply for #{request[:op]}"
          replies << JSON.parse(input.gets, symbolize_names: true)
        end
        expect(run.reload).to be_queued
      end
    end

    channel.call

    expect(replies.first).to eq(id: 9, ok: false, refusals: [ { code: "operation_unknown", path: [], fields: { operation: "destroy_everything" } } ])
    expect(replies.second).to include(id: 10, ok: false)
    expect(run.reload.started_at).to be_nil
  end

  it "never creates a Job, Workflow, Step or Run of the core engine" do
    run = run_for(step("one", "pass"))
    before = core_work_counts

    drive(run)

    expect(core_work_counts).to eq(before)
  end
end
