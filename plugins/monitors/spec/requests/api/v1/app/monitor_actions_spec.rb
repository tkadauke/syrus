require "rails_helper"
require_relative "../../../../support/monitor_definitions"
require_relative "../../../../support/monitor_runs"
require_relative "../../../../support/monitor_ui"
require_relative "../../../../support/monitor_investigations"
require_relative "../../../../support/monitor_tools"

RSpec.describe "Monitors actions", :monitors, type: :request do
  let(:user) { Factories.user(admin: true) }
  let(:monitor) { investigated_monitor(alert_policy: "alert_only") }
  let(:base) { "/api/v1/app/monitors" }

  before do
    enable_monitors_plugin
    sign_in_as(user)
  end

  def current
    get "#{base}/#{monitor.id}"
    response.parsed_body.fetch("monitor").fetch("action_target")
  end

  def read(key = nil, selected: current, account: user.id, **extra)
    params = { provider: "monitors.checks", account:, route: "/monitors", selection: [], current: selected, command: key, query: "" }
    post "/api/v1/app/actions/#{key ? 'lookup' : 'discover'}", params: params.merge(extra).compact, as: :json
    expect(response.status).to eq(200), response.body
    expect(response.parsed_body["failed"]).to be(false)
    response.parsed_body.fetch("rows")
  end

  def prepare(key, target = read(key).sole)
    { account: user.id, key:, target: target.slice("type", "id", "revision") }
  end

  def submit(path, action, **fields)
    post "#{base}/#{path}", params: fields.merge(monitor_action: action), as: :json
  end

  it "hands a new monitor to the editor only for the current account while enabled" do
    expect(read(selected: nil).pluck("key")).to include("new_monitor")
    action = { account: user.id, key: "new_monitor" }
    post "#{base}/action_preview", params: action, as: :json
    expect(response.status).to eq(200)
    expect(Monitors::Monitor.all).to be_empty
    post "#{base}/action_preview", params: action.merge(account: -1), as: :json
    expect(response.status).to eq(409)
    PluginRecord.find_by!(name: "monitors").update!(enabled: false)
    post "#{base}/action_preview", params: action, as: :json
    expect(response.status).to eq(404)
    post "/api/v1/app/actions/discover", params: { provider: "monitors.checks", account: user.id, route: "/", selection: [] }, as: :json
    expect(response.status).to eq(409)
  end

  it "discovers scoped actions, launches exactly the chosen live monitor and explains collisions" do
    expect(read.pluck("key")).to include("edit_monitor", "dry_run", "run_now", "disable_monitor", "disable_step", "deploy")
    expect(read.pluck("key")).not_to include("enable_monitor", "enable_step", "repeat_run", "approve_version")
    target = read("run_now", selected: nil, query: monitor.name).sole
    action = prepare("run_now", target)
    submit("#{monitor.id}/run_now", action)
    expect(response.status).to eq(201), response.body
    expect(monitor.runs.sole).to have_attributes(trigger: "manual", monitor_version_id: monitor.current_version_id)
    expect(read).to include(include("key" => "run_now", "disabled" => be_present))
    expect(read("run_now")).to be_empty
  end

  it "rejects another monitor, changed target, wrong account and plugin disablement after discovery" do
    action = prepare("run_now", current)
    other = create_monitor_with_version
    submit("#{other.id}/run_now", action)
    expect(response.status).to eq(409)
    submit("#{monitor.id}/run_now", action.merge(account: -1))
    expect(response.status).to eq(409)
    monitor.target.update!(name: "changed")
    submit("#{monitor.id}/run_now", action)
    expect(response.status).to eq(409)
    expect(read(selected: action[:target]).pluck("key")).not_to include("run_now")
    fresh = prepare("run_now", current)
    PluginRecord.find_by!(name: "monitors").update!(enabled: false)
    submit("#{monitor.id}/run_now", fresh)
    expect(response.status).to eq(404)
    expect(Monitors::Run.history).to be_empty
  end

  it "retires an expired timed disable from approval but leaves it rejectable" do
    deadline = 10.minutes.from_now.change(usec: 0)
    submit("#{monitor.id}/disable", prepare("disable_monitor", current), reason: "maintenance", until: deadline.iso8601)
    version = monitor.versions.pending.sole
    action = prepare("approve_version")
    path = "#{monitor.id}/versions/#{version.number}"
    travel_to(deadline) do
      get "#{base}/#{monitor.id}/versions"
      expect(response.parsed_body.fetch("versions").find { |row| row["number"] == version.number }["approval_blocked"]).to be_present
      expect(read("approve_version")).to be_empty
      expect(read.pluck("key")).not_to include("approve_version")
      post "#{base}/action_preview", params: action, as: :json
      expect(response.status).to eq(409)
      submit("#{path}/approve", action)
      expect(response.parsed_body.dig("error", "code")).to eq("stale_action")
      post "#{base}/#{path}/approve", as: :json
      expect(response.parsed_body.dig("error", "code")).to eq("disable_expired")
      expect(version.reload).to be_pending
      expect(monitor.reload.current_version_id).to eq(version.base_version_id)
      expect(monitor).to be_enabled
      submit("#{path}/reject", prepare("reject_version"))
      expect(version.reload).to be_rejected
    end
  end

  it "keeps older approvals discoverable after a newer step disable expires" do
    submit("#{monitor.id}/disable", prepare("disable_monitor", current), reason: "maintenance")
    earlier = prepare("approve_version")
    deadline = 5.minutes.from_now.change(usec: 0)
    submit("#{monitor.id}/steps/health/disable", prepare("disable_step"), reason: "maintenance", until: deadline.iso8601)
    later = monitor.versions.pending.order(:number).last
    expect("#{monitor.id}:#{later.number}").not_to eq(earlier[:target]["id"])
    expect(read("approve_version").pluck("id")).to include("#{monitor.id}:#{later.number}")
    travel_to(deadline) do
      expect(read.pluck("key")).to include("approve_version")
      expect(read("approve_version").pluck("id")).to eq([ earlier[:target]["id"] ])
    end
  end

  it "refuses template propagation when a sibling joins or changes after review" do
    submit("templates", prepare("new_template", current), name: "probe", definition:, variable_names: [])
    template = Monitors::Template.find_by!(name: "probe")
    monitor.update!(template:, template_variables: {})
    edit = prepare("edit_template", current)
    sibling = investigated_monitor
    changed = definition
    changed["steps"].first["config"]["path"] = "/health/live"
    [ { template: template, template_variables: {} }, { interval_minutes: 17 } ].each do |change|
      post "#{base}/action_preview", params: edit, as: :json
      expect(response.status).to eq(200)
      get "#{base}/templates"
      edit[:template_revision] = response.parsed_body.fetch("templates").sole.fetch("template_revision")
      sibling.update!(change)
      expect do
        patch "#{base}/templates/#{template.id}", params: { definition: changed, variable_names: [], monitor_action: edit }, as: :json
      end.not_to change { [ template.versions.count, monitor.versions.count, sibling.versions.count ] }
      expect(response.status).to eq(409)
      expect(response.parsed_body.dig("error", "code")).to eq("stale_action")
      edit = prepare("edit_template", current)
    end
  end

  it "keeps a reasoned disable pending until the selected version is approved" do
    submit("#{monitor.id}/disable", prepare("disable_monitor", current), reason: "maintenance")
    expect(response.parsed_body["held_for_approval"]).to be(true)
    version = monitor.versions.pending.sole
    expect(monitor.reload).to be_enabled
    action = prepare("approve_version")
    submit("#{monitor.id}/versions/#{version.number}/approve", action)
    expect(response.status).to eq(200), response.body
    expect(monitor.reload).not_to be_enabled
    submit("#{monitor.id}/versions/#{version.number}/approve", action)
    expect(response.status).to eq(409)
    submit("#{monitor.id}/enable", prepare("enable_monitor", current))
    expect(monitor.reload).to be_enabled
  end

  it "scopes repeats and artifacts to the selected history, excluding dry runs and other monitors" do
    run = finished_run(monitor, "passed")
    artifact = record_result(run, "health").artifacts.create!(kind: "console_log", content: "ok", byte_size: 2)
    finished_run(create_monitor_with_version, "passed")
    get "#{base}/runs/#{run.id}"
    focus = response.parsed_body.dig("run", "action_focus")
    other = finished_run(monitor, "passed")
    record_result(other, "health").artifacts.create!(kind: "console_log", content: "other", byte_size: 5)
    download = read("download_artifact", focus:).sole
    expect(download["id"]).to eq("#{monitor.id}:#{artifact.id}")
    post "#{base}/action_preview", params: prepare("download_artifact", download), as: :json
    expect(response.parsed_body).to include("run_id" => run.id, "child" => artifact.id.to_s)
    get "#{base}/runs/#{run.id}/artifacts/#{artifact.id}"
    expect(response.body).to eq("ok")
    action = prepare("repeat_run", read("repeat_run", focus:).sole)
    submit("runs/#{run.id}/run_again", action)
    expect(response.status).to eq(201), response.body
    expect(monitor.runs.order(:id).last).to have_attributes(trigger: "manual", monitor_version_id: run.monitor_version_id)
  end

  it "requires repository write access for investigations and binds acknowledgements to one open failure" do
    failure = incident_for(monitor)
    action = prepare("acknowledge")
    expect(read("investigate").sole["id"]).to eq("#{monitor.id}:#{failure.id}")
    member = Factories.user(admin: false)
    sign_in_as(member)
    expect(read(account: member.id).pluck("key")).not_to include("investigate", "deploy")
    sign_in_as(user)
    submit("#{monitor.id}/failures/#{failure.id}/acknowledge", action, reason: "triaged")
    expect(failure.reload.acknowledgement_reason).to eq("triaged")
    expect(read("acknowledge")).to be_empty
  end

  it "checks the editor target and keeps a dry run out of history" do
    action = prepare("dry_run", current)
    submit("dry_run", action, definition:, target_id: create_target.id)
    expect(response.status).to eq(409)
    expect(Monitors::Run.dry_runs).to be_empty
    submit("dry_run", action, definition:, target_id: monitor.target_id)
    expect(response.status).to eq(201), response.body
    expect(Monitors::Run.dry_runs.sole.target).to eq(monitor.target)
    expect(monitor.runs).to be_empty
    patch "#{base}/#{monitor.id}", params: { monitor_action: prepare("edit_monitor", current), settings: { interval_minutes: 17 } }, as: :json
    expect(monitor.reload.interval_minutes).to eq(17)
  end

  it "binds step changes to the exact version and retains dry-run proof on enable" do
    disable = prepare("disable_step")
    submit("#{monitor.id}/steps/other/disable", disable, reason: "unstable")
    expect(response.status).to eq(409)
    submit("#{monitor.id}/steps/health/disable", disable, reason: "unstable")
    expect(response.parsed_body["held_for_approval"]).to be(true)
    version = monitor.versions.pending.sole
    expect(read.pluck("key")).to include("compare_versions", "reject_version")
    submit("#{monitor.id}/versions/#{version.number}/approve", prepare("approve_version"))
    expect(monitor.reload.current_version).to eq(version)
    enable = prepare("enable_step")
    submit("#{monitor.id}/steps/health/enable", enable)
    expect(response.parsed_body.dig("error", "code")).to eq("dry_run_required")
    enabled = monitor.definition.deep_dup
    enabled["steps"].first.merge!("enabled" => true, "disabled_reason" => nil, "disabled_until" => nil)
    prove_dry_run(monitor.target, enabled)
    submit("#{monitor.id}/steps/health/enable", enable)
    expect(monitor.reload.definition["steps"].first["enabled"]).to be(true)
    submit("#{monitor.id}/steps/health/disable", disable, reason: "old selection")
    expect(response.status).to eq(409)
  end

  it "rejects the selected pending version without changing the live definition" do
    submit("#{monitor.id}/disable", prepare("disable_monitor", current), reason: "maintenance")
    version = monitor.versions.pending.sole
    submit("#{monitor.id}/versions/#{version.number}/reject", prepare("reject_version"))
    expect(version.reload).to be_rejected
    expect(monitor.reload).to be_enabled
  end

  it "announces a revision only with the selected administrator's token and target" do
    action = prepare("deploy", current)
    path = "/api/v1/admin/monitors/targets/#{monitor.target_id}/deploys"
    payload = { revision: "rev-one", monitor_action: action }
    post path, params: payload, as: :json
    expect(response.status).to eq(401)
    other = Factories.user(admin: true)
    post path, params: payload, headers: { "Authorization" => "Bearer #{other.generate_api_token!}" }, as: :json
    expect(response.status).to eq(409)
    post path, params: payload, headers: { "Authorization" => "Bearer #{user.generate_api_token!}" }, as: :json
    expect(response.status).to eq(201), response.body
    expect(monitor.target.reload.observed_revision).to eq("rev-one")
  end

  it "offers only attached modules, and refuses an obsolete module choice" do
    submit("modules", prepare("new_module", current), name: "helpers", source: "export const value = 1")
    expect(response.status).to eq(201), response.body
    shared = Monitors::SharedModule.find_by!(name: "helpers")
    expect(read("edit_module")).to be_empty
    attached = create_monitor_with_version(definition: definition(modules: [ { "name" => shared.name, "version" => 1 } ]))
    action = prepare("edit_module", read("edit_module", selected: Monitors::ActionProvider.identity(attached)).sole)
    path = "#{base}/modules/#{shared.id}"
    patch path, params: { source: "export const value = 2", monitor_action: action }, as: :json
    expect(shared.reload.current_version.source).to include("value = 2")
    patch path, params: { source: "export const value = 3", monitor_action: action }, as: :json
    expect(response.status).to eq(409)
  end

  it "refuses a repository link after the selected repository is no longer writable" do
    member = Factories.user(admin: false)
    membership = investigation_repository.repository_memberships.create!(user: member, role: "write")
    sign_in_as(member)
    action = { key: "new_target", target: current, account: member.id }
    membership.update!(role: "read")
    submit("targets", action, name: "restricted", base_url: "https://example.com", allowed_hosts: [ "example.com" ], repository_id: investigation_repository.id)
    expect(response.status).to eq(409)
    expect(Monitors::Target.where(name: "restricted")).not_to exist
  end

  it "opens the linked target and template only, and creates independent records" do
    submit("targets", prepare("new_target", current), name: "new-target", base_url: "https://example.com", allowed_hosts: [ "example.com" ])
    expect(response.status).to eq(201), response.body
    other = Monitors::Target.find_by!(name: "new-target")
    action = prepare("edit_target", current)
    patch "#{base}/targets/#{other.id}", params: { name: "wrong", monitor_action: action }, as: :json
    expect(response.status).to eq(409)
    patch "#{base}/targets/#{monitor.target_id}", params: { name: "renamed", credential_refs: [], monitor_action: action }, as: :json
    expect(monitor.target.reload.name).to eq("renamed")
    submit("templates", prepare("new_template", current), name: "probe", definition:, variable_names: [])
    expect(response.status).to eq(201), response.body
    template = Monitors::Template.find_by!(name: "probe")
    expect(read.pluck("key")).not_to include("edit_template")
    monitor.update!(template:, template_variables: {})
    edit = prepare("edit_template", current)
    post "#{base}/action_preview", params: edit, as: :json
    expect(response.status).to eq(200), response.body
    expect(response.parsed_body["template_id"]).to eq(template.id)
    get "#{base}/templates"
    edit[:template_revision] = response.parsed_body.fetch("templates").sole.fetch("template_revision")
    changed = definition
    changed["steps"].first["config"]["path"] = "/health/live"
    patch "#{base}/templates/#{template.id}", params: { definition: changed, variable_names: [], monitor_action: edit }, as: :json
    expect(response.status).to eq(200), response.body
    expect(template.reload.current_version.definition).to eq(changed)
    post "#{base}/action_preview", params: edit, as: :json
    expect(response.status).to eq(409)
  end

  it "retires a focused alert when repository access changes or the failure is no longer current" do
    failure = incident_for(monitor)
    get "#{base}/#{monitor.id}"
    focus = response.parsed_body.dig("failures", "open").sole.fetch("action_focus")
    member = Factories.user(admin: false)
    membership = investigation_repository.repository_memberships.create!(user: member, role: "write")
    sign_in_as(member)
    expect(read("investigate", account: member.id, focus:).sole["id"]).to eq(focus["id"])
    membership.update!(role: "read")
    submit("#{monitor.id}/failures/#{failure.id}/investigate", { account: member.id, key: "investigate", target: focus })
    expect(response.status).to eq(409)
    expect(failure.reload.investigation).to be_nil
    2.times { failure.record_pass! }
    expect(read("acknowledge", account: member.id, focus:)).to be_empty
  end

  %w[accept reject].each do |verb|
    it "starts an authorized investigation and allows one #{verb} decision on its reported proposal" do
      failure = incident_for(monitor)
      path = "#{monitor.id}/failures/#{failure.id}"
      submit("#{path}/investigate", prepare("investigate"))
      expect(response.status).to eq(200), response.body
      investigation = failure.reload.investigation
      expect(read("investigate")).to be_empty
      expect(read("#{verb}_investigation")).to be_empty
      expect(report(investigation)).to be_ok
      decision = prepare("#{verb}_investigation")
      submit("#{path}/investigation/#{verb}", decision)
      expect(response.status).to eq(200), response.body
      expect(investigation.reload.decision).to eq("#{verb}ed")
      submit("#{path}/investigation/#{verb}", decision)
      expect(response.status).to eq(409)
    end
  end
end
