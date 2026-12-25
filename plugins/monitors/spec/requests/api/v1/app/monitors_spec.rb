require "rails_helper"
require_relative "../../../../support/monitor_definitions"
require_relative "../../../../support/monitor_runs"
require_relative "../../../../support/monitor_ui"

RSpec.describe "API: /api/v1/app/monitors", :monitors, type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:member) { Factories.user(admin: false) }

  def parse_body = JSON.parse(response.body)

  def rows = parse_body.fetch("monitors").index_by { |row| row.fetch("name") }

  def query(*chips)
    { q: Base64.urlsafe_encode64({ "and" => chips }.to_json, padding: false) }
  end

  before { enable_monitors_plugin }

  describe "GET /" do
    it "lists each monitor with its state, last run, 30-day pass rate and sparkline" do
      healthy = create_monitor_with_version(name: "healthy")
      finished_run(healthy, "passed", ago: 3.hours, duration: 1)
      finished_run(healthy, "passed", ago: 2.hours, duration: 3)
      latest = finished_run(healthy, "passed", ago: 1.hour, duration: 2)
      sign_in_as(admin)

      get "/api/v1/app/monitors"

      expect(response).to have_http_status(:ok)
      row = rows.fetch("healthy")
      expect(row).to include("state" => "passing", "pass_rate" => 1.0, "decided_runs" => 3, "enabled" => true, "version_number" => 1)
      expect(row.fetch("last_run")).to include("id" => latest.id, "state" => "passed", "duration_ms" => 2000)
      expect(row.fetch("durations_ms")).to eq([ 1000, 3000, 2000 ])
      expect(row.fetch("target")).to include("id" => healthy.target_id)
      expect(parse_body).to include("total" => 1, "in_flight_count" => 0)
    end

    it "derives failing, flaky, disabled and unknown from structured run states" do
      failing = create_monitor_with_version(name: "failing")
      finished_run(failing, "passed", ago: 2.hours)
      finished_run(failing, "failed", ago: 1.hour)
      flaky = create_monitor_with_version(name: "flaky")
      finished_run(flaky, "failed", ago: 2.hours)
      finished_run(flaky, "passed", ago: 1.hour)
      disabled = create_monitor_with_version(name: "disabled")
      disabled.update!(enabled: false, disabled_reason: "maintenance")
      create_monitor_with_version(name: "fresh")
      sign_in_as(admin)

      get "/api/v1/app/monitors"

      expect(rows.transform_values { |row| row.fetch("state") })
        .to eq("failing" => "failing", "flaky" => "flaky", "disabled" => "disabled", "fresh" => "unknown")
      expect(rows.fetch("disabled")).to include("enabled" => false, "disabled_reason" => "maintenance")
      expect(rows.fetch("failing").fetch("pass_rate")).to eq(0.5)
    end

    it "never lets a cancelled or interrupted run change a monitor's state" do
      monitor = create_monitor_with_version(name: "steady")
      finished_run(monitor, "passed", ago: 3.hours)
      finished_run(monitor, "interrupted", ago: 2.hours)
      finished_run(monitor, "cancelled", ago: 1.hour)
      sign_in_as(admin)

      get "/api/v1/app/monitors"

      expect(rows.fetch("steady")).to include("state" => "passing", "decided_runs" => 1)
      expect(rows.fetch("steady").fetch("last_run")).to include("state" => "cancelled")
    end

    it "leaves runs older than 30 days out of the pass rate" do
      monitor = create_monitor_with_version(name: "old")
      finished_run(monitor, "failed", ago: 40.days)
      finished_run(monitor, "passed", ago: 1.day)
      sign_in_as(admin)

      get "/api/v1/app/monitors"

      expect(rows.fetch("old")).to include("pass_rate" => 1.0, "decided_runs" => 1)
    end

    it "filters by name and by derived state through the shared filter bar" do
      failing = create_monitor_with_version(name: "checkout")
      finished_run(failing, "failed")
      passing = create_monitor_with_version(name: "login")
      finished_run(passing, "passed")
      sign_in_as(admin)

      get "/api/v1/app/monitors", params: query({ "field" => "state", "op" => "is", "value" => "failing" })
      expect(parse_body.fetch("monitors").map { |row| row.fetch("name") }).to eq([ "checkout" ])

      get "/api/v1/app/monitors", params: query({ "field" => "state", "op" => "is_none_of", "value" => [ "failing" ] })
      expect(parse_body.fetch("monitors").map { |row| row.fetch("name") }).to eq([ "login" ])

      get "/api/v1/app/monitors", params: query({ "field" => "name", "op" => "contains", "value" => "log" })
      expect(parse_body.fetch("monitors").map { |row| row.fetch("name") }).to eq([ "login" ])
      expect(parse_body.fetch("total")).to eq(2)
    end

    it "describes the filter chips for the filter bar" do
      sign_in_as(admin)

      get "/api/v1/app/monitors"

      fields = parse_body.fetch("filter_schema").map { |field| field.fetch("field") }
      expect(fields).to include("name", "state", "alert_policy")
    end

<<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitors_spec.rb
    it "is available to signed-in members" do
========
    it "is reachable by a non-admin user and is not served under /admin" do
      create_monitor_with_version(name: "visible")
>>>>>>>> 9643038886 (Serve Monitors from top-level routes and main nav):plugins/monitors/spec/requests/api/v1/app/monitors/monitors_spec.rb
      sign_in_as(member)

      get "/api/v1/app/monitors"

      expect(response).to have_http_status(:ok)
<<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitors_spec.rb
========
      expect(parse_body.fetch("monitors").map { |m| m["name"] }).to include("visible")

      get "/api/v1/app/admin/monitors"
      expect(response).to have_http_status(:not_found)
>>>>>>>> 9643038886 (Serve Monitors from top-level routes and main nav):plugins/monitors/spec/requests/api/v1/app/monitors/monitors_spec.rb
    end

    it "is not found while the plugin is disabled" do
      PluginRecord.find_by!(name: "monitors").update!(enabled: false)
      sign_in_as(admin)

      get "/api/v1/app/monitors"

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "GET /in_flight" do
    it "lists runs executing now with their current step and elapsed time against the deadline" do
      steps = [
        health_step("id" => "first", "config" => { "method" => "GET", "path" => "/a", "timeout_ms" => 5_000 }),
        health_step("id" => "second", "config" => { "method" => "GET", "path" => "/b", "timeout_ms" => 7_000 })
      ]
      monitor = create_monitor_with_version(name: "busy", definition: definition(*steps))
      run = create_run(monitor, state: "running")
      run.update_columns(started_at: 20.seconds.ago)
      record_result(run, "first", position: 0, duration_ms: 4_000).update_columns(started_at: 15.seconds.ago)
      sign_in_as(admin)

      get "/api/v1/app/monitors/in_flight"

      expect(response).to have_http_status(:ok)
      entry = parse_body.fetch("runs").sole
      expect(entry).to include("id" => run.id, "state" => "running", "completed_steps" => 1, "total_steps" => 2, "deadline_ms" => 12_000)
      expect(entry.fetch("monitor")).to eq("id" => monitor.id, "name" => "busy")
      expect(entry.fetch("elapsed_ms")).to be_between(19_000, 25_000)
      expect(entry.fetch("current_step")).to include("step_id" => "second", "phase" => "steps", "position" => 1, "deadline_ms" => 7_000)
      expect(entry.fetch("current_step").fetch("elapsed_ms")).to be_between(5_000, 15_000)
    end

    it "includes queued runs without a current step and leaves finished and dry runs out" do
      queued_monitor = create_monitor_with_version(name: "waiting")
      queued = create_run(queued_monitor)
      finished_run(create_monitor_with_version(name: "done"), "passed")
      Monitors::RunLauncher.new.dry_run(target: create_target(name: "dry-target"), definition: definition)
      sign_in_as(admin)

      get "/api/v1/app/monitors/in_flight"

      entry = parse_body.fetch("runs").sole
      expect(entry).to include("id" => queued.id, "state" => "queued", "elapsed_ms" => nil, "current_step" => nil)
    end

    it "does not load each run's target separately" do
      create_run(create_monitor_with_version(name: "busy-one"), state: "running")
      sign_in_as(admin)
      count_target_queries = lambda do
        queries = []
        callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/FROM ["`]?monitors_targets["`]?/) }
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { get "/api/v1/app/monitors/in_flight" }
        queries.size
      end
      baseline = count_target_queries.call

      create_run(create_monitor_with_version(name: "busy-two"), state: "running")
      create_run(create_monitor_with_version(name: "busy-three"), state: "running")

      expect(count_target_queries.call).to eq(baseline)
      expect(parse_body.fetch("runs").size).to eq(3)
    end

    it "counts in-flight runs on the list" do
      create_run(create_monitor_with_version(name: "busy"), state: "running")
      sign_in_as(admin)

      get "/api/v1/app/monitors"

      expect(parse_body.fetch("in_flight_count")).to eq(1)
    end

    it "never creates core work" do
      create_run(create_monitor_with_version(name: "busy"), state: "running")
      sign_in_as(admin)
      before = core_work_counts

      get "/api/v1/app/monitors"
      get "/api/v1/app/monitors/in_flight"

      expect(core_work_counts).to eq(before)
    end
  end
end
