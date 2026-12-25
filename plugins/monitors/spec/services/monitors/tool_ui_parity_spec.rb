require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/monitor_ui"
require_relative "../../support/monitor_tools"

# The UI and the MCP tools are two entry points to one rule service. For each
# change below, the tool's answer (accepted, held for approval, or the typed
# refusal) must be the one the UI endpoint gives for the same change. The tool
# is asked first because it saves nothing; the UI then makes the change.
RSpec.describe "Monitor UI and tools parity", :monitors, type: :request do
  let!(:admin) { tool_admin }
  let(:target) { create_target(name: "staging-parity") }
  let(:monitor) { create_monitor_with_version(name: "parity", target: target, definition: Monitors::DefinitionValidator.new(target: target).call(definition).definition) }
  let(:base) { "/api/v1/app/admin/monitors" }

  before do
    enable_monitors_plugin
    store_staging_credential(admin)
    sign_in_as(admin)
  end

  def send_json(verb, path, payload = {})
    public_send(verb, path, params: payload.to_json, headers: { "CONTENT_TYPE" => "application/json" })
    JSON.parse(response.body)
  end

  def loosened
    steps = monitor.definition["steps"].map(&:deep_dup)
    steps.first["assertions"].reject! { |assertion| assertion["id"] == "fast" }
    definition(*steps)
  end

  def stricter
    steps = monitor.definition["steps"].map(&:deep_dup)
    steps.first["assertions"] << { "id" => "extra", "type" => "body_contains", "value" => "ok" }
    definition(*steps)
  end

  # What a tool answered, in the terms of the UI's answer: the refusal codes, or
  # whether the change is held for approval.
  def tool_verdict(name, arguments)
    response, body = call_tool(name, arguments)
    return { refused: body.dig("error", "issues").map { |issue| issue["code"] } } if response.error?

    { held: body["held_for_approval"] }
  end

  def ui_verdict(body)
    return { refused: body.dig("error", "issues").map { |issue| issue["code"] } } if response.status >= 400

    { held: body["held_for_approval"] }
  end

  it "accepts and refuses the same changes to a definition and settings" do
    prove_dry_run(target, stricter)
    prove_dry_run(target, loosened)
    cases = {
      "a stricter definition" => { definition: stricter },
      "a loosening definition" => { definition: loosened },
      "an unproven definition" => { definition: definition(health_step("id" => "other")) },
      "an invalid definition" => { definition: definition(health_step("type" => "nope")) },
      "the same definition" => { definition: monitor.definition.deep_dup },
      "settings only" => { settings: { interval_minutes: 9 } },
      "settings out of range" => { settings: { interval_minutes: 0 } },
      "a bad alert policy" => { settings: { alert_policy: "shout" } },
      "nothing at all" => {}
    }

    cases.each do |label, change|
      from_tool = tool_verdict("monitor_update", { monitor_id: monitor.id }.merge(change))
      from_ui = ui_verdict(send_json(:patch, "#{base}/#{monitor.id}", change))

      expect(from_tool).to eq(from_ui), label
      monitor.reload.versions.where.not(number: 1).destroy_all
      monitor.update_columns(current_version_id: monitor.versions.find_by!(number: 1).id, interval_minutes: 5, alert_policy: "investigate")
    end
  end

  it "accepts and refuses the same new monitors" do
    prove_dry_run(target, definition)
    cases = {
      "a proven definition" => { name: "fresh", target_id: target.id, definition: definition },
      "an unproven definition" => { name: "other", target_id: target.id, definition: definition(health_step("id" => "x")) },
      "an unknown target" => { name: "lost", target_id: 0, definition: definition },
      "a blank name" => { name: "", target_id: target.id, definition: definition },
      "a taken name" => { name: monitor.name, target_id: target.id, definition: definition }
    }

    cases.each do |label, change|
      from_tool = tool_verdict("monitor_create", change)
      from_ui = ui_verdict(send_json(:post, base, change))

      expect(from_tool).to eq(from_ui), label
      Monitors::Monitor.where(name: "fresh").destroy_all
    end
  end

  it "accepts and refuses the same pauses and resumes" do
    expiry = 1.day.from_now.utc.iso8601
    pauses = {
      "a monitor" => [ { reason: "freeze" }, {} ],
      "a monitor without a reason" => [ { reason: "" }, {} ],
      "a monitor with a bad expiry" => [ { reason: "x", until: "soon" }, {} ],
      "a step without an expiry" => [ { reason: "flaky", step_id: "health" }, { step_id: "health" } ],
      "a step with an expiry" => [ { reason: "flaky", step_id: "health", until: expiry }, { step_id: "health" } ],
      "an unknown step" => [ { reason: "x", step_id: "nope" }, { step_id: "nope" } ]
    }

    pauses.each do |label, (arguments, route)|
      from_tool = tool_verdict("monitor_pause", { monitor_id: monitor.id }.merge(arguments))
      path = route[:step_id] ? "#{base}/#{monitor.id}/steps/#{route[:step_id]}/disable" : "#{base}/#{monitor.id}/disable"
      from_ui = ui_verdict(send_json(:post, path, arguments.except(:step_id)))
      from_ui = { held: false } if from_ui[:held].nil? && response.status < 400

      expect(from_tool.transform_values { |value| value.nil? ? false : value }).to eq(from_ui.transform_values { |value| value.nil? ? false : value }), label
    end

    # Everything is now paused or held; resuming matches too.
    monitor.reload.update!(enabled: true, disabled_reason: nil)
    resumes = { "an enabled monitor" => {}, "an enabled step" => { step_id: "health" }, "an unknown step" => { step_id: "nope" } }
    resumes.each do |label, arguments|
      from_tool = tool_verdict("monitor_resume", { monitor_id: monitor.id }.merge(arguments))
      path = arguments[:step_id] ? "#{base}/#{monitor.id}/steps/#{arguments[:step_id]}/enable" : "#{base}/#{monitor.id}/enable"
      from_ui = ui_verdict(send_json(:post, path))

      expect(from_tool[:refused]).to eq(from_ui[:refused]), label
    end
  end

  it "accepts and refuses the same run-now requests and acknowledgements" do
    expect(tool_verdict("monitor_run_now", { monitor_id: monitor.id }).keys).to eq([ :held ])
    run_ui = send_json(:post, "#{base}/#{monitor.id}/run_now")
    expect(response).to have_http_status(:created)
    expect(run_ui).to be_present

    from_tool = tool_verdict("monitor_run_now", { monitor_id: monitor.id })
    from_ui = ui_verdict(send_json(:post, "#{base}/#{monitor.id}/run_now"))
    expect(from_tool).to eq(from_ui)
    expect(from_tool[:refused]).to eq([ "run_in_flight" ])

    Monitors::Run.in_flight.update_all(state: "cancelled", in_flight_monitor_id: nil)
    run = finish_run(monitor, "assertion_failed")
    incident = Monitors::Incident.create!(monitor: monitor, fingerprint: "health:assertion_failed", step_id: "health", outcome_code: "assertion_failed", first_run: run, last_run: run, opened_at: Time.current, last_failure_at: Time.current)
    [ "", "seen" ].each do |reason|
      from_tool = tool_verdict("monitor_acknowledge", { incident_id: incident.id, reason: reason })
      from_ui = ui_verdict(send_json(:post, "#{base}/#{monitor.id}/incidents/#{incident.id}/acknowledge", reason: reason))
      from_ui = { held: nil } if from_ui.key?(:held)

      expect(from_tool).to eq(from_ui), reason
    end
    expect(tool_verdict("monitor_acknowledge", { incident_id: incident.id, reason: "again" })).to eq(refused: [ "incident_already_acknowledged" ])
  end

  it "asks the rule service before it ever creates a confirmation card" do
    prove_dry_run(target, stricter)
    allow(ChatPendingAction).to receive(:create!).and_call_original
    expect_any_instance_of(Monitors::RuleService).to receive(:check_update_monitor).and_call_original

    tool_verdict("monitor_update", { monitor_id: monitor.id, definition: definition(health_step("type" => "nope")) })

    expect(ChatPendingAction.count).to eq(0)
  end
end
