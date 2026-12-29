require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/monitor_ui"
require_relative "../../support/monitor_tools"

RSpec.describe "Monitors MCP tools", :monitors do
  include ActiveJob::TestHelper

  let!(:admin) { tool_admin }
  let(:target) { create_target(name: "staging-tools") }
  let(:monitor) { create_monitor_with_version(name: "checkout", target: target, definition: Monitors::DefinitionValidator.new(target: target).call(definition).definition) }

  before do
    enable_monitors_plugin
    store_staging_credential(admin)
  end

  def open_incident(step_id: "health", outcome: "assertion_failed", state: "open", **attributes)
    run = finish_run(monitor, outcome, step_id: step_id)
    Monitors::Incident.create!({
      monitor: monitor, fingerprint: Monitors::Incident.fingerprint_for(step_id, outcome), step_id: step_id, outcome_code: outcome,
      first_run: run, last_run: run, opened_at: Time.current, last_failure_at: Time.current, state: state
    }.merge(attributes))
  end

  def loosened(from)
    steps = from.definition["steps"].map(&:deep_dup)
    steps.first["assertions"].reject! { |assertion| assertion["id"] == "fast" }
    definition(*steps)
  end

  def stricter(from)
    steps = from.definition["steps"].map(&:deep_dup)
    steps.first["assertions"] << { "id" => "extra", "type" => "body_contains", "value" => "ok" }
    definition(*steps)
  end

  it "defines every tool with a descriptor, and the tool set is only for administrators with the plugin on" do
    names = Monitors::ChatToolSet.tool_definitions(tier: :deferred).map { |definition| definition[:name] }

    expect(names).to eq(%w[monitor_list monitor_show monitor_runs monitor_targets monitor_dry_run monitor_create monitor_update monitor_pause monitor_resume monitor_run_now monitor_acknowledge monitor_investigate])
    expect(Monitors::ChatToolSet.tool_definitions(tier: :deferred).map { |definition| definition[:capability_descriptor] }).to all(be_present)
    expect(Monitors::ChatToolSet.available_for?(nil, tier: :deferred)).to be(false)
    expect(Monitors::ChatToolSet.available_for?(tool_chat, tier: :deferred)).to be(true)
    expect(Monitors::ChatToolSet.available_for?(tool_chat(Factories.user), tier: :deferred)).to be(false)
    PluginRecord.find_by!(name: "monitors").update!(enabled: false)
    expect(Monitors::ChatToolSet.available_for?(tool_chat, tier: :deferred)).to be(false)
  end

  it "refuses every tool for a non-administrator with a typed reason" do
    member = Factories.user
    monitor
    Monitors::ChatToolSet::TOOL_CLASSES.each do |klass|
      response, body = call_tool(klass.tool_name, { monitor_id: monitor.id, incident_id: 1, target_id: target.id, name: "x", definition: definition, reason: "r" }.select { |key, _| klass.input_schema_value.to_h[:properties].key?(key) }, user: member)

      expect(response.error?).to be(true), klass.tool_name
      expect(refusal_of(body)["code"]).to eq("administrator_required")
    end
    expect(ChatPendingAction.count).to eq(0)
  end

  describe "reads" do
    it "lists monitors with state, last run and pass rate, narrowed by name and state" do
      monitor
      create_monitor_with_version(name: "billing", target: target)

      _, all = call_tool("monitor_list")
      _, named = call_tool("monitor_list", { query: "check" })
      _, passing = call_tool("monitor_list", { state: "failing" })

      expect(all["monitors"].map { |row| row["name"] }).to eq(%w[billing checkout])
      expect(all["monitors"].first).to include("state", "pass_rate", "interval_minutes", "last_run")
      expect(named["monitors"].map { |row| row["name"] }).to eq([ "checkout" ])
      expect(passing["monitors"]).to eq([])
    end

    it "shows a monitor with its definition, or refuses an unknown one" do
      _, body = call_tool("monitor_show", { monitor_id: monitor.id })
      response, unknown = call_tool("monitor_show", { monitor_id: 0 })

      expect(body.dig("monitor", "name")).to eq("checkout")
      expect(body["definition"]["steps"].first["id"]).to eq("health")
      expect(response.error?).to be(true)
      expect(refusal_of(unknown)).to include("code" => "monitor_unknown")
      expect(refusal_of(unknown)["issues"].first).to include("path" => [ "monitor_id" ], "fields" => { "id" => "0" })
    end

    it "reads a monitor's history and one run, dry runs included" do
      run = finished_run(monitor, "passed")
      record_result(run, "health")
      dry = Monitors::Run.create!(trigger: "dry_run", target: target, dry_run_definition: monitor.definition, definition_digest: Monitors::DefinitionDigest.of(monitor.definition), required_capabilities: {}, queued_at: Time.current)

      _, history = call_tool("monitor_runs", { monitor_id: monitor.id })
      _, inspected = call_tool("monitor_runs", { run_id: run.id })
      _, dry_inspected = call_tool("monitor_runs", { run_id: dry.id })
      response, missing = call_tool("monitor_runs", { run_id: 0 })
      _, no_monitor = call_tool("monitor_runs", {})

      expect(history["runs"].map { |entry| entry["id"] }).to eq([ run.id ])
      expect(inspected.dig("run", "id")).to eq(run.id)
      expect(inspected["steps"].first).to include("id" => "health")
      expect(dry_inspected.dig("run", "dry_run")).to be(true)
      expect(response.error?).to be(true)
      expect(refusal_of(missing)["code"]).to eq("run_not_found")
      expect(refusal_of(no_monitor)["code"]).to eq("monitor_unknown")
    end

    it "reads targets without credential values" do
      target
      _, body = call_tool("monitor_targets")

      expect(body["targets"].map { |row| row["name"] }).to include("staging-tools")
      expect(body["targets"].first["credential_refs"]).to all(include("name"))
      expect(body.to_json).not_to include("secret")
    end
  end

  describe "monitor_dry_run" do
    it "starts a dry run of a valid definition without saving anything" do
      _, body = call_tool("monitor_dry_run", { target_id: target.id, definition: definition })

      expect(body).to include("operation" => "dry_run", "state" => "queued")
      expect(Monitors::Run.dry_runs.find(body["run_id"]).target).to eq(target)
      expect(Monitors::MonitorVersion.count).to eq(0)
    end

    it "refuses an invalid definition or an unknown target and starts nothing" do
      response, invalid = call_tool("monitor_dry_run", { target_id: target.id, definition: definition(health_step("type" => "nope")) })
      _, unknown = call_tool("monitor_dry_run", { target_id: 0, definition: definition })

      expect(response.error?).to be(true)
      expect(refusal_of(invalid)["code"]).to eq("step_type_unknown")
      expect(refusal_of(unknown)["code"]).to eq("target_unknown")
      expect(Monitors::Run.count).to eq(0)
    end
  end

  describe "monitor_create" do
    it "advertises the complete supported interval range" do
      description = Monitors::McpTools::MonitorCreateTool.input_schema_value.to_h.dig(:properties, :settings, :description)

      expect(description).to include("interval_minutes (1-1440)")
    end

    it "checks the change and offers a confirmation card that creates the monitor when confirmed" do
      prove_dry_run(target, definition)

      _, body = call_tool("monitor_create", { name: "new-check", target_id: target.id, definition: definition, settings: { interval_minutes: 10 } })

      expect(body).to include("operation" => "create", "version_number" => 1, "held_for_approval" => false, "pending_action_id" => be_present)
      expect(Monitors::Monitor.where(name: "new-check")).not_to exist

      action = ChatPendingAction.find(body["pending_action_id"])
      expect(action.action).to eq("monitor_create")
      created = PendingActions::MonitorCreate.new(action).execute
      expect(created).to have_attributes(name: "new-check", interval_minutes: 10)
      expect(created.current_version.number).to eq(1)
    end

    it "creates a monitor from a template and a row of variables" do
      templated = definition(health_step("config" => health_step["config"].merge("path" => "/{{tenant}}/health")))
      template = service.create_template(name: "Tenant", definition: templated, variable_names: [ "tenant" ]).value.template
      rendered = Monitors::TemplateRenderer.call(templated, { "tenant" => "acme" })
      prove_dry_run(target, rendered)

      _, body = call_tool("monitor_create", { name: "acme-check", target_id: target.id, template_id: template.id, variables: { tenant: "acme" } })
      created = PendingActions::MonitorCreate.new(ChatPendingAction.find(body["pending_action_id"])).execute

      expect(created).to have_attributes(template: template, template_variables: { "tenant" => "acme" })
      expect(created.definition.dig("steps", 0, "config", "path")).to eq("/acme/health")
    end

    it "refuses with a typed reason, and creates no card and no record, for each way a change cannot be saved" do
      prove_dry_run(target, definition)
      cases = {
        "dry_run_required" => { name: "a", target_id: target.id, definition: definition(health_step("id" => "other")) },
        "step_type_unknown" => { name: "b", target_id: target.id, definition: definition(health_step("type" => "nope")) },
        "variable_unresolved" => { name: "c", target_id: target.id, definition: definition(health_step("config" => health_step["config"].merge("path" => "/{{missing}}"))) },
        "credential_unresolved" => { name: "d", target_id: create_target(name: "no-cred", credential_refs: [ { "name" => "api", "credential" => "absent" } ]).id, definition: definition(health_step("config" => health_step["config"].merge("credential" => "api"))) },
        "target_unknown" => { name: "e", target_id: 0, definition: definition },
        "interval_out_of_range" => { name: "f", target_id: target.id, definition: definition, settings: { interval_minutes: 1_441 } },
        "settings_not_object" => { name: "g", target_id: target.id, definition: definition, settings: "fast" },
        "definition_not_object" => { name: "h", target_id: target.id, definition: "steps" }
      }

      cases.each do |code, arguments|
        response, body = call_tool("monitor_create", arguments)

        expect(response.error?).to be(true), code
        expect(refusal_of(body)["code"]).to eq(code)
      end
      expect(ChatPendingAction.count).to eq(0)
      expect(Monitors::Monitor.count).to eq(0)
    end

    it "refuses a script that does not type-check" do
      scripted = definition({ "id" => "script", "type" => "script", "config" => { "source" => "const x: number = 'a'; return x" }, "assertions" => [] })
      checker = class_double(Monitors::ScriptTypeCheck, definition: [ Monitors::Refusal.new(:script_type_error, path: %w[steps 0], module: nil, line: 1, column: 7, ts_code: 2322, message: "bad") ], shared_module: [])
      allow(Monitors::RuleService).to receive(:new).and_wrap_original { |original, **options| original.call(**options, script_checker: checker) }
      prove_dry_run(target, scripted) rescue nil

      response, body = call_tool("monitor_create", { name: "scripted", target_id: target.id, definition: scripted })

      expect(response.error?).to be(true)
      expect(refusal_of(body)["code"]).to eq("script_type_error")
      expect(ChatPendingAction.count).to eq(0)
    end
  end

  describe "monitor_update" do
    it "offers a card for a change that is saved as a new current version when confirmed" do
      proposed = stricter(monitor)
      prove_dry_run(target, proposed)

      _, body = call_tool("monitor_update", { monitor_id: monitor.id, definition: proposed })

      expect(body).to include("version_number" => 2, "held_for_approval" => false, "loosening" => false)
      expect(monitor.reload.current_version.number).to eq(1)

      PendingActions::MonitorUpdate.new(ChatPendingAction.find(body["pending_action_id"])).execute
      expect(monitor.reload.current_version.number).to eq(2)
    end

    it "holds a loosening change as a pending version that needs operator approval, exactly as the UI does" do
      proposed = loosened(monitor)
      prove_dry_run(target, proposed)

      _, body = call_tool("monitor_update", { monitor_id: monitor.id, definition: proposed })
      expect(body).to include("held_for_approval" => true, "loosening" => true)
      expect(body["changes"].map { |change| change["kind"] }).to include("assertion_removed")

      action = ChatPendingAction.find(body["pending_action_id"])
      PendingActions::MonitorUpdate.new(action).execute

      version = monitor.versions.find_by!(number: 2)
      expect(version).to have_attributes(approval_state: "pending", loosening: true)
      expect(monitor.reload.current_version.number).to eq(1)
      expect(action.reload.payload.dig("outcome", "held_for_approval")).to be(true)
    end

    it "changes only settings when no definition is given, and refuses an empty request" do
      _, body = call_tool("monitor_update", { monitor_id: monitor.id, settings: { interval_minutes: 7 } })
      PendingActions::MonitorUpdate.new(ChatPendingAction.find(body["pending_action_id"])).execute
      _, empty = call_tool("monitor_update", { monitor_id: monitor.id })

      expect(monitor.reload.interval_minutes).to eq(7)
      expect(body["version_number"]).to be_nil
      expect(refusal_of(empty)["code"]).to eq("no_change")
    end

    it "refuses before any card, leaving the monitor untouched" do
      proposed = stricter(monitor)
      cases = {
        "dry_run_required" => { monitor_id: monitor.id, definition: proposed },
        "monitor_unknown" => { monitor_id: 0, definition: proposed },
        "no_change" => { monitor_id: monitor.id, definition: monitor.definition.deep_dup },
        "alert_policy_invalid" => { monitor_id: monitor.id, settings: { alert_policy: "shout" } },
        "step_id_invalid" => { monitor_id: monitor.id, definition: definition(health_step("id" => "Bad Id")) }
      }
      cases.each do |code, arguments|
        response, body = call_tool("monitor_update", arguments)

        expect(response.error?).to be(true), code
        expect(refusal_of(body)["code"]).to eq(code)
      end
      expect(ChatPendingAction.count).to eq(0)
      expect(monitor.reload).to have_attributes(alert_policy: "investigate", versions: have_attributes(count: 1))
    end
  end

  describe "monitor_pause and monitor_resume" do
    it "requests approval to pause a monitor, then resumes an approved pause" do
      expiry = 2.days.from_now.utc.iso8601

      _, body = call_tool("monitor_pause", { monitor_id: monitor.id, reason: "deploy freeze", until: expiry })
      expect(body).to include("operation" => "pause", "until" => expiry)
      PendingActions::MonitorPause.new(ChatPendingAction.find(body["pending_action_id"])).execute
      expect(body).to include("held_for_approval" => true, "loosening" => true)
      pending = monitor.versions.pending.last
      expect(monitor.reload.enabled?).to be(true)
      Monitors::RuleService.new.approve(pending, actor: admin)
      expect(monitor.reload).to have_attributes(enabled: false, disabled_reason: "deploy freeze")

      _, resumed = call_tool("monitor_resume", { monitor_id: monitor.id })
      PendingActions::MonitorResume.new(ChatPendingAction.find(resumed["pending_action_id"])).execute
      expect(monitor.reload.enabled?).to be(true)
    end

    it "holds every step disable for approval" do
      _, forever = call_tool("monitor_pause", { monitor_id: monitor.id, step_id: "health", reason: "flaky" })
      _, timed = call_tool("monitor_pause", { monitor_id: monitor.id, step_id: "health", reason: "flaky", until: 1.day.from_now.utc.iso8601 })

      expect(forever).to include("held_for_approval" => true)
      expect(timed).to include("held_for_approval" => true)
    end

    it "refuses before any card when the state does not allow it or the input is wrong" do
      cases = [
        [ "monitor_pause", { monitor_id: monitor.id, reason: "" }, "record_invalid" ],
        [ "monitor_pause", { monitor_id: monitor.id, reason: "x", until: "tomorrow" }, "disable_expiry_invalid" ],
        [ "monitor_pause", { monitor_id: monitor.id, reason: "x", until: 1.day.ago.utc.iso8601 }, "record_invalid" ],
        [ "monitor_pause", { monitor_id: 0, reason: "x" }, "monitor_unknown" ],
        [ "monitor_pause", { monitor_id: monitor.id, step_id: "nope", reason: "x" }, "step_id_invalid" ],
        [ "monitor_resume", { monitor_id: monitor.id }, "monitor_not_disabled" ],
        [ "monitor_resume", { monitor_id: monitor.id, step_id: "health" }, "no_change" ],
        [ "monitor_resume", { monitor_id: 0 }, "monitor_unknown" ]
      ]
      cases.each do |tool, arguments, code|
        response, body = call_tool(tool, arguments)

        expect(response.error?).to be(true), "#{tool} #{code}"
        expect(refusal_of(body)["code"]).to eq(code), "#{tool}: #{body}"
      end
      expect(ChatPendingAction.count).to eq(0)
      expect(monitor.reload.enabled?).to be(true)
    end
  end

  describe "monitor_run_now" do
    it "offers a card that starts a manual run when confirmed" do
      _, body = call_tool("monitor_run_now", { monitor_id: monitor.id })
      expect(Monitors::Run.count).to eq(0)

      run = PendingActions::MonitorRunNow.new(ChatPendingAction.find(body["pending_action_id"])).execute

      expect(run).to have_attributes(trigger: "manual", monitor_id: monitor.id)
    end

    it "refuses, naming the run in the way, when one is in flight, and when the monitor has no version" do
      in_the_way = create_run(monitor)
      response, body = call_tool("monitor_run_now", { monitor_id: monitor.id })
      bare = Monitors::Monitor.create!(name: "bare", target: target)
      _, versionless = call_tool("monitor_run_now", { monitor_id: bare.id })

      expect(response.error?).to be(true)
      expect(refusal_of(body)).to include("code" => "run_in_flight")
      expect(refusal_of(body)["issues"].first["fields"]).to eq("run_id" => in_the_way.id)
      expect(refusal_of(versionless)["code"]).to eq("monitor_has_no_version")
      expect(ChatPendingAction.count).to eq(0)
    end
  end

  %w[monitor_acknowledge monitor_investigate].each do |tool|
    describe "#{tool} failure IDs" do
      let(:extra) { tool == "monitor_acknowledge" ? { reason: "seen" } : {} }
      let(:failure) { open_incident }

      before do
        monitor.update!(alert_policy: "alert_only")
        target.update!(repository: Factories.repository(user: admin))
      end

      it "advertises either ID and preserves a rollback-compatible confirmation" do
        schema = Monitors::ChatToolSet::TOOL_CLASSES.find { |klass| klass.tool_name == tool }.input_schema_value
        %i[failure_id incident_id].each do |key|
          expect { schema.validate_arguments(extra.merge(key => failure.id).stringify_keys) }.not_to raise_error
        end
        expect { schema.validate_arguments(extra.stringify_keys) }.to raise_error(MCP::Tool::InputSchema::ValidationError)
        _, body = call_tool(tool, extra.merge(failure_id: failure.id))
        expect(body.fetch("failure")).to eq(body.fetch("incident"))
        expect(body.fetch("failure_id")).to eq(failure.id)
        action = ChatPendingAction.find(body.fetch("pending_action_id"))
        expect(action.payload["arguments"]).to include("incident_id" => failure.id, "failure_id" => failure.id)
        PendingActions.for(tool).new(action).execute
        expect(action.reload.payload["outcome"]).to include("failure_id" => failure.id)
      end

      it "allows equal IDs and refuses mismatches both before and after confirmation" do
        ids = { failure_id: failure.id, incident_id: failure.id }
        conflict = extra.merge(ids).merge(incident_id: failure.id + 1)
        _, refused = call_tool(tool, conflict)
        expect(refusal_of(refused)["code"]).to eq("failure_id_conflict")
        expect(ChatPendingAction.count).to eq(0)
        _, body = call_tool(tool, extra.merge(ids))
        action = ChatPendingAction.find(body.fetch("pending_action_id"))
        action.update!(payload: action.payload.merge("arguments" => conflict.stringify_keys))
        expect { PendingActions.for(tool).new(action).execute }.to raise_error(ArgumentError, /IDs disagree/)
        expect(failure.reload).not_to be_acknowledged
        expect(failure.investigation).to be_nil
      end
    end
  end

  describe "monitor_acknowledge" do
    let(:incident) { open_incident }

    it "offers a card that acknowledges an open incident with a reason" do
      _, body = call_tool("monitor_acknowledge", { incident_id: incident.id, reason: "known deploy window" })
      expect(incident.reload.acknowledged?).to be(false)

      action = ChatPendingAction.find(body["pending_action_id"])
      expect(action.payload["arguments"]).to eq("incident_id" => incident.id, "reason" => "known deploy window")
      action.confirm!(user: admin)
      expect(action.reload).to have_attributes(result_type: "Monitors::Incident", result: incident)

      expect(incident.reload).to have_attributes(acknowledgement_reason: "known deploy window")
      expect(incident.acknowledged?).to be(true)
    end

    it "refuses an unknown, closed or already acknowledged incident and a missing reason, before any card" do
      closed = open_incident(step_id: "other", outcome: "timeout", state: "closed", closed_at: 1.day.ago)
      incident.update!(acknowledged_at: Time.current, acknowledgement_reason: "seen")
      fresh = open_incident(step_id: "third", outcome: "timeout")
      cases = [
        [ { incident_id: 0, reason: "x" }, "incident_unknown" ],
        [ { incident_id: closed.id, reason: "x" }, "incident_not_open" ],
        [ { incident_id: incident.id, reason: "x" }, "incident_already_acknowledged" ],
        [ { incident_id: fresh.id, reason: "  " }, "acknowledgement_reason_required" ]
      ]
      cases.each do |arguments, code|
        response, body = call_tool("monitor_acknowledge", arguments)

        expect(response.error?).to be(true), code
        expect(refusal_of(body)["code"]).to eq(code)
      end
      expect(ChatPendingAction.count).to eq(0)
    end
  end

  describe "monitor_investigate" do
    before { monitor.update!(alert_policy: "alert_only") }

    def linked!
      target.update!(repository: Factories.repository(user: admin))
    end

    it "checks the incident, then offers a confirmation card that starts the one investigation" do
      linked!
      incident = open_incident

      response, body = call_tool("monitor_investigate", { incident_id: incident.id })

      expect(response.error?).to be(false)
      expect(body).to include("operation" => "investigate", "state" => "pending", "pending_action_id" => be_present)
      expect(incident.reload.investigation).to be_nil

      PendingActions::MonitorInvestigate.new(ChatPendingAction.find(body["pending_action_id"])).execute

      investigation = incident.reload.investigation
      expect(investigation).to have_attributes(state: "started", started_by: "operator")
      expect(investigation.job).to be_investigation
    end

    it "refuses with typed reasons before any card exists" do
      incident = open_incident
      closed = open_incident(step_id: "other", state: "closed", closed_at: Time.current)

      _, unlinked = call_tool("monitor_investigate", { incident_id: incident.id })
      _, unknown = call_tool("monitor_investigate", { incident_id: 0 })
      _, closed_body = call_tool("monitor_investigate", { incident_id: closed.id })
      linked!
      Monitors::Investigations::Starter.new.start(incident, started_by: "operator")
      _, again = call_tool("monitor_investigate", { incident_id: incident.id })

      expect(refusal_of(unlinked)["code"]).to eq("target_repository_unlinked")
      expect(refusal_of(unknown)["code"]).to eq("incident_unknown")
      expect(refusal_of(closed_body)["code"]).to eq("incident_not_open")
      expect(refusal_of(again)["code"]).to eq("investigation_already_started")
      expect(ChatPendingAction.count).to eq(0)
    end

    it "is refused when the investigation was already started by the alert policy" do
      linked!
      monitor.update!(alert_policy: "investigate")
      confirm_failure(monitor)
      incident = monitor.incidents.last

      _, body = call_tool("monitor_investigate", { incident_id: incident.id })

      expect(refusal_of(body)["code"]).to eq("investigation_already_started")
    end
  end

  it "never creates a Job, Workflow, Step or Run for any monitor operation" do
    prove_dry_run(target, stricter(monitor))
    before = [ Job.count, Workflow.count, Step.count, Run.count ]

    call_tool("monitor_dry_run", { target_id: target.id, definition: definition })
    _, update = call_tool("monitor_update", { monitor_id: monitor.id, definition: stricter(monitor) })
    PendingActions::MonitorUpdate.new(ChatPendingAction.find(update["pending_action_id"])).execute
    _, ran = call_tool("monitor_run_now", { monitor_id: monitor.id })
    PendingActions::MonitorRunNow.new(ChatPendingAction.find(ran["pending_action_id"])).execute

    expect([ Job.count, Workflow.count, Step.count, Run.count ]).to eq(before)
  end

  it "refuses a confirmed change that became impossible meanwhile instead of saving it" do
    _, body = call_tool("monitor_run_now", { monitor_id: monitor.id })
    create_run(monitor)

    expect { PendingActions::MonitorRunNow.new(ChatPendingAction.find(body["pending_action_id"])).execute }
      .to raise_error(ArgumentError, /already in flight/)
  end
end
