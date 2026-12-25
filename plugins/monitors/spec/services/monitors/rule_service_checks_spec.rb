require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

# A check answers what the operation would answer and changes nothing.
RSpec.describe Monitors::RuleService, "checks", :monitors do
  let(:target) { create_target }
  let(:rules) { service }
  let(:monitor) { rules.create_monitor(name: "checked", target: target, definition: definition).value.monitor }

  def loosened
    steps = monitor.definition["steps"].map(&:deep_dup)
    steps.first["assertions"].reject! { |assertion| assertion["id"] == "fast" }
    definition(*steps)
  end

  def counts = [ Monitors::Monitor.count, Monitors::MonitorVersion.count, Monitors::Run.count ]

  it "checks a create as the create would answer, saving nothing" do
    before = counts

    checked = rules.check_create_monitor(name: "fresh", target: target, definition: definition)

    expect(checked).to be_ok
    expect(checked.value.version.number).to eq(1)
    expect(counts).to eq(before)
    expect(rules.check_create_monitor(name: "fresh", target: target, definition: definition(health_step("type" => "nope"))).codes).to eq([ :step_type_unknown ])
  end

  it "reports a loosening update as held for approval without saving a version" do
    monitor
    before = counts

    checked = rules.check_update_monitor(monitor, definition: loosened)

    expect(checked.value).to be_held_for_approval
    expect(checked.value.version.loosening).to be(true)
    expect(counts).to eq(before)
    expect(monitor.reload.current_version.number).to eq(1)
  end

  it "leaves the monitor as it was after a check that changed its attributes in memory" do
    monitor

    rules.check_update_monitor(monitor, settings: { interval_minutes: 33 })

    expect(monitor.interval_minutes).not_to eq(33)
    expect(monitor.changed?).to be(false)
  end

  it "checks disabling and enabling without changing the monitor" do
    monitor

    disabled = rules.check_set_monitor_enabled(monitor, enabled: false, reason: "freeze")
    expect(disabled).to be_ok
    expect(monitor.reload.enabled?).to be(true)

    expect(rules.check_set_monitor_enabled(monitor, enabled: true).codes).to eq([ :monitor_not_disabled ])
    expect(rules.check_set_monitor_enabled(monitor, enabled: false, reason: "").codes).to eq([ :record_invalid ])
    expect(rules.check_set_step_enabled(monitor, step_id: "health", enabled: false, reason: "flaky")).to be_ok
    expect(monitor.reload.versions.count).to eq(1)
  end

  it "refuses to enable an enabled monitor in the operation itself, so the UI and the tools agree" do
    expect(rules.set_monitor_enabled(monitor, enabled: true).codes).to eq([ :monitor_not_disabled ])
  end

  it "checks a run without queueing one, and names the run in the way" do
    monitor
    expect(rules.check_run_now(monitor)).to be_ok
    expect(Monitors::Run.count).to eq(0)

    in_the_way = create_run(monitor)
    checked = rules.check_run_now(monitor)

    expect(checked.codes).to eq([ :run_in_flight ])
    expect(checked.refusals.first.fields).to eq(run_id: in_the_way.id)
    expect(rules.check_run_now(Monitors::Monitor.create!(name: "bare", target: target)).codes).to eq([ :monitor_has_no_version ])
  end

  it "checks an acknowledgement without recording it" do
    run = finish_run(monitor, "assertion_failed")
    incident = Monitors::Incident.create!(monitor: monitor, fingerprint: "health:assertion_failed", step_id: "health", outcome_code: "assertion_failed", first_run: run, last_run: run, opened_at: Time.current, last_failure_at: Time.current)

    expect(rules.check_acknowledge_incident(incident, reason: "seen")).to be_ok
    expect(incident.reload.acknowledged?).to be(false)
    expect(rules.check_acknowledge_incident(incident, reason: " ").codes).to eq([ :acknowledgement_reason_required ])
  end
end
