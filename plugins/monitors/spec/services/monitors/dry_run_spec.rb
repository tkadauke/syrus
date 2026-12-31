require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/http_stub"

# Dry runs, the rule that a save needs a passing one, and run now, all through
# the rule service with the real dry-run rule.
RSpec.describe Monitors::RuleService, :monitors do
  include ActiveJob::TestHelper

  let(:target) { create_target }
  let_it_be(:actor) { Factories.user }
  let(:rules) { described_class.new(credential_lookup: found_credentials) }
  let(:candidate) { definition }
  let(:other_definition) { definition(health_step("assertions" => health_step["assertions"] + [ { "id" => "extra", "type" => "body_contains", "value" => "ok" } ])) }

  # A dry run in `state`, recorded for `definition` as the rule service does.
  def dry_run_in(state, definition = candidate, on: target)
    run = rules.dry_run(definition, target: on).value
    run.update_columns(state: state, in_flight_monitor_id: nil, finished_at: (Time.current if Monitors::Run::TERMINAL_STATES.include?(state)))
    if state == "passed"
      run.dry_run_definition.slice("steps", "teardown").each do |phase, steps|
        steps.each_with_index do |step, position|
          next unless Monitors::StepState.enabled?(step, now: run.finished_at)

          run.step_results.create!(step_id: step["id"], phase: phase, position: position, outcome: "passed", fields: {}, duration_ms: 1)
        end
      end
    end
    run
  end

  # The definition as the rule service saves and dry-runs it, with defaults.
  def normalized(definition, on: target) = rules.validate_definition(definition, target: on).value.definition

  def save(definition = candidate, on: target) = rules.create_monitor(name: "health", target: on, definition: definition, actor: actor)

  describe "a dry run" do
    it "queues a run of the unsaved definition against the target and creates no version" do
      versions = Monitors::MonitorVersion.count
      monitors = Monitors::Monitor.count
      expect { @result = rules.dry_run(candidate, target: target) }.to have_enqueued_job(Monitors::ExecuteRunJob)
      expect(Monitors::MonitorVersion.count).to eq(versions)
      expect(Monitors::Monitor.count).to eq(monitors)

      run = @result.value
      expect(@result).to be_ok
      expect(run).to be_dry_run
      expect(run).to be_queued
      expect(run.monitor).to be_nil
      expect(run.monitor_version).to be_nil
      expect(run.target).to eq(target)
      expect(run.dry_run_definition).to eq(normalized(candidate))
      expect(run.definition_digest).to eq(Monitors::DefinitionDigest.of(normalized(candidate)))
    end

    it "is refused with typed reasons, and queues nothing, when the definition is invalid" do
      result = nil
      expect { result = rules.dry_run({ "steps" => [] }, target: target) }.not_to change(Monitors::Run, :count)

      expect(result).not_to be_ok
      expect(result.codes).to include(:steps_empty)
    end

    it "stays out of a monitor's history and takes no monitor's in-flight slot" do
      monitor = create_monitor_with_version(target: target)
      run = rules.dry_run(candidate, target: target).value

      expect(monitor.runs).to be_empty
      expect(Monitors::Run.history).not_to include(run)
      expect(Monitors::Run.dry_runs).to contain_exactly(run)
      expect(run.in_flight_monitor_id).to be_nil
      expect(Monitors::RunLauncher.new.call(monitor, trigger: "manual")).to be_ok
    end

    it "does not count towards a monitor's skipped runs or a run in flight" do
      monitor = create_monitor_with_version(target: target)
      create_run(monitor, state: "running")

      expect(rules.dry_run(candidate, target: target)).to be_ok
      expect(monitor.reload.skipped_runs_count).to eq(0)
    end

    it "creates no Job, Workflow, Step or Run of the core engine" do
      expect { rules.dry_run(candidate, target: target) }.not_to change { core_work_counts }
    end

    describe "executed by the runner" do
      let(:stub) { HttpStub.new { |_request| [ 200, { "content-type" => "application/json" }, { state: "ok" } ] } }
      let(:live_target) { create_target(name: "live", base_url: stub.base_url, allowed_hosts: [], credential_refs: []) }
      let(:version_step) do
        { "id" => "version", "type" => "http", "config" => { "method" => "GET", "path" => "/version", "timeout_ms" => 5_000 },
          "assertions" => [ { "id" => "ok", "type" => "status", "op" => "equals", "value" => 200 } ], "extracts" => [] }
      end

      before { skip "node is not available" unless system("node --version", out: File::NULL, err: File::NULL) }
      after { stub.stop }

      it "records its step results on the dry-run record and passes, which lets the definition be saved" do
        definition = definition(version_step)
        run = rules.dry_run(definition, target: live_target).value

        Monitors::RunChannel.new(run, worker_hostname: "worker-1").call

        expect(run.reload).to be_passed
        expect(run.step_results.map { |result| [ result.step_id, result.outcome ] }).to eq([ [ "version", "passed" ] ])
        expect(stub.requests.size).to eq(1)

        saved = save(definition, on: live_target)

        expect(saved).to be_ok
        expect(saved.value.version.definition).to eq(normalized(definition, on: live_target))
        expect(Monitors::MonitorVersion.count).to eq(1)
        expect(Monitors::Run.history).to be_empty
      end

      it "fails on a failing definition, and that definition cannot be saved" do
        failing = definition(version_step.merge("assertions" => [ { "id" => "ok", "type" => "status", "op" => "equals", "value" => 500 } ]))
        run = rules.dry_run(failing, target: live_target).value

        Monitors::RunChannel.new(run, worker_hostname: "worker-1").call

        expect(run.reload).to be_failed
        expect(save(failing, on: live_target).refusals.map(&:to_h)).to eq([ { code: :dry_run_required, path: [], fields: { latest: "failed" } } ])
      end
    end
  end

  describe "saving a version" do
    it "requires a passing dry run of the exact path rendered from a template" do
      source = definition
      source["steps"].first["config"]["path"] = "/{{endpoint}}"
      template = rules.create_template(name: "Endpoint", definition: source, variable_names: [ "endpoint" ]).value.template
      attributes = { name: "Health", target: target, template: template }

      dry_run_in("passed", definition)

      other = rules.create_monitor_from_template(**attributes, variables: { "endpoint" => "status" })
      expect(other.codes).to eq([ :dry_run_required ])
      expect(Monitors::Monitor.count).to eq(0)

      result = rules.create_monitor_from_template(**attributes, variables: { "endpoint" => "health" })
      expect(result).to be_ok
      expect(result.value.version.definition).to eq(normalized(definition))
    end

    it "is refused without a dry run" do
      result = save

      expect(result.refusals.map(&:to_h)).to eq([ { code: :dry_run_required, path: [], fields: { latest: "none" } } ])
      expect(Monitors::Monitor.count).to eq(0)
      expect(Monitors::MonitorVersion.count).to eq(0)
    end

    it "is refused while the dry run has not finished" do
      dry_run_in("queued")

      expect(save.refusals.first.fields).to eq(latest: "queued")
      dry_run_in("running")
      expect(save.refusals.first.fields).to eq(latest: "running")
    end

    it "is refused after a failed, cancelled or interrupted dry run" do
      %w[failed cancelled interrupted].each do |state|
        dry_run_in(state)

        expect(save.refusals.first.fields).to eq(latest: state)
      end
    end

    it "is accepted after a passing dry run of that exact definition" do
      dry_run_in("passed")

      result = save

      expect(result).to be_ok
      expect(result.value.version.definition).to eq(normalized(candidate))
    end

    it "is refused when a passing dry run omitted an enabled step" do
      run = dry_run_in("passed")
      run.step_results.delete_all

      expect(save.codes).to eq([ :dry_run_required ])
    end

    it "loads step results in a constant number of queries" do
      dry_run_in("passed")
      small = step_result_query_count { Monitors::DryRunProof.call(target: target, definition: normalized(candidate)) }
      3.times { dry_run_in("passed") }

      large = step_result_query_count { Monitors::DryRunProof.call(target: target, definition: normalized(candidate)) }

      expect(small).to eq(1)
      expect(large).to eq(small)
    end

    it "is accepted when the definition keys come in another order" do
      dry_run_in("passed")

      reordered = candidate.to_a.reverse.to_h

      expect(save(reordered)).to be_ok
    end

    it "is refused for a definition other than the one that passed" do
      dry_run_in("passed")

      expect(save(other_definition).codes).to eq([ :dry_run_required ])
    end

    it "is refused when the dry run was against another target" do
      dry_run_in("passed", on: create_target(name: "other-target"))

      expect(save.codes).to eq([ :dry_run_required ])
    end

    it "is refused when the passing dry run is too old" do
      dry_run_in("passed").update_columns(finished_at: (Monitors::DryRunProof::VALIDITY + 1.minute).ago)

      expect(save.refusals.first.fields).to eq(latest: "passed")
    end

    it "checks the definition first, so an invalid one is refused for its own reasons" do
      expect(save({ "steps" => [] }).codes).to eq([ :steps_empty ])
    end

    describe "a new version of an existing monitor" do
      let!(:monitor) do
        dry_run_in("passed")
        save.value.monitor
      end

      it "needs a passing dry run of the new definition" do
        result = rules.update_monitor(monitor, definition: other_definition, actor: actor)

        expect(result.codes).to eq([ :dry_run_required ])
        expect(monitor.reload.versions.count).to eq(1)
        expect(monitor.current_version.number).to eq(1)

        dry_run_in("passed", other_definition)

        expect(rules.update_monitor(monitor, definition: other_definition, actor: actor)).to be_ok
        expect(monitor.reload.versions.count).to eq(2)
      end

      it "needs no dry run for a change of settings alone" do
        expect(rules.update_monitor(monitor, settings: { interval_minutes: 15 })).to be_ok
        expect(monitor.reload.interval_minutes).to eq(15)
      end

      it "needs no dry run to disable a step" do
        disabled = rules.set_step_enabled(monitor, step_id: "health", enabled: false, reason: "flaky", until_time: 1.day.from_now, actor: actor)

        expect(disabled).to be_ok
        expect(monitor.reload.versions.count).to eq(2)
      end

      it "refuses to enable a step that the passing dry run did not execute" do
        isolated_target = create_target(name: "isolated")
        disabled_definition = definition(health_step("enabled" => false, "disabled_reason" => "flaky"))
        dry_run_in("passed", disabled_definition, on: isolated_target)
        isolated_monitor = rules.create_monitor(name: "isolated", target: isolated_target, definition: disabled_definition, actor: actor).value.monitor
        enabled_definition = isolated_monitor.definition.deep_dup
        enabled_definition["steps"].first.merge!("enabled" => true, "disabled_reason" => nil, "disabled_until" => nil)

        expect(rules.set_step_enabled(isolated_monitor, step_id: "health", enabled: true).codes).to eq([ :dry_run_required ])

        dry_run_in("passed", enabled_definition, on: isolated_target)
        expect(rules.set_step_enabled(isolated_monitor.reload, step_id: "health", enabled: true)).to be_ok
      end
    end
  end

  describe "running a monitor now" do
    let(:monitor) { create_monitor_with_version(target: target) }

    it "queues a manual run of the current version" do
      result = nil
      expect { result = rules.run_now(monitor) }.to have_enqueued_job(Monitors::ExecuteRunJob)

      expect(result).to be_ok
      expect(result.value).to be_queued
      expect(result.value.trigger).to eq("manual")
      expect(result.value.monitor_version).to eq(monitor.current_version)
    end

    %w[queued running].each do |state|
      it "is refused with the run in the way when a #{state} run is in flight" do
        running = create_run(monitor, state: state)

        result = rules.run_now(monitor)

        expect(result.refusals.map(&:to_h)).to eq([ { code: :run_in_flight, path: [], fields: { run_id: running.id } } ])
        expect(monitor.reload.skipped_runs_count).to eq(0)
        expect(Monitors::Run.where(monitor_id: monitor.id).count).to eq(1)
      end
    end

    it "is refused when the monitor has no version" do
      bare = Monitors::Monitor.create!(name: "bare", target: target)

      expect(rules.run_now(bare).codes).to eq([ :monitor_has_no_version ])
    end

    it "is allowed again once the run in flight has ended" do
      create_run(monitor, state: "passed")

      expect(rules.run_now(monitor)).to be_ok
    end
  end

  def step_result_query_count
    count = 0
    counter = ->(*, payload) { count += 1 if payload[:sql].include?("monitors_step_results") }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
    count
  end
end
