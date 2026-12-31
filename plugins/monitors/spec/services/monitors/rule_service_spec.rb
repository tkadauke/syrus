require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::RuleService, :monitors do
  let(:target) { create_target }
  let_it_be(:actor) { Factories.user }
  let(:rules) { service }

  def create_monitor(definition: self.definition, **settings)
    rules.create_monitor(name: "health", target: target, definition: definition, settings: settings, actor: actor)
  end

  def stricter = definition(health_step("assertions" => health_step["assertions"] + [ { "id" => "extra", "type" => "body_contains", "value" => "ok" } ]))

  def loosening = definition(health_step("assertions" => health_step["assertions"].first(2)))

  describe "creating a target" do
    let(:attributes) { { name: "staging", base_url: "https://staging.example.com", credential_refs: [ { "name" => "api", "credential" => "staging-api-token" } ] } }

    it "saves a valid target when its credentials exist" do
      result = rules.create_target(attributes)

      expect(result).to be_ok
      expect(result.value).to be_persisted
      expect(result.value.allowed_hosts).to eq([ "staging.example.com" ])
    end

    it "refuses an invalid target with typed reasons and saves nothing" do
      result = rules.create_target(attributes.merge(base_url: "ftp://x", name: ""))

      expect(result).not_to be_ok
      expect(result.refusals.map(&:code)).to all(eq(:record_invalid))
      expect(result.refusals.map { |refusal| [ refusal.fields[:attribute], refusal.fields[:reason] ] }).to include([ "base_url", "not_http_url" ], [ "name", "blank" ])
      expect(Monitors::Target.count).to eq(0)
    end

    it "refuses a credential the credential store cannot find or that is ambiguous" do
      missing = service(->(_name) { :missing }).create_target(attributes)
      ambiguous = service(->(_name) { :ambiguous }).create_target(attributes)

      expect(missing.codes).to eq([ :credential_unresolved ])
      expect(missing.refusals.first.path).to eq(%w[credential_refs 0 credential])
      expect(ambiguous.codes).to eq([ :credential_ambiguous ])
    end

    it "updates a target and ignores unknown attributes" do
      saved = rules.create_target(attributes).value
      result = rules.update_target(saved, name: "staging-2", allowed_hosts: [ "api.example.com" ], unknown: 1)

      expect(result).to be_ok
      expect(saved.reload.name).to eq("staging-2")
      expect(saved.allowed_hosts).to include("api.example.com")
    end

    it "checks credentials against the real credential store by default" do
      owner = Factories.user
      CredentialStore::Credential.create!(
        name: "staging-api-token", credential_type: "token", scope_type: "user", scope_id: owner.id,
        created_by: owner, owner_user: owner, payload: "secret", last_rotated_at: 1.hour.ago
      )

      expect(described_class.new.create_target(attributes)).to be_ok
      expect(described_class.new.create_target(attributes.merge(name: "other", credential_refs: [ { "name" => "api", "credential" => "no-such-credential" } ])).codes).to eq([ :credential_unresolved ])
    end

    it "limits actor-initiated target bindings to manageable credentials" do
      admin = Factories.user(admin: true)
      member = Factories.user(admin: false)
      CredentialStore::Credential.create!(
        name: "staging-api-token", credential_type: "token", scope_type: "instance",
        created_by: admin, payload: "secret", last_rotated_at: 1.hour.ago
      )

      expect(described_class.new.create_target(attributes, actor: member).codes).to eq([ :credential_unresolved ])
      expect(described_class.new.create_target(attributes, actor: admin)).to be_ok
    end
  end

  describe "validating a definition" do
    it "returns the normalized definition and what it resolved" do
      result = rules.validate_definition(definition, target: target)

      expect(result).to be_ok
      expect(result.value.definition["steps"].first).to include("enabled" => true)
    end

    it "returns every refusal at once" do
      result = rules.validate_definition(definition(health_step("type" => "nope"), health_step("id" => "x", "extracts" => [ { "name" => "Bad", "source" => "status" } ])), target: target)

      expect(result.codes).to contain_exactly(:step_type_unknown, :extract_name_invalid)
      expect(result.value).to be_nil
    end
  end

  describe "creating a monitor" do
    it "creates the monitor with a current first version that needs no approval" do
      result = create_monitor(interval_minutes: 10, alert_policy: "alert_only")

      expect(result).to be_ok
      monitor = result.value.monitor
      version = result.value.version
      expect(monitor).to be_persisted
      expect(monitor.current_version).to eq(version)
      expect(monitor.interval_minutes).to eq(10)
      expect(monitor.alert_policy).to eq("alert_only")
      expect(version).to have_attributes(number: 1, base_version: nil, loosening: false, approval_state: "not_required", created_by_user_id: actor.id)
      expect(version.definition["steps"].first["id"]).to eq("health")
      expect(result.value).not_to be_held_for_approval
    end

    it "refuses an invalid definition without creating anything" do
      result = create_monitor(definition: { "steps" => [] })

      expect(result.codes).to eq([ :steps_empty ])
      expect(Monitors::Monitor.count).to eq(0)
      expect(Monitors::MonitorVersion.count).to eq(0)
    end

    it "refuses invalid settings, each with its own typed code" do
      result = create_monitor(interval_minutes: 1_441, alert_policy: "shout", product_regression_handling: "ignore", notification_channels: [ "A B" ])

      expect(result.codes).to contain_exactly(:interval_out_of_range, :alert_policy_invalid, :product_regression_handling_invalid, :notification_channel_invalid)
      expect(result.refusals.find { |refusal| refusal.code == :interval_out_of_range }.fields).to eq(min: 1, max: 1_440)
      expect(Monitors::Monitor.count).to eq(0)
    end

    it "refuses a duplicate name" do
      create_monitor

      expect(create_monitor.refusals.map { |refusal| [ refusal.code, refusal.fields[:reason] ] }).to eq([ [ :record_invalid, "taken" ] ])
    end

    it "refuses credentials that the credential store cannot resolve" do
      with_credential = definition(health_step("config" => { "method" => "GET", "path" => "/", "credential" => "api" }))

      result = service(->(_name) { :missing }).create_monitor(name: "x", target: target, definition: with_credential)

      expect(result.codes).to eq([ :credential_unresolved ])
    end
  end

  describe "updating a monitor" do
    let!(:monitor) { create_monitor.value.monitor }

    it "creates the next version and makes it current when the change does not loosen a check" do
      run = create_run(monitor, state: "running")
      result = rules.update_monitor(monitor, definition: stricter, actor: actor)

      expect(result).to be_ok
      version = result.value.version
      expect(version).to have_attributes(number: 2, loosening: false, approval_state: "not_required", base_version_id: monitor.versions.first.id)
      expect(monitor.reload.current_version).to eq(version)
      expect(version.changes_summary.map { |change| change["kind"] }).to eq([ "assertion_added" ])
      expect(result.value).not_to be_held_for_approval
      expect(result.value.diff.kinds).to eq([ :assertion_added ])
      expect(run.reload.cancel_requested_at).to be_present
      expect(run.cancellation_reason).to eq("monitor_changed")
    end

    it "keeps older versions unchanged" do
      first = monitor.current_version
      before = first.definition.deep_dup
      rules.update_monitor(monitor, definition: stricter)

      expect(monitor.versions.order(:number).pluck(:number)).to eq([ 1, 2 ])
      expect(first.reload.definition).to eq(before)
    end

    it "refuses a definition identical to the current one" do
      result = rules.update_monitor(monitor, definition: definition)

      expect(result.codes).to eq([ :no_change ])
      expect(monitor.versions.count).to eq(1)
    end

    it "applies settings immediately without creating a version" do
      result = rules.update_monitor(monitor, settings: { interval_minutes: 15, after_deploy: true, notification_channels: [ "telegram" ] })

      expect(result).to be_ok
      expect(result.value.version).to be_nil
      expect(monitor.reload).to have_attributes(interval_minutes: 15, after_deploy: true, notification_channels: [ "telegram" ])
      expect(monitor.versions.count).to eq(1)
    end

    it "refuses invalid settings and leaves the monitor unchanged" do
      result = rules.update_monitor(monitor, settings: { interval_minutes: 0 })

      expect(result.codes).to eq([ :interval_out_of_range ])
      expect(monitor.reload.interval_minutes).to eq(5)
    end

    it "validates the new definition against the monitor's target" do
      result = rules.update_monitor(monitor, definition: definition(health_step("config" => { "method" => "GET", "url" => "https://evil.example.net/" })))

      expect(result.codes).to eq([ :host_not_allowed ])
      expect(monitor.versions.count).to eq(1)
    end

    describe "a change that loosens a check" do
      let(:held) { rules.update_monitor(monitor, definition: loosening, actor: actor) }

      it "is saved as a pending version and does not become current" do
        original = monitor.current_version
        original_assertions = original.definition["steps"].first["assertions"].deep_dup

        expect(held).to be_ok
        version = held.value.version
        expect(version).to have_attributes(number: 2, loosening: true, approval_state: "pending", base_version_id: original.id)
        expect(version.changes_summary.map { |change| change["kind"] }).to eq([ "assertion_removed" ])
        expect(held.value).to be_held_for_approval
        expect(monitor.reload.current_version).to eq(original)
        expect(monitor.definition["steps"].first["assertions"]).to eq(original_assertions)
      end

      it "becomes current only once an operator approves it" do
        version = held.value.version
        run = create_run(monitor, state: "running")

        approved = rules.approve(version, actor: actor)

        expect(approved).to be_ok
        expect(version.reload).to have_attributes(approval_state: "approved", decided_by_user_id: actor.id)
        expect(version.decided_at).to be_present
        expect(monitor.reload.current_version).to eq(version)
        expect(monitor.definition["steps"].first["assertions"].pluck("id")).to eq(loosening["steps"].first["assertions"].pluck("id"))
        expect(run.reload.cancel_requested_at).to be_present
        expect(run.cancellation_reason).to eq("monitor_changed")
      end

      it "stays out of the way when rejected" do
        original = monitor.current_version
        version = held.value.version

        rejected = rules.reject(version, actor: actor, reason: "the check is needed")

        expect(rejected).to be_ok
        expect(version.reload).to have_attributes(approval_state: "rejected", decision_reason: "the check is needed")
        expect(monitor.reload.current_version).to eq(original)
      end

      it "cannot be decided twice" do
        version = held.value.version
        rules.approve(version, actor: actor)

        expect(rules.approve(version, actor: actor).codes).to eq([ :version_not_pending ])
        expect(rules.reject(version, actor: actor).codes).to eq([ :version_not_pending ])

        ordinary = rules.update_monitor(monitor.reload, definition: stricter).value.version
        expect(ordinary.approval_state).to eq("not_required")
        expect(rules.approve(ordinary, actor: actor).codes).to eq([ :version_not_pending ])
      end

      it "cannot be approved after the monitor moved on, but can still be rejected" do
        version = held.value.version
        rules.update_monitor(monitor, definition: stricter)

        expect(rules.approve(version, actor: actor).codes).to eq([ :version_not_based_on_current ])
        expect(version.reload).to be_pending
        expect(monitor.reload.current_version.number).to eq(3)
        expect(rules.reject(version, actor: actor)).to be_ok
      end

      it "is re-validated when approved" do
        proposed = loosening
        proposed["steps"].first["config"] = { "method" => "GET", "url" => "https://staging.example.com/x" }
        version = rules.update_monitor(monitor, definition: proposed, actor: actor).value.version
        expect(version).to be_pending
        target.update!(allowed_hosts: [], base_url: "https://other.example.com")

        expect(rules.approve(version.reload, actor: actor).codes).to eq([ :host_not_allowed ])
        expect(monitor.reload.current_version).not_to eq(version)
      end

      it "never makes a pending version current through any other path" do
        version = held.value.version
        monitor.current_version = version

        expect(monitor).not_to be_valid
        expect(monitor.errors.of_kind?(:current_version, :not_approved)).to be(true)
        expect(version).not_to be_usable_as_current
      end

      it "holds a combined change whole: the loosening part is not applied separately" do
        combined = definition(health_step("assertions" => health_step["assertions"].first(2) + [ { "id" => "extra", "type" => "body_contains", "value" => "ok" } ]))
        result = rules.update_monitor(monitor, definition: combined)

        expect(result.value).to be_held_for_approval
        expect(result.value.diff.kinds).to contain_exactly(:assertion_removed, :assertion_added)
        expect(monitor.reload.definition["steps"].first["assertions"].map { |a| a["id"] }).to eq(%w[status_ok state_ok fast])
      end
    end
  end

  describe "acknowledging an incident" do
    let!(:monitor) { create_monitor.value.monitor }
    let!(:incident) do
      confirm_failure(monitor)
      Monitors::Incident.find_by!(monitor_id: monitor.id)
    end

    it "records who acknowledged it, when and why, and leaves it open" do
      result = rules.acknowledge_incident(incident, reason: "  upstream outage  ", actor: actor)

      expect(result).to be_ok
      expect(incident.reload).to have_attributes(
        state: "open", acknowledged_at: be_present, acknowledged_by_id: actor.id, acknowledgement_reason: "upstream outage"
      )
      expect(incident).to be_acknowledged
    end

    it "needs a reason" do
      [ nil, "", "   " ].each do |reason|
        result = rules.acknowledge_incident(incident, reason: reason, actor: actor)

        expect(result.refusals.map(&:to_h)).to eq([ { code: :acknowledgement_reason_required, path: [ "reason" ], fields: {} } ])
      end
      expect(incident.reload).not_to be_acknowledged
    end

    it "acknowledges an incident once" do
      rules.acknowledge_incident(incident, reason: "first", actor: actor)

      result = rules.acknowledge_incident(incident, reason: "second", actor: actor)

      expect(result.codes).to eq([ :incident_already_acknowledged ])
      expect(incident.reload.acknowledgement_reason).to eq("first")
    end

    it "does not acknowledge a closed incident" do
      2.times { finish_run(monitor, "passed") }

      result = rules.acknowledge_incident(incident.reload, reason: "late", actor: actor)

      expect(result.codes).to eq([ :incident_not_open ])
      expect(result.refusals.first.fields).to eq(state: "closed")
      expect(incident.reload).not_to be_acknowledged
    end
  end

  describe "classifying and diffing" do
    it "classifies two definitions or two versions" do
      monitor = create_monitor.value.monitor
      held = rules.update_monitor(monitor, definition: loosening).value.version

      expect(rules.classify(monitor.versions.find_by(number: 1), held)).to be_loosening
      expect(rules.classify(held, monitor.versions.find_by(number: 1))).not_to be_loosening
      expect(rules.diff(held, monitor.versions.find_by(number: 1)).kinds).to eq([ :assertion_added ])
      expect(rules.diff(monitor.versions.first.definition, monitor.versions.first.definition).changes).to be_empty
    end
  end

  describe "disabling a step" do
    let!(:monitor) { create_monitor.value.monitor }

    it "holds a disable without an expiry for approval" do
      result = rules.set_step_enabled(monitor, step_id: "health", enabled: false, reason: "flaky upstream", actor: actor)

      expect(result).to be_ok
      expect(result.value).to be_held_for_approval
      expect(result.value.version.changes_summary.map { |change| change["kind"] }).to eq([ "step_disabled" ])
      expect(monitor.reload.definition["steps"].first["enabled"]).to be(true)

      expect(rules.approve(result.value.version, actor: actor)).to be_ok
      expect(monitor.reload.definition["steps"].first).to include("enabled" => false, "disabled_reason" => "flaky upstream")
    end

    it "holds a disable with an expiry for approval, then expires it automatically" do
      expiry = 2.days.from_now.change(usec: 0)

      result = rules.set_step_enabled(monitor, step_id: "health", enabled: false, reason: "maintenance", until_time: expiry)

      expect(result.value).to be_held_for_approval
      expect(monitor.reload.definition["steps"].first["enabled"]).to be(true)
      expect(rules.approve(result.value.version, actor: actor)).to be_ok
      step = monitor.reload.definition["steps"].first
      expect(step).to include("enabled" => false, "disabled_until" => expiry.utc.iso8601)
      expect(Monitors::StepState.enabled?(step, now: 1.day.from_now)).to be(false)
      expect(Monitors::StepState.enabled?(step, now: 3.days.from_now)).to be(true)
    end

    it "holds an expiry extension but applies a shortening immediately" do
      initial_expiry = 2.days.from_now.change(usec: 0)
      disabled = rules.set_step_enabled(monitor, step_id: "health", enabled: false, reason: "maintenance", until_time: initial_expiry)
      rules.approve(disabled.value.version, actor: actor)

      extension = rules.set_step_enabled(monitor.reload, step_id: "health", enabled: false, reason: "longer", until_time: 3.days.from_now.change(usec: 0))
      expect(extension.value).to be_held_for_approval
      expect(extension.value.version.changes_summary.map { |change| change["kind"] }).to eq([ "step_disable_extended" ])
      expect(monitor.reload.definition["steps"].first["disabled_until"]).to eq(initial_expiry.utc.iso8601)

      shortening = rules.set_step_enabled(monitor, step_id: "health", enabled: false, reason: "shorter", until_time: 1.day.from_now.change(usec: 0))
      expect(shortening.value).not_to be_held_for_approval
      expect(monitor.reload.definition["steps"].first["disabled_reason"]).to eq("shorter")
    end

    it "enables a step again without approval" do
      rules.approve(rules.set_step_enabled(monitor, step_id: "health", enabled: false, reason: "x").value.version, actor: actor)

      result = rules.set_step_enabled(monitor.reload, step_id: "health", enabled: true)

      expect(result.value).not_to be_held_for_approval
      expect(monitor.reload.definition["steps"].first).to include("enabled" => true, "disabled_reason" => nil)
    end

    it "refuses a disable with no reason and an unknown step" do
      expect(rules.set_step_enabled(monitor, step_id: "health", enabled: false).codes).to eq([ :disable_reason_required ])
      expect(rules.set_step_enabled(monitor, step_id: "nope", enabled: false, reason: "x").codes).to eq([ :step_id_invalid ])
    end

    it "disables a teardown step through the same path" do
      monitor = rules.create_monitor(name: "with-teardown", target: target, definition: definition(teardown: [ health_step("id" => "cleanup") ])).value.monitor

      result = rules.set_step_enabled(monitor, step_id: "cleanup", enabled: false, reason: "x")

      expect(result.value).to be_held_for_approval
    end
  end

  describe "disabling a monitor" do
    let!(:monitor) { create_monitor.value.monitor }

    it "holds a disable for approval, then applies it and re-enables immediately" do
      run = create_run(monitor, state: "running")
      expect(rules.set_monitor_enabled(monitor, enabled: false).codes).to eq([ :record_invalid ])
      expect(monitor.reload.attributes["enabled"]).to be(true)

      expiry = 1.day.from_now.change(usec: 0)
      result = rules.set_monitor_enabled(monitor, enabled: false, reason: "deploy freeze", until_time: expiry, actor: actor)
      expect(result).to be_ok
      expect(result.value).to be_held_for_approval
      expect(monitor.reload.attributes["enabled"]).to be(true)
      expect(monitor.versions.count).to eq(2)
      expect(run.reload.cancel_requested_at).to be_nil

      expect(rules.approve(result.value.version, actor: actor)).to be_ok
      expect(monitor.reload).to have_attributes(enabled: false, disabled_reason: "deploy freeze", disabled_until: expiry)
      expect(run.reload.cancel_requested_at).to be_present
      expect(run.cancellation_reason).to eq("monitor_disabled")

      expect(rules.set_monitor_enabled(monitor, enabled: true)).to be_ok
      expect(monitor.reload).to have_attributes(enabled: true, disabled_reason: nil, disabled_until: nil)
    end

    it "holds an expiry extension but applies a shortening immediately" do
      expiry = 2.days.from_now.change(usec: 0)
      disabled = rules.set_monitor_enabled(monitor, enabled: false, reason: "freeze", until_time: expiry, actor: actor)
      rules.approve(disabled.value.version, actor: actor)

      extension = rules.set_monitor_enabled(monitor.reload, enabled: false, reason: "longer", until_time: 3.days.from_now.change(usec: 0), actor: actor)
      expect(extension.value).to be_held_for_approval
      expect(monitor.reload.disabled_until).to eq(expiry)

      shortening = rules.set_monitor_enabled(monitor, enabled: false, reason: "shorter", until_time: 1.day.from_now.change(usec: 0), actor: actor)
      expect(shortening.value).not_to be_held_for_approval
      expect(monitor.reload.disabled_reason).to eq("shorter")
    end
  end

  describe "shared modules" do
    it "creates a module with its first version and updates it to new versions" do
      created = rules.create_shared_module(name: "helpers", source: "export const a = 1", description: "Helpers", actor: actor)

      expect(created).to be_ok
      shared = created.value.shared_module
      expect(shared.current_version).to eq(created.value)
      expect(created.value).to have_attributes(number: 1, created_by_user_id: actor.id)

      updated = rules.update_shared_module(shared, source: "export const a = 2", actor: actor)
      expect(updated).to be_ok
      expect(updated.value.number).to eq(2)
      expect(shared.reload.source).to eq("export const a = 2")
      expect(shared.versions.find_by(number: 1).source).to eq("export const a = 1")
    end

    it "refuses unchanged, blank and oversized source and a bad name" do
      shared = rules.create_shared_module(name: "helpers", source: "export const x = 1").value.shared_module

      expect(rules.update_shared_module(shared, source: "export const x = 1").codes).to eq([ :no_change ])
      expect(rules.update_shared_module(shared, source: " ").codes).to eq([ :module_source_blank ])
      expect(rules.update_shared_module(shared, source: "x" * (Monitors::SharedModuleVersion::SOURCE_MAX_BYTES + 1)).codes).to eq([ :module_source_too_large ])
      expect(rules.create_shared_module(name: "Bad Name", source: "export const x = 1").codes).to eq([ :record_invalid ])
      expect(rules.create_shared_module(name: "helpers", source: "export const y = 1").codes).to eq([ :record_invalid ])
      expect(Monitors::SharedModule.count).to eq(1)
    end

    it "lets a monitor reference a module and pins its version" do
      rules.create_shared_module(name: "helpers", source: "export const x = 1")

      result = rules.create_monitor(name: "uses-module", target: target, definition: definition(modules: [ { "name" => "helpers" } ]))

      expect(result.value.version.definition["modules"]).to eq([ { "name" => "helpers", "version" => 1 } ])
    end
  end

  describe "cancelling runs" do
    let(:monitor) { create_monitor_with_version }

    it "cancels a queued run at once" do
      run = create_run(monitor)

      outcome = rules.cancel_run(run, reason: "monitor_disabled")

      expect(outcome).to be_ok
      expect(run.reload).to be_cancelled
      expect(run.cancellation_reason).to eq("monitor_disabled")
      expect(run.in_flight_monitor_id).to be_nil
    end

    it "asks a running run to stop and leaves its ending to the runner" do
      run = create_run(monitor, state: "running")

      expect(rules.cancel_run(run)).to be_ok

      expect(run.reload).to be_running
      expect(run.cancel_requested_at).to be_present
      expect(run.cancellation_reason).to eq("operator_request")
    end

    it "keeps the first request when asked twice" do
      run = create_run(monitor, state: "running")
      rules.cancel_run(run)
      first = run.reload.cancel_requested_at

      rules.cancel_run(run)

      expect(run.reload.cancel_requested_at).to eq(first)
    end

    it "refuses a run that has ended" do
      %w[passed failed cancelled interrupted].each do |state|
        outcome = rules.cancel_run(create_run(create_monitor_with_version(name: "m-#{state}"), state: state))

        expect(outcome.codes).to eq([ :run_not_cancellable ])
        expect(outcome.refusals.first.fields).to eq(state: state)
      end
    end

    it "refuses a reason that is not a known one" do
      run = create_run(monitor)

      expect(rules.cancel_run(run, reason: "because").codes).to eq([ :record_invalid ])
      expect(run.reload).to be_queued
    end

    it "cancels every in-flight run of a monitor" do
      run = create_run(monitor)
      other = create_run(create_monitor_with_version(name: "other"))

      expect(rules.cancel_runs_of(monitor, reason: "monitor_changed")).to eq([ run ])
      expect(run.reload).to be_cancelled
      expect(other.reload).to be_queued
    end
  end
end
