require "rails_helper"
require_relative "../../../../support/monitor_definitions"
require_relative "../../../../support/monitor_runs"
require_relative "../../../../support/monitor_ui"
require_relative "../../../../support/monitor_tools"

RSpec.describe "API: editing monitors, targets, modules and approvals", :monitors, type: :request do
  include ActiveJob::TestHelper

  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:member) { Factories.user(admin: false) }
  let(:base) { "/api/v1/app/monitors" }

  def parse_body = JSON.parse(response.body)

  def issues = parse_body.dig("error", "issues")

  def send_json(verb, path, payload = {})
    public_send(verb, path, params: payload.to_json, headers: { "CONTENT_TYPE" => "application/json" })
  end

  def loosened(monitor)
    steps = monitor.definition["steps"].map(&:deep_dup)
    steps.first["assertions"].reject! { |assertion| assertion["id"] == "fast" }
    definition(*steps)
  end

  def create_shared_module_record(name)
    result = service.create_shared_module(name: name, source: "export const value = 1")
    expect(result).to be_ok
    result.value.shared_module
  end

  def shared_module_version_query_count
    queries = []
    callback = lambda do |*, payload|
      queries << payload[:sql] if payload[:sql].match?(/FROM ["`]?monitors_shared_module_versions["`]?/)
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    queries.size
  end

  before do
    enable_monitors_plugin
    store_staging_credential(admin)
  end

  it "offers editable settings by record ID without exposing monitor names" do
    sign_in_as(admin)
    monitors = Array.new(2) { create_monitor_with_version }
    get "/api/v1/app/admin/plugin_pages"
    page = parse_body.fetch("pages").find { |candidate| candidate["id"] == "monitors.index" }
    expect(page).to include("search_only" => true)
    fields = page.fetch("settings").map(&:symbolize_keys)
    common = %w[interval_label schedule_after_deploy fact_alert_policy fact_product_regression editor_channels]
    expect(fields.select { |field| field[:path] == "/admin/monitors/new" }.pluck(:id))
      .to match_array((common + %w[editor_name fact_target]).map { |key| "monitor-new-#{key}" })
    monitors.each do |monitor|
      rows = fields.select { |field| field[:path] == "/admin/monitors/#{monitor.id}/edit" }
      expect(rows.pluck(:id)).to match_array(common.map { |key| "monitor-#{monitor.id}-#{key}" })
      expect(rows).to all(include(context: "##{monitor.id}"))
      expect(fields.to_json).not_to include(monitor.name)
    end

    PluginRecord.find_by!(name: "monitors").update!(enabled: false)
    get "/api/v1/app/admin/plugin_pages"
    expect(parse_body.fetch("pages").pluck("id")).not_to include("monitors.index")
  end

  describe "access" do
    it "lets a signed-in non-admin use the editor, targets and controls, and stays unavailable while the plugin is off" do
      monitor = create_monitor_with_version(name: "guarded")
      sign_in_as(member)
      prove_dry_run(monitor.target, monitor.definition)

      get "#{base}/options"
      expect(response).to have_http_status(:ok)
      get "#{base}/#{monitor.id}/definition"
      expect(response).to have_http_status(:ok)

      send_json(:patch, "#{base}/#{monitor.id}", settings: { interval_minutes: 6 })
      expect(response).to have_http_status(:ok)
      send_json(:post, "#{base}/targets", name: "member-target", base_url: "https://member.example.test", allowed_hosts: [ "member.example.test" ])
      expect(response).to have_http_status(:created)
      expect(Monitors::Target.where(name: "member-target")).to exist

      send_json(:post, "#{base}/#{monitor.id}/disable", reason: "maintenance")
      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("held_for_approval" => true)
      Monitors::RuleService.new.approve(monitor.versions.pending.last, actor: member)
      send_json(:post, "#{base}/#{monitor.id}/enable")
      expect(response).to have_http_status(:ok)

      PluginRecord.find_by!(name: "monitors").update!(enabled: false)
      send_json(:post, "#{base}/#{monitor.id}/run_now")
      expect(response).to have_http_status(:not_found)
    end

    it "does not let a non-admin discover or bind an instance credential to a target" do
      target = create_target(name: "protected-target", credential_refs: [ { "name" => "api", "credential" => "staging-api-token" } ])
      original_url = target.base_url
      CredentialStore::Credential.create!(
        name: "member-token", credential_type: "api_token", scope_type: "user", scope_id: member.id,
        payload: "member-secret", created_by: member, owner_user: member
      )
      sign_in_as(member)

      get "#{base}/targets"
      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("credentials").map { |credential| credential["name"] }).not_to include("staging-api-token")
      expect(parse_body.fetch("credentials").map { |credential| credential["name"] }).to include("member-token")

      send_json(:post, "#{base}/targets", name: "attacker-target", base_url: "https://attacker.example.test",
        credential_refs: [ { name: "api", credential: "staging-api-token" } ])
      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("credential_unresolved")
      expect(Monitors::Target.where(name: "attacker-target")).not_to exist

      send_json(:patch, "#{base}/targets/#{target.id}", base_url: "https://attacker.example.test")
      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("credential_unresolved")
      expect(target.reload.base_url).to eq(original_url)

      send_json(:post, "#{base}/targets", name: "member-target-with-credential", base_url: "https://member.example.test",
        credential_refs: [ { name: "api", credential: "member-token" } ])
      expect(response).to have_http_status(:created)
      expect(Monitors::Target.find_by!(name: "member-target-with-credential").credential_refs.first)
        .to include("credential_id" => CredentialStore::Credential.find_by!(name: "member-token").id)
    end
  end

  describe "POST /" do
    let(:target) { create_target(name: "staging-create") }

    it "creates a monitor with its first version once the definition has passed a dry run" do
      prove_dry_run(target, definition)
      sign_in_as(admin)

      send_json(:post, base, name: "checkout", target_id: target.id, definition: definition, settings: { interval_minutes: 10 })

      expect(response).to have_http_status(:created)
      monitor = Monitors::Monitor.find_by!(name: "checkout")
      expect(monitor).to have_attributes(interval_minutes: 10, current_version: have_attributes(number: 1, approval_state: "not_required"))
      expect(parse_body).to include("monitor_id" => monitor.id, "held_for_approval" => false)
    end

    it "refuses exactly what the rule service refuses, as typed refusals" do
      sign_in_as(admin)
      bad = definition(health_step("type" => "nope"))
      expected = Monitors::RuleService.new.create_monitor(name: "bad", target: target, definition: bad).refusals

      send_json(:post, base, name: "bad", target_id: target.id, definition: bad)

      expect(response).to have_http_status(:unprocessable_content)
      expect(issues.map { |issue| issue.slice("code", "path", "fields") })
        .to eq(JSON.parse(expected.map(&:to_h).to_json))
      expect(parse_body.dig("error", "code")).to eq(expected.first.code.to_s)
      expect(Monitors::Monitor.where(name: "bad")).not_to exist
    end

    it "refuses a definition that has not passed a dry run" do
      sign_in_as(admin)

      send_json(:post, base, name: "unproven", target_id: target.id, definition: definition)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("dry_run_required")
      expect(issues.first.dig("fields", "latest")).to eq("none")
    end

    it "refuses an unknown target" do
      sign_in_as(admin)

      send_json(:post, base, name: "orphan", target_id: 0, definition: definition)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("target_unknown")
    end
  end

  describe "PATCH /:id" do
    let(:monitor) { create_monitor_with_version(name: "editable") }

    it "applies settings at once and creates no version" do
      sign_in_as(admin)

      send_json(:patch, "#{base}/#{monitor.id}", settings: { interval_minutes: 15, alert_policy: "alert_only" })

      expect(response).to have_http_status(:ok)
      expect(monitor.reload).to have_attributes(interval_minutes: 15, alert_policy: "alert_only")
      expect(monitor.versions.count).to eq(1)
    end

    it "refuses an interval out of range with the same refusal as the rule service" do
      sign_in_as(admin)
      expected = Monitors::RuleService.new.check_update_monitor(monitor, settings: { interval_minutes: 1_441 }).refusals

      send_json(:patch, "#{base}/#{monitor.id}", settings: { interval_minutes: 1_441 })

      expect(response).to have_http_status(:unprocessable_content)
      expect(issues.map { |issue| issue.slice("code", "path", "fields") }).to eq(JSON.parse(expected.map(&:to_h).to_json))
      expect(parse_body.dig("error", "code")).to eq("interval_out_of_range")
    end

    it "makes a harmless change current once it has passed a dry run" do
      changed = definition(health_step("assertions" => health_step["assertions"] + [ { "id" => "extra", "type" => "body_contains", "value" => "ok" } ]))
      prove_dry_run(monitor.target, changed)
      sign_in_as(admin)

      send_json(:patch, "#{base}/#{monitor.id}", definition: changed)

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("held_for_approval" => false)
      expect(parse_body.fetch("version")).to include("number" => 2, "current" => true, "approval_state" => "not_required")
      expect(monitor.reload.current_version.number).to eq(2)
    end

    it "refuses a change without a dry run" do
      changed = definition(health_step("assertions" => []))
      sign_in_as(admin)

      send_json(:patch, "#{base}/#{monitor.id}", definition: changed)

      expect(parse_body.dig("error", "code")).to eq("dry_run_required")
      expect(monitor.versions.count).to eq(1)
    end

    it "keeps a loosening edit pending, and the monitor on its old version, until it is approved" do
      loose = loosened(monitor)
      prove_dry_run(monitor.target, loose)
      sign_in_as(member)

      send_json(:patch, "#{base}/#{monitor.id}", definition: loose)

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("held_for_approval" => true)
      expect(parse_body.fetch("version")).to include("number" => 2, "pending" => true, "current" => false, "approval_state" => "pending")
      expect(parse_body.fetch("changes").map { |change| change["kind"] }).to include("assertion_removed")
      expect(monitor.reload.current_version.number).to eq(1)

      send_json(:post, "#{base}/#{monitor.id}/versions/2/approve")

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("version")).to include("approval_state" => "approved", "current" => true)
      expect(monitor.reload.current_version.number).to eq(2)
      expect(monitor.current_version.decided_by_user_id).to eq(member.id)
    end

    it "leaves the monitor on its old version when the held version is rejected, and records the reason" do
      loose = loosened(monitor)
      prove_dry_run(monitor.target, loose)
      sign_in_as(admin)
      send_json(:patch, "#{base}/#{monitor.id}", definition: loose)

      send_json(:post, "#{base}/#{monitor.id}/versions/2/reject", reason: "too lax")

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("version")).to include("approval_state" => "rejected", "current" => false)
      expect(monitor.reload.current_version.number).to eq(1)
      expect(monitor.versions.find_by!(number: 2).decision_reason).to eq("too lax")

      send_json(:post, "#{base}/#{monitor.id}/versions/2/approve")
      expect(response).to have_http_status(:conflict)
      expect(parse_body.dig("error", "code")).to eq("version_not_pending")
      expect(monitor.reload.current_version.number).to eq(1)
    end

    it "refuses to approve a version that is not pending and an unknown version" do
      sign_in_as(admin)

      send_json(:post, "#{base}/#{monitor.id}/versions/1/approve")
      expect(response).to have_http_status(:conflict)
      expect(parse_body.dig("error", "code")).to eq("version_not_pending")

      send_json(:post, "#{base}/#{monitor.id}/versions/9/approve")
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "POST /dry_run" do
    it "queues a dry run of an unsaved definition and creates no version and no core work" do
      target = create_target(name: "dry-target")
      sign_in_as(admin)
      before = core_work_counts

      expect { send_json(:post, "#{base}/dry_run", target_id: target.id, definition: definition) }.to have_enqueued_job(Monitors::ExecuteRunJob)

      expect(response).to have_http_status(:created)
      run = Monitors::Run.find(parse_body.dig("run", "id"))
      expect(run).to have_attributes(trigger: "dry_run", monitor_id: nil, target_id: target.id)
      expect(core_work_counts).to eq(before)
    end

    it "refuses an invalid definition before queueing anything" do
      target = create_target(name: "dry-bad")
      sign_in_as(admin)

      expect { send_json(:post, "#{base}/dry_run", target_id: target.id, definition: { "steps" => [] }) }.not_to have_enqueued_job(Monitors::ExecuteRunJob)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("steps_empty")
    end
  end

  describe "controls" do
    let(:monitor) { create_monitor_with_version(name: "controlled") }

    it "runs now, and refuses while a run is in flight" do
      sign_in_as(admin)

      expect { send_json(:post, "#{base}/#{monitor.id}/run_now") }.to have_enqueued_job(Monitors::ExecuteRunJob)
      expect(response).to have_http_status(:created)
      expect(Monitors::Run.find(parse_body.dig("run", "id"))).to have_attributes(trigger: "manual", monitor_id: monitor.id)

      send_json(:post, "#{base}/#{monitor.id}/run_now")
      expect(response).to have_http_status(:conflict)
      expect(parse_body.dig("error", "code")).to eq("run_in_flight")
    end

    it "disables a monitor with a reason and an expiry, then enables it" do
      sign_in_as(admin)
      expiry = 2.hours.from_now.utc.iso8601

      send_json(:post, "#{base}/#{monitor.id}/disable", reason: "maintenance", until: expiry)

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("held_for_approval" => true)
      Monitors::RuleService.new.approve(monitor.versions.pending.last, actor: admin)
      expect(monitor.reload).to have_attributes(enabled: false, disabled_reason: "maintenance")
      expect(monitor.disabled_until.utc.iso8601).to eq(expiry)

      send_json(:post, "#{base}/#{monitor.id}/enable")
      expect(monitor.reload).to have_attributes(enabled: true, disabled_reason: nil, disabled_until: nil)
    end

    it "asks an in-flight run to stop when its monitor is disabled" do
      run = create_run(monitor, state: "running")
      sign_in_as(admin)

      send_json(:post, "#{base}/#{monitor.id}/disable", reason: "stop")

      expect(parse_body).to include("held_for_approval" => true)
      Monitors::RuleService.new.approve(monitor.versions.pending.last, actor: admin)
      expect(run.reload.cancel_requested_at).not_to be_nil
    end

    it "refuses to disable without a reason and with an expiry that is not a time" do
      sign_in_as(admin)

      send_json(:post, "#{base}/#{monitor.id}/disable", reason: "")
      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("record_invalid")
      expect(monitor.reload.enabled).to be(true)

      send_json(:post, "#{base}/#{monitor.id}/disable", reason: "x", until: "soon")
      expect(parse_body.dig("error", "code")).to eq("disable_expiry_invalid")
    end

    it "holds step disables with and without an expiry for approval" do
      sign_in_as(admin)

      send_json(:post, "#{base}/#{monitor.id}/steps/health/disable", reason: "flaky", until: 1.day.from_now.utc.iso8601)
      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("held_for_approval" => true)
      timed = monitor.versions.pending.last
      expect(monitor.reload.definition["steps"].first["enabled"]).not_to be(false)
      Monitors::RuleService.new.approve(timed, actor: admin)
      expect(monitor.reload.definition["steps"].first).to include("enabled" => false, "disabled_reason" => "flaky")

      enabled_definition = monitor.definition.deep_dup
      enabled_definition["steps"].first.merge!("enabled" => true, "disabled_reason" => nil, "disabled_until" => nil)
      prove_dry_run(monitor.target, enabled_definition)
      send_json(:post, "#{base}/#{monitor.id}/steps/health/enable")
      expect(parse_body).to include("held_for_approval" => false)
      expect(monitor.reload.definition["steps"].first["enabled"]).to be(true)

      number = monitor.current_version.number
      send_json(:post, "#{base}/#{monitor.id}/steps/health/disable", reason: "forever")
      expect(parse_body).to include("held_for_approval" => true)
      expect(monitor.reload.current_version.number).to eq(number)
      expect(monitor.versions.pending.count).to eq(1)
    end

    it "refuses an unknown step" do
      sign_in_as(admin)

      send_json(:post, "#{base}/#{monitor.id}/steps/ghost/disable", reason: "x")

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("step_id_invalid")
    end
  end

  describe "GET /:id/definition and /options" do
    it "returns the current definition, the settings and the held version" do
      monitor = create_monitor_with_version(name: "editor-state")
      expect(service.set_monitor_enabled(monitor, enabled: false, reason: "maintenance")).to be_ok
      sign_in_as(admin)

      get "#{base}/#{monitor.id}/definition"

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("version_number" => 1, "pending_version_number" => 2, "definition" => monitor.definition)
      expect(parse_body.fetch("monitor")).to include("name" => "editor-state", "target_id" => monitor.target_id)
    end

    it "lists the choices the editor offers" do
      create_target(name: "listed")
      sign_in_as(admin)

      get "#{base}/options"

      expect(parse_body.fetch("step_types")).to eq(Monitors::StepTypes.names)
      expect(parse_body.fetch("assertion_types")).to eq(Monitors::AssertionTypes.names)
      expect(parse_body.fetch("targets").map { |target| target["name"] }).to include("listed")
    end

    it "preloads current module versions in a constant number of queries" do
      create_shared_module_record("options_one")
      sign_in_as(admin)
      baseline = shared_module_version_query_count { get "#{base}/options" }
      create_shared_module_record("options_two")
      create_shared_module_record("options_three")

      expect(shared_module_version_query_count { get "#{base}/options" }).to eq(baseline)
    end
  end

  describe "targets" do
    it "creates and edits a target and lists the credentials it may reference" do
      sign_in_as(admin)

      send_json(:post, "#{base}/targets", name: "prod", base_url: "https://prod.example.com/", allowed_hosts: [ "cdn.example.com" ],
        credential_refs: [ { name: "api", credential: "staging-api-token" } ],
        revision_source: { method: "GET", path: "/version", json_path: "$.revision" })

      expect(response).to have_http_status(:created)
      created = Monitors::Target.find_by!(name: "prod")
      expect(created.allowed_hosts).to eq([ "prod.example.com", "cdn.example.com" ])
      expect(created.revision_source).to include("path" => "/version")

      send_json(:patch, "#{base}/targets/#{created.id}", allowed_hosts: [ "other.example.com" ])
      expect(response).to have_http_status(:ok)
      expect(created.reload.allowed_hosts).to include("other.example.com")

      get "#{base}/targets"
      expect(parse_body.fetch("targets").map { |target| target["name"] }).to include("prod")
      expect(parse_body.fetch("credentials").map { |credential| credential["name"] }).to include("staging-api-token")
      expect(response.body).not_to include("secret")
    end

    it "refuses what the rule service refuses: a missing credential and an invalid URL" do
      sign_in_as(admin)
      attributes = { name: "bad", base_url: "ftp://nope", credential_refs: [ { name: "api", credential: "does-not-exist" } ] }
      expected = Monitors::RuleService.new.create_target(attributes).refusals

      send_json(:post, "#{base}/targets", attributes)

      expect(response).to have_http_status(:unprocessable_content)
      expect(issues.map { |issue| issue["code"] }).to eq(expected.map { |refusal| refusal.code.to_s })
      expect(Monitors::Target.where(name: "bad")).not_to exist
    end
  end

  describe "shared modules" do
    let(:source) { "export function greet(name: string): string { return `hi ${name}` }\n" }

    it "creates a module, lists it and saves a new version of its source" do
      sign_in_as(admin)

      send_json(:post, "#{base}/modules", name: "helpers", source: source, description: "greeting")
      expect(response).to have_http_status(:created)
      shared = Monitors::SharedModule.find_by!(name: "helpers")

      send_json(:patch, "#{base}/modules/#{shared.id}", source: "#{source}export const x = 1\n")
      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("module", "version_number")).to eq(2)

      get "#{base}/modules"
      expect(parse_body.fetch("modules").map { |entry| entry["name"] }).to eq([ "helpers" ])
    end

    it "refuses a blank source and an unchanged one" do
      shared = Monitors::RuleService.new.create_shared_module(name: "same", source: source).value.shared_module
      sign_in_as(admin)

      send_json(:post, "#{base}/modules", name: "blank", source: " ")
      expect(parse_body.dig("error", "code")).to eq("module_source_blank")

      send_json(:patch, "#{base}/modules/#{shared.id}", source: source)
      expect(parse_body.dig("error", "code")).to eq("no_change")
    end

    it "preloads current versions when listing modules" do
      create_shared_module_record("list_one")
      sign_in_as(admin)
      baseline = shared_module_version_query_count { get "#{base}/modules" }
      create_shared_module_record("list_two")
      create_shared_module_record("list_three")

      expect(shared_module_version_query_count { get "#{base}/modules" }).to eq(baseline)
    end
  end
end
