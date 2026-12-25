require "rails_helper"
require_relative "../../../../../support/monitor_definitions"
require_relative "../../../../../support/monitor_runs"
require_relative "../../../../../support/monitor_ui"

# The editor's endpoints. Each one hands its input to the rule service, so the
# examples compare the response with the refusals of a direct rule-service call
# on the same input: the UI path refuses exactly what the rule service refuses.
RSpec.describe "API: editing monitors, targets and modules", :monitors, type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:member) { Factories.user(admin: false) }
  let(:direct) { Monitors::RuleService.new }

  def body = JSON.parse(response.body)

  def send_json(method, path, payload = {})
    public_send(method, path, params: payload.to_json, headers: { "CONTENT_TYPE" => "application/json" })
  end

  def refusal_keys(list) = list.map { |refusal| [ refusal["code"].to_s, refusal["path"].map(&:to_s) ] }

  def direct_keys(refusals) = refusals.map { |refusal| [ refusal.code.to_s, refusal.path ] }

  # Marks the dry run the endpoint queued as passed, as the runner would.
  def pass_dry_run(payload)
    run = Monitors::Run.find(payload.dig("run", "id"))
    run.update_columns(state: "passed", in_flight_monitor_id: nil, started_at: Time.current, finished_at: Time.current)
    run
  end

  def dry_run_then_pass(target, candidate)
    send_json(:post, "/api/v1/app/monitors/dry_run", target_id: target.id, definition: candidate)
    expect(response).to have_http_status(:accepted)
    pass_dry_run(body)
  end

  def without_assertion(base, assertion_id)
    changed = base.deep_dup
    changed["steps"][0]["assertions"].reject! { |assertion| assertion["id"] == assertion_id }
    changed
  end

  before do
    enable_monitors_plugin
    allow(Monitors::CredentialLookup).to receive(:call).and_return(:ok)
  end

  describe "who may change things" do
    it "refuses every write from a signed-in user who is not an operator, and still lets them read" do
      monitor = create_monitor_with_version
      sign_in_as(member)

      send_json(:post, "/api/v1/app/monitors", name: "x", target_id: monitor.target_id, definition: definition)
      expect(response).to have_http_status(:forbidden)
      send_json(:patch, "/api/v1/app/monitors/#{monitor.id}", settings: { interval_minutes: 9 })
      expect(response).to have_http_status(:forbidden)
      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/disable", reason: "x")
      expect(response).to have_http_status(:forbidden)
      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/run_now")
      expect(response).to have_http_status(:forbidden)
      send_json(:post, "/api/v1/app/monitors/targets", name: "t", base_url: "https://t.example.com")
      expect(response).to have_http_status(:forbidden)
      send_json(:post, "/api/v1/app/monitors/shared_modules", name: "helpers", source: "export const a = 1")
      expect(response).to have_http_status(:forbidden)
      expect(monitor.reload.interval_minutes).to eq(Monitors::Monitor.new.interval_minutes)

      get "/api/v1/app/monitors/targets"
      expect(response).to have_http_status(:ok)
    end

    it "tells the page whether the user may change anything, so the controls show only for an operator" do
      monitor = create_monitor_with_version

      sign_in_as(member)
      get "/api/v1/app/monitors"
      expect(body.fetch("can_change")).to eq(false)
      get "/api/v1/app/monitors/#{monitor.id}"
      expect(body.fetch("can_change")).to eq(false)

      sign_in_as(admin)
      get "/api/v1/app/monitors"
      expect(body.fetch("can_change")).to eq(true)
      get "/api/v1/app/monitors/#{monitor.id}"
      expect(body.fetch("can_change")).to eq(true)
      get "/api/v1/app/monitors/#{monitor.id}/definition"
      expect(body.fetch("can_change")).to eq(true)
    end

    it "cannot approve a pending version" do
      monitor = create_monitor_with_version
      pending = monitor.versions.create!(number: 2, base_version: monitor.current_version, definition: without_assertion(monitor.definition, "fast"),
        loosening: true, approval_state: "pending")
      sign_in_as(member)

      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/versions/2/approve")

      expect(response).to have_http_status(:forbidden)
      expect(pending.reload).to be_pending
    end
  end

  describe "POST /dry_run" do
    it "queues a dry run of the unsaved definition without creating a version" do
      target = create_target
      sign_in_as(admin)

      versions_before = Monitors::MonitorVersion.count
      expect { send_json(:post, "/api/v1/app/monitors/dry_run", target_id: target.id, definition: definition) }
        .to change(Monitors::Run.dry_runs, :count).by(1)
      expect(Monitors::MonitorVersion.count).to eq(versions_before)

      expect(response).to have_http_status(:accepted)
      expect(body.dig("run", "trigger")).to eq("dry_run")
      get "/api/v1/app/monitors/runs/#{body.dig('run', 'id')}"
      expect(response).to have_http_status(:ok)
      expect(body.dig("run", "dry_run")).to eq(true)
    end

    it "refuses an invalid definition with the rule service's refusals" do
      target = create_target
      invalid = definition(health_step("type" => "nope"))
      sign_in_as(admin)

      send_json(:post, "/api/v1/app/monitors/dry_run", target_id: target.id, definition: invalid)

      expect(response).to have_http_status(:unprocessable_content)
      expected = direct.dry_run(invalid, target: target).refusals
      expect(expected).not_to be_empty
      expect(refusal_keys(body.fetch("refusals"))).to eq(direct_keys(expected))
      expect(body.dig("error", "code")).to eq(expected.first.code.to_s)
      expect(body.fetch("refusals").first.fetch("message")).to eq(expected.first.message)
    end
  end

  describe "POST / (create)" do
    it "refuses a save without a passing dry run, as the rule service does" do
      target = create_target
      sign_in_as(admin)

      send_json(:post, "/api/v1/app/monitors", name: "health", target_id: target.id, definition: definition)

      expect(response).to have_http_status(:unprocessable_content)
      expected = direct.create_monitor(name: "other", target: target, definition: definition).refusals
      expect(refusal_keys(body.fetch("refusals"))).to eq(direct_keys(expected))
      expect(body.fetch("refusals").first).to include("code" => "dry_run_required")
      expect(Monitors::Monitor.count).to eq(0)
    end

    it "saves the monitor and its first version after the definition passed a dry run" do
      target = create_target
      sign_in_as(admin)
      dry_run_then_pass(target, definition)

      send_json(:post, "/api/v1/app/monitors", name: "health", target_id: target.id, definition: definition,
        settings: { interval_minutes: 10, alert_policy: "alert_only", notification_channels: %w[ops] })

      expect(response).to have_http_status(:created), response.body
      monitor = Monitors::Monitor.find_by!(name: "health")
      expect(monitor).to have_attributes(interval_minutes: 10, alert_policy: "alert_only", notification_channels: %w[ops])
      expect(monitor.current_version.number).to eq(1)
      expect(body).to include("held_for_approval" => false)
    end

    it "refuses an out-of-range schedule and an unknown alert policy with the same refusals as the rule service" do
      target = create_target
      sign_in_as(admin)
      dry_run_then_pass(target, definition)

      send_json(:post, "/api/v1/app/monitors", name: "health", target_id: target.id, definition: definition,
        settings: { interval_minutes: 500, alert_policy: "shout" })

      expect(response).to have_http_status(:unprocessable_content)
      expected = Monitors::RuleService.new(dry_run_proof: ->(**) { }).create_monitor(
        name: "health", target: target, definition: definition, settings: { interval_minutes: 500, alert_policy: "shout" }
      ).refusals
      expect(refusal_keys(body.fetch("refusals"))).to eq(direct_keys(expected))
      expect(body.fetch("refusals").map { |refusal| refusal["code"] }).to include("interval_out_of_range", "alert_policy_invalid")
    end

    it "answers not found for a target that does not exist" do
      sign_in_as(admin)

      send_json(:post, "/api/v1/app/monitors", name: "health", target_id: 0, definition: definition)

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "PATCH /:id (update) and the loosening rule" do
    let!(:monitor) { create_monitor_with_version(name: "checkout") }

    before { sign_in_as(admin) }

    it "saves a change that loosens nothing as the current version at once" do
      candidate = monitor.definition.deep_dup
      candidate["steps"][0]["assertions"] << { "id" => "extra", "type" => "body_contains", "value" => "ok" }
      dry_run_then_pass(monitor.target, candidate)

      send_json(:patch, "/api/v1/app/monitors/#{monitor.id}", definition: candidate)

      expect(response).to have_http_status(:ok), response.body
      expect(body).to include("held_for_approval" => false)
      expect(monitor.reload.current_version.number).to eq(2)
    end

    it "holds a loosening change as pending until it is approved, and applies it only then" do
      candidate = without_assertion(monitor.definition, "fast")
      dry_run_then_pass(monitor.target, candidate)

      send_json(:patch, "/api/v1/app/monitors/#{monitor.id}", definition: candidate)

      expect(response).to have_http_status(:ok), response.body
      expect(body).to include("held_for_approval" => true)
      expect(body.fetch("version")).to include("number" => 2, "approval_state" => "pending", "loosening" => true, "current" => false)
      expect(body.fetch("changes").any? { |change| change["loosening"] }).to eq(true)
      expect(monitor.reload.current_version.number).to eq(1)

      get "/api/v1/app/monitors/#{monitor.id}"
      expect(body.fetch("pending_versions")).to eq(1)

      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/versions/2/approve")

      expect(response).to have_http_status(:ok), response.body
      expect(body.fetch("version")).to include("approval_state" => "approved", "current" => true)
      expect(monitor.reload.current_version.number).to eq(2)
      expect(monitor.versions.find_by!(number: 2).decided_by_user_id).to eq(admin.id)
    end

    it "keeps a rejected loosening change out of use for good, and refuses a second decision" do
      candidate = without_assertion(monitor.definition, "fast")
      dry_run_then_pass(monitor.target, candidate)
      send_json(:patch, "/api/v1/app/monitors/#{monitor.id}", definition: candidate)

      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/versions/2/reject", reason: "the budget matters")

      expect(response).to have_http_status(:ok)
      expect(body.fetch("version")).to include("approval_state" => "rejected", "decision_reason" => "the budget matters")
      expect(monitor.reload.current_version.number).to eq(1)

      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/versions/2/approve")

      expect(response).to have_http_status(:conflict)
      expect(body.fetch("refusals").first).to include("code" => "version_not_pending")
      expect(monitor.reload.current_version.number).to eq(1)
    end

    it "refuses an approval the rule service refuses: a version based on an older current version" do
      first = without_assertion(monitor.definition, "fast")
      dry_run_then_pass(monitor.target, first)
      send_json(:patch, "/api/v1/app/monitors/#{monitor.id}", definition: first)
      other = monitor.definition.deep_dup
      other["steps"][0]["assertions"] << { "id" => "extra", "type" => "body_contains", "value" => "ok" }
      dry_run_then_pass(monitor.target, other)
      send_json(:patch, "/api/v1/app/monitors/#{monitor.id}", definition: other)
      expect(monitor.reload.current_version.number).to eq(3)

      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/versions/2/approve")

      expect(response).to have_http_status(:conflict)
      expected = direct.approve(monitor.versions.find_by!(number: 2), actor: admin).refusals
      expect(refusal_keys(body.fetch("refusals"))).to eq(direct_keys(expected))
      expect(monitor.reload.current_version.number).to eq(3)
    end

    it "refuses a change without a dry run and a definition that was never dry-run, as the rule service does" do
      candidate = without_assertion(monitor.definition, "fast")

      send_json(:patch, "/api/v1/app/monitors/#{monitor.id}", definition: candidate)
      expect(response).to have_http_status(:unprocessable_content)
      expect(body.fetch("refusals").first).to include("code" => "dry_run_required")

      send_json(:patch, "/api/v1/app/monitors/#{monitor.id}", definition: monitor.definition)
      expect(response).to have_http_status(:unprocessable_content)
      expect(refusal_keys(body.fetch("refusals"))).to eq(direct_keys(direct.update_monitor(monitor, definition: monitor.definition).refusals))
    end

    it "applies settings at once without a new version" do
      send_json(:patch, "/api/v1/app/monitors/#{monitor.id}", settings: { interval_minutes: 15, after_deploy: true })

      expect(response).to have_http_status(:ok), response.body
      expect(monitor.reload).to have_attributes(interval_minutes: 15, after_deploy: true)
      expect(monitor.versions.count).to eq(1)
      expect(body.fetch("version")).to be_nil
    end

    it "serves the saved definition for the editor" do
      get "/api/v1/app/monitors/#{monitor.id}/definition"

      expect(response).to have_http_status(:ok)
      expect(body.fetch("definition")).to eq(monitor.definition)
      expect(body.fetch("monitor")).to include("id" => monitor.id, "target_id" => monitor.target_id, "interval_minutes" => monitor.interval_minutes)
    end
  end

  describe "controls" do
    let!(:monitor) { create_monitor_with_version(name: "checkout") }

    before { sign_in_as(admin) }

    it "disables a monitor with a reason and an expiry, cancels its runs, and enables it again" do
      run = create_run(monitor, state: "queued")
      expiry = 2.days.from_now.change(usec: 0)

      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/disable", reason: "maintenance", until: expiry.iso8601)

      expect(response).to have_http_status(:ok), response.body
      expect(monitor.reload).to have_attributes(enabled: false, disabled_reason: "maintenance", disabled_until: expiry)
      expect(run.reload.state).to eq("cancelled")

      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/enable")

      expect(response).to have_http_status(:ok)
      expect(monitor.reload).to have_attributes(enabled: true, disabled_reason: nil, disabled_until: nil)
    end

    it "refuses disabling without a reason and with an expiry that is not a time" do
      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/disable", reason: "")
      expect(response).to have_http_status(:unprocessable_content)
      expect(body.fetch("refusals").first).to include("code" => "record_invalid")
      expect(monitor.reload.enabled).to eq(true)

      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/disable", reason: "x", until: "tomorrow-ish")
      expect(response).to have_http_status(:unprocessable_content)
      expect(body.fetch("refusals").first).to include("code" => "disable_expiry_invalid")
    end

    it "disables a step with an expiry at once, and holds a disable without one for approval" do
      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/steps/health/disable", reason: "flaky", until: 1.day.from_now.iso8601)

      expect(response).to have_http_status(:ok), response.body
      expect(body).to include("held_for_approval" => false)
      expect(monitor.reload.current_version.number).to eq(2)
      expect(monitor.definition["steps"][0]).to include("enabled" => false, "disabled_reason" => "flaky")

      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/steps/health/enable")
      expect(response).to have_http_status(:ok), response.body
      expect(monitor.reload.current_version.number).to eq(3)

      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/steps/health/disable", reason: "flaky")

      expect(response).to have_http_status(:ok), response.body
      expect(body).to include("held_for_approval" => true)
      expect(body.fetch("version")).to include("approval_state" => "pending", "loosening" => true)
      expect(monitor.reload.current_version.number).to eq(3)
      expect(monitor.definition["steps"][0]["enabled"]).not_to eq(false)
    end

    it "refuses disabling a step that does not exist or without a reason, as the rule service does" do
      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/steps/ghost/disable", reason: "x")
      expect(response).to have_http_status(:unprocessable_content)
      expect(refusal_keys(body.fetch("refusals"))).to eq(direct_keys(direct.set_step_enabled(monitor, step_id: "ghost", enabled: false, reason: "x").refusals))

      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/steps/health/disable", until: 1.day.from_now.iso8601)
      expect(response).to have_http_status(:unprocessable_content)
      expect(body.fetch("refusals").first).to include("code" => "disable_reason_required")
    end

    it "runs now, and refuses with the run in the way while one is in flight" do
      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/run_now")

      expect(response).to have_http_status(:created), response.body
      run_id = body.dig("run", "id")
      expect(Monitors::Run.find(run_id)).to have_attributes(trigger: "manual", monitor_id: monitor.id)

      send_json(:post, "/api/v1/app/monitors/#{monitor.id}/run_now")

      expect(response).to have_http_status(:conflict)
      expect(body.fetch("refusals").first).to include("code" => "run_in_flight", "fields" => { "run_id" => run_id })
    end

    it "creates no Job, Workflow, Step or Run records of the host" do
      expect { send_json(:post, "/api/v1/app/monitors/#{monitor.id}/run_now") }.not_to change { core_work_counts }
    end
  end

  describe "targets" do
    before { sign_in_as(admin) }

    it "creates and edits a target with allow-list, credential references and revision source" do
      send_json(:post, "/api/v1/app/monitors/targets",
        name: "staging", base_url: "https://staging.example.com", allowed_hosts: [ "api.example.com" ],
        credential_refs: [ { name: "api", credential: "staging-api-token" } ],
        revision_source: { method: "GET", path: "/version", json_path: "$.revision", credential: "api" })

      expect(response).to have_http_status(:created), response.body
      target = Monitors::Target.find_by!(name: "staging")
      expect(target.allowed_hosts).to eq([ "staging.example.com", "api.example.com" ])
      expect(target.credential_refs).to eq([ { "name" => "api", "credential" => "staging-api-token" } ])
      expect(target.revision_source).to include("path" => "/version", "json_path" => "$.revision")

      send_json(:patch, "/api/v1/app/monitors/targets/#{target.id}", base_url: "https://staging2.example.com", revision_source: nil, credential_refs: [])

      expect(response).to have_http_status(:ok), response.body
      expect(target.reload).to have_attributes(base_url: "https://staging2.example.com", revision_source: nil, credential_refs: [])

      get "/api/v1/app/monitors/targets"
      expect(body.fetch("targets").map { |entry| entry["name"] }).to eq([ "staging" ])
    end

    it "refuses what the rule service refuses: an unknown credential, a bad URL, a duplicate name" do
      allow(Monitors::CredentialLookup).to receive(:call).with("ghost").and_return(:missing)
      attributes = { name: "staging", base_url: "ftp://nope", credential_refs: [ { name: "api", credential: "ghost" } ] }

      send_json(:post, "/api/v1/app/monitors/targets", attributes)

      expect(response).to have_http_status(:unprocessable_content)
      expected = direct.create_target(attributes).refusals
      expect(refusal_keys(body.fetch("refusals"))).to eq(direct_keys(expected))
      expect(body.fetch("refusals").map { |refusal| refusal["code"] }).to include("credential_unresolved", "record_invalid")
      expect(Monitors::Target.count).to eq(0)
    end

    it "lists the credentials a target may reference by name and type, never their payload" do
      credential = CredentialStore::Credential.create!(
        name: "staging-api-token", credential_type: "api_token", scope_type: "instance", created_by_id: admin.id, payload: "super-secret"
      )
      allow(Monitors::CredentialLookup).to receive(:choices).and_call_original

      get "/api/v1/app/monitors/targets"

      expect(body.fetch("credentials")).to eq([ { "name" => credential.name, "credential_type" => "api_token" } ])
      expect(response.body).not_to include("super-secret")
    end
  end

  describe "shared modules" do
    before { sign_in_as(admin) }

    it "creates a module and saves edits as new versions" do
      send_json(:post, "/api/v1/app/monitors/shared_modules", name: "helpers", description: "Shared", source: "export const answer = 42")

      expect(response).to have_http_status(:created), response.body
      expect(body.fetch("shared_module")).to include("name" => "helpers", "version_number" => 1)
      record = Monitors::SharedModule.find_by!(name: "helpers")

      send_json(:patch, "/api/v1/app/monitors/shared_modules/#{record.id}", source: "export const answer = 43")

      expect(response).to have_http_status(:ok), response.body
      expect(body.fetch("shared_module")).to include("version_number" => 2, "source" => "export const answer = 43")

      send_json(:patch, "/api/v1/app/monitors/shared_modules/#{record.id}", source: "export const answer = 43")
      expect(response).to have_http_status(:unprocessable_content)
      expect(body.fetch("refusals").first).to include("code" => "no_change")

      get "/api/v1/app/monitors/shared_modules"
      expect(body.fetch("shared_modules").map { |entry| entry["name"] }).to eq([ "helpers" ])
    end

    it "refuses a blank source" do
      send_json(:post, "/api/v1/app/monitors/shared_modules", name: "helpers", source: " ")

      expect(response).to have_http_status(:unprocessable_content)
      expect(body.fetch("refusals").first).to include("code" => "module_source_blank")
    end
  end
end
