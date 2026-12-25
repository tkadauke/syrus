require "rails_helper"
require_relative "../../../../support/monitor_definitions"
require_relative "../../../../support/monitor_runs"

RSpec.describe "API: /api/v1/app/monitors", :monitors, type: :request do
  before(:all) { ensure_solid_queue_test_tables! }
  after(:all) { drop_solid_queue_test_tables! }
  before { clear_solid_queue_test_tables! }

  let!(:admin) { Factories.user(admin: true) }
  let(:member) { Factories.user(admin: false) }

  def parse_body = JSON.parse(response.body)

  def finish(run, state, duration: 2.seconds)
    run.update_columns(state: state, started_at: run.queued_at, finished_at: run.queued_at + duration, in_flight_monitor_id: nil)
  end

  def encoded(tree) = Base64.urlsafe_encode64(JSON.generate(tree), padding: false)

  before do
    PluginRecord.find_or_create_by!(name: "monitors").update!(enabled: true, disableable: true)
    sign_in_as(admin)
  end

  describe "GET /monitors" do
    it "lists each monitor with its state, last run, pass rate and sparkline" do
      monitor = create_monitor_with_version(name: "checkout")
      finish(create_run(monitor), "passed")
      failing = create_monitor_with_version(name: "login")
      finish(create_run(failing), "failed")

      get "/api/v1/app/monitors"

      expect(response).to have_http_status(:ok)
      rows = parse_body.fetch("monitors").index_by { |row| row.fetch("name") }
      expect(rows.keys).to eq(%w[checkout login])
      expect(rows.fetch("checkout")).to include("state" => "passing", "pass_rate_30d" => 1.0, "runs_30d" => 1, "durations_ms" => [ 2000 ])
      expect(rows.fetch("checkout").fetch("last_run")).to include("state" => "passed")
      expect(rows.fetch("login")).to include("state" => "failing", "pass_rate_30d" => 0.0)
      expect(parse_body.fetch("filter_schema").map { |field| field.fetch("field") }).to include("name", "state", "alert_policy")
      expect(parse_body.fetch("pagination")).to include("total" => 2, "page" => 1)
    end

    it "filters by state with the shared filter tree" do
      finish(create_run(create_monitor_with_version(name: "checkout")), "passed")
      finish(create_run(create_monitor_with_version(name: "login")), "failed")

      get "/api/v1/app/monitors", params: { q: encoded({ "and" => [ { "field" => "state", "op" => "is", "value" => "failing" } ] }) }

      expect(parse_body.fetch("monitors").map { |row| row.fetch("name") }).to eq([ "login" ])
    end

    it "filters by name" do
      create_monitor_with_version(name: "checkout")
      create_monitor_with_version(name: "login")

      get "/api/v1/app/monitors", params: { q: encoded({ "and" => [ { "field" => "name", "op" => "contains", "value" => "log" } ] }) }

      expect(parse_body.fetch("monitors").map { |row| row.fetch("name") }).to eq([ "login" ])
    end

    it "is readable by a signed-in member" do
      sign_in_as(member)
      create_monitor_with_version(name: "checkout")

      get "/api/v1/app/monitors"

      expect(response).to have_http_status(:ok)
    end

    it "answers not found while the plugin is disabled" do
      PluginRecord.find_by!(name: "monitors").update!(enabled: false)

      get "/api/v1/app/monitors"

      expect(response).to have_http_status(:not_found)
      expect(parse_body.dig("error", "code")).to eq("plugin_disabled")
    end
  end

  describe "GET /monitors/in_flight" do
    it "lists the runs executing now with the step each is on and its deadline" do
      steps = [ health_step("id" => "one"), health_step("id" => "two") ]
      monitor = create_monitor_with_version(definition: definition(*steps))
      run = create_run(monitor, state: "running")
      run.step_results.create!(step_id: "one", phase: "steps", position: 0, outcome: "passed", fields: {}, duration_ms: 12)
      finish(create_run(create_monitor_with_version(name: "done")), "passed")

      get "/api/v1/app/monitors/in_flight"

      expect(response).to have_http_status(:ok)
      runs = parse_body.fetch("runs")
      expect(runs.size).to eq(1)
      expect(runs.first).to include("id" => run.id, "state" => "running", "steps_total" => 2, "steps_done" => 1, "deadline_seconds" => 10.0)
      expect(runs.first.fetch("current_step")).to include("id" => "two", "number" => 2)
      expect(runs.first.fetch("monitor")).to include("name" => monitor.name)
    end
  end

  describe "GET /monitors/runs/:id" do
    it "returns every step with its outcome, fields, timings, teardown and artifacts" do
      cleanup = { "id" => "cleanup", "type" => "http", "config" => { "method" => "DELETE", "path" => "/x" }, "assertions" => [], "extracts" => [] }
      monitor = create_monitor_with_version(definition: definition(health_step, teardown: [ cleanup ]))
      run = create_run(monitor, state: "running")
      failed = run.step_results.create!(
        step_id: "health", phase: "steps", position: 0, outcome: "assertion_failed", duration_ms: 31,
        fields: { "assertion" => "status_ok", "expected" => 200, "actual" => 500, "observed_at" => "response" }
      )
      failed.artifacts.create!(kind: "response_body", content: "boom", byte_size: 4, content_type: "text/plain")
      failed.artifacts.create!(kind: "script_log", content: "line one", byte_size: 8)
      shot = failed.artifacts.create!(kind: "screenshot", payload_blob: "png", byte_size: 3, content_type: "image/png")
      run.step_results.create!(step_id: "cleanup", phase: "teardown", position: 0, outcome: "passed", fields: {}, duration_ms: 4)

      get "/api/v1/app/monitors/runs/#{run.id}"

      expect(response).to have_http_status(:ok)
      body = parse_body.fetch("run")
      step = body.fetch("steps").first
      expect(step).to include("step_id" => "health", "outcome" => "assertion_failed", "failing" => true, "duration_ms" => 31, "type" => "http")
      expect(step.fetch("fields")).to include("expected" => 200, "actual" => 500)
      expect(step.fetch("assertions").map { |assertion| assertion.fetch("id") }).to eq(%w[status_ok state_ok fast])
      expect(step.fetch("artifacts").map { |artifact| [ artifact.fetch("kind"), artifact["content"] ] })
        .to contain_exactly([ "response_body", "boom" ], [ "script_log", "line one" ], [ "screenshot", nil ])
      expect(step.fetch("artifacts").find { |artifact| artifact.fetch("kind") == "screenshot" }.fetch("content_path"))
        .to eq("/api/v1/app/monitors/artifacts/#{shot.id}/content")
      expect(body.fetch("teardown").first).to include("step_id" => "cleanup", "outcome" => "passed")
      expect(body).to include("can_run_again" => true)
    end

    it "lists a step that has not run yet without an outcome" do
      run = create_run(create_monitor_with_version, state: "running")

      get "/api/v1/app/monitors/runs/#{run.id}"

      expect(parse_body.dig("run", "steps").first).to include("step_id" => "health", "outcome" => nil)
    end

    it "truncates a long text artifact and says so" do
      run = create_run(create_monitor_with_version, state: "running")
      result = run.step_results.create!(step_id: "health", phase: "steps", position: 0, outcome: "passed", fields: {}, duration_ms: 1)
      long = "a" * (Monitors::RunPayload::ARTIFACT_PREVIEW_BYTES + 10)
      result.artifacts.create!(kind: "console_log", content: long, byte_size: long.bytesize)

      get "/api/v1/app/monitors/runs/#{run.id}"

      artifact = parse_body.dig("run", "steps").first.fetch("artifacts").first
      expect(artifact).to include("truncated" => true)
      expect(artifact.fetch("content").bytesize).to eq(Monitors::RunPayload::ARTIFACT_PREVIEW_BYTES)
    end

    it "marks a dry run as not repeatable" do
      target = create_target
      dry = Monitors::RunLauncher.new.dry_run(target: target, definition: definition).value

      get "/api/v1/app/monitors/runs/#{dry.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("run", "can_run_again")).to be(false)
      expect(parse_body.dig("run", "dry_run")).to be(true)
    end

    it "answers not found for an unknown run" do
      get "/api/v1/app/monitors/runs/0"

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "POST /monitors/runs/:id/run_again" do
    it "queues a manual run of the same monitor without creating any core work" do
      monitor = create_monitor_with_version
      earlier = create_run(monitor)
      finish(earlier, "failed")
      before_counts = core_work_counts

      post "/api/v1/app/monitors/runs/#{earlier.id}/run_again"

      expect(response).to have_http_status(:created)
      new_run = Monitors::Run.find(parse_body.dig("run", "id"))
      expect(new_run).to have_attributes(monitor_id: monitor.id, trigger: "manual", state: "queued")
      expect(core_work_counts).to eq(before_counts)
    end

    it "refuses with the run in the way as a typed error" do
      monitor = create_monitor_with_version
      running = create_run(monitor, state: "running")

      post "/api/v1/app/monitors/runs/#{running.id}/run_again"

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.fetch("error")).to include("code" => "run_in_flight", "fields" => { "run_id" => running.id })
    end

    it "is refused for a dry run" do
      dry = Monitors::RunLauncher.new.dry_run(target: create_target, definition: definition).value

      post "/api/v1/app/monitors/runs/#{dry.id}/run_again"

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("run_not_repeatable")
    end

    it "is refused for a member who is not an admin" do
      run = create_run(create_monitor_with_version)
      finish(run, "passed")
      sign_in_as(member)

      post "/api/v1/app/monitors/runs/#{run.id}/run_again"

      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "GET /monitors/artifacts/:id/content" do
    it "serves a screenshot inline as an image" do
      run = create_run(create_monitor_with_version, state: "running")
      result = run.step_results.create!(step_id: "health", phase: "steps", position: 0, outcome: "passed", fields: {}, duration_ms: 1)
      shot = result.artifacts.create!(kind: "screenshot", payload_blob: "png-bytes", byte_size: 9, content_type: "image/png")

      get "/api/v1/app/monitors/artifacts/#{shot.id}/content"

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("image/png")
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      expect(response.body).to eq("png-bytes")
    end

    it "does not serve a text artifact and never an unlisted binary type as inline content" do
      run = create_run(create_monitor_with_version, state: "running")
      result = run.step_results.create!(step_id: "health", phase: "steps", position: 0, outcome: "passed", fields: {}, duration_ms: 1)
      text = result.artifacts.create!(kind: "script_log", content: "x", byte_size: 1)
      odd = result.artifacts.create!(kind: "screenshot", payload_blob: "<svg>", byte_size: 5, content_type: "image/svg+xml")

      get "/api/v1/app/monitors/artifacts/#{text.id}/content"
      expect(response).to have_http_status(:not_found)

      get "/api/v1/app/monitors/artifacts/#{odd.id}/content"
      expect(response.media_type).to eq("application/octet-stream")
    end
  end
end
