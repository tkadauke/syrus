require "rails_helper"
<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
require_relative "../../../../support/monitor_definitions"
require_relative "../../../../support/monitor_runs"
require_relative "../../../../support/monitor_ui"
=======
require_relative "../../../../../support/monitor_definitions"
require_relative "../../../../../support/monitor_runs"
require_relative "../../../../../support/monitor_ui"
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb

RSpec.describe "API: the monitor page, its history and versions", :monitors, type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:member) { Factories.user(admin: false) }

  def parse_body = JSON.parse(response.body)

  before { enable_monitors_plugin }

  describe "GET /monitors/:id" do
    it "returns the steps with assertions, schedule, alert policy and enabled state" do
      monitor = create_monitor_with_version(name: "checkout")
      monitor.update!(interval_minutes: 10, after_deploy: true, alert_policy: "alert_only", notification_channels: %w[ops])
      finished_run(monitor, "passed")
      sign_in_as(admin)

<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
      get "/api/v1/app/monitors/#{monitor.id}"
=======
      get "/api/v1/app/admin/monitors/#{monitor.id}"
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("monitor")).to include(
        "id" => monitor.id, "name" => "checkout", "state" => "passing", "enabled" => true, "interval_minutes" => 10,
        "after_deploy" => true, "alert_policy" => "alert_only", "notification_channels" => [ "ops" ],
        "version_number" => 1, "pass_rate" => 1.0
      )
      expect(parse_body.fetch("monitor").fetch("target")).to include("id" => monitor.target_id, "base_url" => "https://staging.example.com")
      step = parse_body.fetch("steps").sole
      expect(step).to include("id" => "health", "type" => "http", "enabled" => true, "position" => 0)
      expect(step.fetch("assertions").map { |assertion| assertion["id"] }).to eq(%w[status_ok state_ok fast])
      expect(parse_body.fetch("teardown")).to eq([])
    end

    it "reports a disabled monitor and a disabled step with their reasons" do
      steps = [ health_step("enabled" => false, "disabled_reason" => "flaky upstream") ]
      monitor = create_monitor_with_version(name: "paused", definition: definition(*steps))
      monitor.update!(enabled: false, disabled_reason: "maintenance")
      sign_in_as(admin)

<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
      get "/api/v1/app/monitors/#{monitor.id}"
=======
      get "/api/v1/app/admin/monitors/#{monitor.id}"
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb

      expect(parse_body.fetch("monitor")).to include("enabled" => false, "state" => "disabled", "disabled_reason" => "maintenance")
      expect(parse_body.fetch("steps").sole).to include("enabled" => false, "disabled_reason" => "flaky upstream")
    end

<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
    it "carries an empty incidents panel for a monitor with no incident" do
      monitor = create_monitor_with_version(name: "quiet")
      sign_in_as(admin)

      get "/api/v1/app/monitors/#{monitor.id}"

      expect(parse_body.fetch("incidents")).to eq("available" => true, "open" => [], "past" => [])
=======
    it "carries an empty incidents panel until incident records exist" do
      monitor = create_monitor_with_version(name: "quiet")
      sign_in_as(admin)

      get "/api/v1/app/admin/monitors/#{monitor.id}"

      expect(parse_body.fetch("incidents")).to eq("available" => false, "open" => [], "past" => [])
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb
    end

    it "counts the versions waiting for approval" do
      monitor = create_monitor_with_version(name: "held")
      monitor.versions.create!(number: 2, base_version: monitor.current_version, definition: definition, loosening: true, approval_state: "pending")
      sign_in_as(admin)

<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
      get "/api/v1/app/monitors/#{monitor.id}"
=======
      get "/api/v1/app/admin/monitors/#{monitor.id}"
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb

      expect(parse_body.fetch("pending_versions")).to eq(1)
    end

<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
    it "answers 404 for an unknown monitor and serves a non-admin user" do
      monitor = create_monitor_with_version(name: "secret")
      sign_in_as(admin)
      get "/api/v1/app/monitors/0"
      expect(response).to have_http_status(:not_found)

      sign_in_as(member)
      get "/api/v1/app/monitors/#{monitor.id}"
      expect(response).to have_http_status(:ok)
=======
    it "answers 404 for an unknown monitor and 403 for a non-admin" do
      monitor = create_monitor_with_version(name: "secret")
      sign_in_as(admin)
      get "/api/v1/app/admin/monitors/0"
      expect(response).to have_http_status(:not_found)

      sign_in_as(member)
      get "/api/v1/app/admin/monitors/#{monitor.id}"
      expect(response).to have_http_status(:forbidden)
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb
    end

    it "is not found while the plugin is disabled" do
      monitor = create_monitor_with_version(name: "off")
      PluginRecord.find_by!(name: "monitors").update!(enabled: false)
      sign_in_as(admin)

<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
      get "/api/v1/app/monitors/#{monitor.id}"
=======
      get "/api/v1/app/admin/monitors/#{monitor.id}"
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "GET /monitors/:id/history" do
    it "classifies runs as passes, flakes, failures, cancelled and interrupted, newest first" do
      monitor = create_monitor_with_version(name: "timeline")
      passed = finished_run(monitor, "passed", ago: 6.hours)
      flaked = finished_run(monitor, "failed", ago: 5.hours)
      finished_run(monitor, "passed", ago: 5.hours - 1.minute, trigger: "confirmation_repeat", repeat_of: flaked)
      failed = finished_run(monitor, "failed", ago: 3.hours)
      cancelled = finished_run(monitor, "cancelled", ago: 2.hours)
      interrupted = finished_run(monitor, "interrupted", ago: 1.hour)
      record_result(failed, "health", "assertion_failed", fields: { "assertion" => "status_ok", "expected" => 200, "actual" => 500, "observed_at" => "response" })
      sign_in_as(admin)

<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
      get "/api/v1/app/monitors/#{monitor.id}/history"
=======
      get "/api/v1/app/admin/monitors/#{monitor.id}/history"
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb

      expect(response).to have_http_status(:ok)
      kinds = parse_body.fetch("runs").to_h { |run| [ run.fetch("id"), run.fetch("kind") ] }
      expect(kinds).to include(passed.id => "passed", flaked.id => "flaked", failed.id => "failed", cancelled.id => "cancelled", interrupted.id => "interrupted")
      expect(parse_body.fetch("runs").map { |run| run["id"] }).to eq(parse_body.fetch("runs").map { |run| run["id"] }.sort.reverse)
      entry = parse_body.fetch("runs").find { |run| run["id"] == failed.id }
      expect(entry).to include("failed_step_id" => "health", "failed_outcome" => "assertion_failed", "version_number" => 1, "duration_ms" => 2000)
    end

    it "plots the duration of each step over the runs, oldest first, leaving skipped steps out" do
      monitor = create_monitor_with_version(name: "durations")
      older = finished_run(monitor, "passed", ago: 2.hours)
      newer = finished_run(monitor, "failed", ago: 1.hour)
      record_result(older, "health", duration_ms: 100)
      record_result(newer, "health", "timeout", fields: { "deadline" => 5000, "last_state" => nil }, duration_ms: 5000)
      record_result(newer, "second", "skipped", fields: { "reason" => "earlier_step_failed" }, position: 1, duration_ms: 0)
      sign_in_as(admin)

<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
      get "/api/v1/app/monitors/#{monitor.id}/history"
=======
      get "/api/v1/app/admin/monitors/#{monitor.id}/history"
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb

      series = parse_body.fetch("step_durations")
      expect(series.map { |entry| entry["step_id"] }).to eq([ "health" ])
      expect(series.sole.fetch("points").map { |point| [ point["run_id"], point["duration_ms"], point["outcome"] ] })
        .to eq([ [ older.id, 100, "passed" ], [ newer.id, 5000, "timeout" ] ])
    end

    it "leaves dry runs and other monitors' runs out and pages with before_id" do
      monitor = create_monitor_with_version(name: "paged")
      other = create_monitor_with_version(name: "other")
      finished_run(other, "passed")
      runs = Array.new(3) { |index| finished_run(monitor, "passed", ago: (3 - index).hours) }
      Monitors::RunLauncher.new.dry_run(target: create_target(name: "dry-target"), definition: definition)
      sign_in_as(admin)

<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
      get "/api/v1/app/monitors/#{monitor.id}/history", params: { limit: 2 }
      first_page = parse_body
      get "/api/v1/app/monitors/#{monitor.id}/history", params: { limit: 2, before_id: first_page.fetch("next_before_id") }
=======
      get "/api/v1/app/admin/monitors/#{monitor.id}/history", params: { limit: 2 }
      first_page = parse_body
      get "/api/v1/app/admin/monitors/#{monitor.id}/history", params: { limit: 2, before_id: first_page.fetch("next_before_id") }
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb

      expect(first_page.fetch("runs").map { |run| run["id"] }).to eq([ runs[2].id, runs[1].id ])
      expect(first_page.fetch("next_before_id")).to eq(runs[1].id)
      expect(parse_body.fetch("runs").map { |run| run["id"] }).to eq([ runs[0].id ])
      expect(parse_body.fetch("next_before_id")).to be_nil
    end

    it "does not load the step results of each run separately" do
      monitor = create_monitor_with_version(name: "queries")
      record_result(finished_run(monitor, "passed", ago: 4.hours), "health")
      sign_in_as(admin)
      count = lambda do
        queries = []
        callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/FROM ["`]?monitors_step_results["`]?/) }
<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { get "/api/v1/app/monitors/#{monitor.id}/history" }
=======
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { get "/api/v1/app/admin/monitors/#{monitor.id}/history" }
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb
        queries.size
      end
      baseline = count.call
      3.times { |index| record_result(finished_run(monitor, "passed", ago: (index + 1).hours), "health") }

      expect(count.call).to eq(baseline)
    end
  end

  describe "GET /monitors/:id/versions and /diff" do
    let(:monitor) { create_monitor_with_version(name: "versioned") }

    def add_version(number, definition:, **attributes)
      monitor.versions.create!({ number: number, base_version: monitor.versions.find_by(number: number - 1), definition: definition }.merge(attributes))
    end

    it "lists versions newest first and marks the pending and current ones" do
      loosened = definition(health_step("assertions" => []))
      add_version(2, definition: loosened, loosening: true, approval_state: "pending", changes_summary: [ { "kind" => "assertion_removed", "loosening" => true } ])
      sign_in_as(admin)

<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
      get "/api/v1/app/monitors/#{monitor.id}/versions"
=======
      get "/api/v1/app/admin/monitors/#{monitor.id}/versions"
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb

      versions = parse_body.fetch("versions")
      expect(versions.map { |version| version["number"] }).to eq([ 2, 1 ])
      expect(versions.first).to include("approval_state" => "pending", "pending" => true, "loosening" => true, "current" => false, "base_number" => 1, "changes_count" => 1, "loosening_changes_count" => 1)
      expect(versions.last).to include("current" => true, "pending" => false, "approval_state" => "not_required")
    end

<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
    it "does not load each version's base version separately" do
      add_version(2, definition: definition(health_step("assertions" => [])))
      sign_in_as(admin)
      count = lambda do
        queries = []
        callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/FROM ["`]?monitors_monitor_versions["`]?/) }
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { get "/api/v1/app/monitors/#{monitor.id}/versions" }
        queries.size
      end
      baseline = count.call
      add_version(3, definition: definition(health_step("assertions" => [])))
      add_version(4, definition: definition(health_step("assertions" => [])))

      expect(count.call).to eq(baseline)
    end

=======
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb
    it "returns the structured diff between any two versions, marking loosening changes" do
      add_version(2, definition: definition(health_step("assertions" => health_step["assertions"].first(2))), loosening: true, approval_state: "pending")
      add_version(3, definition: definition(health_step("assertions" => health_step["assertions"].first(2), "config" => { "method" => "GET", "path" => "/healthz", "timeout_ms" => 5_000 })))
      sign_in_as(admin)

<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
      get "/api/v1/app/monitors/#{monitor.id}/diff", params: { from: 1, to: 3 }
=======
      get "/api/v1/app/admin/monitors/#{monitor.id}/diff", params: { from: 1, to: 3 }
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("loosening" => true)
      expect(parse_body.fetch("from")).to include("number" => 1)
      expect(parse_body.fetch("to")).to include("number" => 3)
      changes = parse_body.fetch("changes")
      expect(changes.map { |change| change["kind"] }).to contain_exactly("assertion_removed", "step_config_changed")
      removed = changes.find { |change| change["kind"] == "assertion_removed" }
      expect(removed).to include("step_id" => "health", "assertion_id" => "fast", "loosening" => true)
      expect(removed.fetch("before")).to include("id" => "fast")
    end

    it "reports no loosening for a change that only adds an assertion and works in either direction" do
      extra = { "id" => "has_body", "type" => "body_contains", "value" => "ok" }
      add_version(2, definition: definition(health_step("assertions" => health_step["assertions"] + [ extra ])))
      sign_in_as(admin)

<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
      get "/api/v1/app/monitors/#{monitor.id}/diff", params: { from: 1, to: 2 }
      expect(parse_body).to include("loosening" => false)
      expect(parse_body.fetch("changes").sole).to include("kind" => "assertion_added", "assertion_id" => "has_body")

      get "/api/v1/app/monitors/#{monitor.id}/diff", params: { from: 2, to: 1 }
=======
      get "/api/v1/app/admin/monitors/#{monitor.id}/diff", params: { from: 1, to: 2 }
      expect(parse_body).to include("loosening" => false)
      expect(parse_body.fetch("changes").sole).to include("kind" => "assertion_added", "assertion_id" => "has_body")

      get "/api/v1/app/admin/monitors/#{monitor.id}/diff", params: { from: 2, to: 1 }
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb
      expect(parse_body).to include("loosening" => true)
    end

    it "answers 404 for a version the monitor does not have and for a missing parameter" do
      sign_in_as(admin)

<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_page_spec.rb
      get "/api/v1/app/monitors/#{monitor.id}/diff", params: { from: 1, to: 9 }
      expect(response).to have_http_status(:not_found)
      expect(parse_body.dig("error", "code") || parse_body["code"]).to eq("version_not_found")

      get "/api/v1/app/monitors/#{monitor.id}/diff", params: { from: 1 }
      expect(response).to have_http_status(:not_found)
    end

    it "is reachable by a non-admin user" do
      sign_in_as(member)

      get "/api/v1/app/monitors/#{monitor.id}/versions"

      expect(response).to have_http_status(:ok)
=======
      get "/api/v1/app/admin/monitors/#{monitor.id}/diff", params: { from: 1, to: 9 }
      expect(response).to have_http_status(:not_found)
      expect(parse_body.dig("error", "code") || parse_body["code"]).to eq("version_not_found")

      get "/api/v1/app/admin/monitors/#{monitor.id}/diff", params: { from: 1 }
      expect(response).to have_http_status(:not_found)
    end

    it "requires an administrator" do
      sign_in_as(member)

      get "/api/v1/app/admin/monitors/#{monitor.id}/versions"

      expect(response).to have_http_status(:forbidden)
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions):plugins/monitors/spec/requests/api/v1/app/admin/monitor_page_spec.rb
    end
  end
end
