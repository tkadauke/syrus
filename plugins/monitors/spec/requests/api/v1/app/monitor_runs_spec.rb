require "rails_helper"
require_relative "../../../../support/monitor_definitions"
require_relative "../../../../support/monitor_runs"
require_relative "../../../../support/monitor_ui"

RSpec.describe "API: /api/v1/app/monitors/runs", :monitors, type: :request do
  include ActiveJob::TestHelper

  let!(:admin) { Factories.user(admin: true) }
  let(:member) { Factories.user(admin: false) }
  let(:steps) do
    [
      health_step("id" => "health"),
      health_step("id" => "create", "assertions" => [])
    ]
  end
  let(:monitor) { create_monitor_with_version(name: "api", definition: definition(*steps, teardown: [ health_step("id" => "cleanup") ])) }
  let(:run) { finished_run(monitor, "failed", duration: 4) }

  def parse_body = JSON.parse(response.body)

  before { enable_monitors_plugin }

  describe "GET /:id" do
    it "returns every step's typed outcome with its expected and actual values and timings" do
      record_result(run, "health", "passed", position: 0, duration_ms: 40)
      record_result(run, "create", "assertion_failed", position: 1, duration_ms: 90,
        fields: { "assertion" => "status_ok", "expected" => 200, "actual" => 500, "observed_at" => "response" })
      record_result(run, "cleanup", "passed", position: 0, phase: "teardown", duration_ms: 10)
      sign_in_as(admin)

      get "/api/v1/app/monitors/runs/#{run.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("run")).to include(
        "id" => run.id, "state" => "failed", "trigger" => "schedule", "dry_run" => false, "version_number" => 1,
        "duration_ms" => 4000, "teardown_failed" => false
      )
      expect(parse_body.fetch("run").fetch("monitor")).to eq("id" => monitor.id, "name" => "api")
      health, create = parse_body.fetch("steps")
      expect(health).to include("id" => "health", "type" => "http", "outcome" => "passed", "duration_ms" => 40, "enabled" => true)
      expect(health.fetch("assertions").map { |assertion| assertion.fetch("id") }).to eq(%w[status_ok state_ok fast])
      expect(create).to include("outcome" => "assertion_failed", "duration_ms" => 90)
      expect(create.fetch("fields")).to eq("assertion" => "status_ok", "expected" => 200, "actual" => 500, "observed_at" => "response")
      expect(parse_body.fetch("teardown").sole).to include("id" => "cleanup", "phase" => "teardown", "outcome" => "passed")
    end

    it "lists steps that have no result yet as pending" do
      running = create_run(monitor, state: "running")
      record_result(running, "health")
      sign_in_as(admin)

      get "/api/v1/app/monitors/runs/#{running.id}"

      expect(parse_body.fetch("steps").map { |step| step["outcome"] }).to eq([ "passed", nil ])
      expect(parse_body.fetch("progress")).to include("completed_steps" => 1, "total_steps" => 3)
      expect(parse_body.fetch("progress").fetch("current_step")).to include("step_id" => "create")
    end

    it "carries request, response, script log and screenshot evidence" do
      result = record_result(run, "health")
      result.artifacts.create!(kind: "request_body", content: "{\"a\":1}", content_type: "application/json", byte_size: 7)
      result.artifacts.create!(kind: "response_body", content: "x" * (Monitors::RunInspection::INLINE_TEXT_BYTES + 10), content_type: "text/plain", byte_size: 70_000)
      result.artifacts.create!(kind: "script_log", content: "one\ntwo", content_type: "text/plain", byte_size: 7)
      shot = result.artifacts.create!(kind: "screenshot", payload_blob: "PNG", content_type: "image/png", byte_size: 3)
      sign_in_as(admin)

      get "/api/v1/app/monitors/runs/#{run.id}"

      artifacts = parse_body.fetch("steps").first.fetch("artifacts").index_by { |artifact| artifact.fetch("kind") }
      expect(artifacts.fetch("request_body")).to include("content" => "{\"a\":1}", "truncated" => false)
      expect(artifacts.fetch("response_body")).to include("truncated" => true)
      expect(artifacts.fetch("response_body").fetch("content").bytesize).to eq(Monitors::RunInspection::INLINE_TEXT_BYTES)
      expect(artifacts.fetch("script_log")).to include("content" => "one\ntwo")
      expect(artifacts.fetch("screenshot")).to include("id" => shot.id, "binary" => true, "content" => nil)
    end

    it "flags a failed teardown without changing the run outcome" do
      record_result(run, "health")
      record_result(run, "cleanup", "unreachable", phase: "teardown", fields: { "host" => "x.example.com", "error_class" => "Timeout" })
      sign_in_as(admin)

      get "/api/v1/app/monitors/runs/#{run.id}"

      expect(parse_body.fetch("run")).to include("state" => "failed", "teardown_failed" => true)
      expect(parse_body.fetch("teardown").sole).to include("outcome" => "unreachable")
    end

    it "offers run again unless the monitor has a run in flight" do
      run
      sign_in_as(admin)

      get "/api/v1/app/monitors/runs/#{run.id}"
      expect(parse_body.fetch("run_again")).to eq("available" => true, "reason" => nil, "blocked_by_run_id" => nil)

      in_flight = create_run(monitor)
      get "/api/v1/app/monitors/runs/#{run.id}"
      expect(parse_body.fetch("run_again")).to eq("available" => false, "reason" => "run_in_flight", "blocked_by_run_id" => in_flight.id)
    end

<<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_runs_spec.rb
    it "answers not found for an unknown run and lets a member inspect it" do
========
    it "answers not found for an unknown run and is open to a non-admin user" do
>>>>>>>> 9643038886 (Serve Monitors from top-level routes and main nav):plugins/monitors/spec/requests/api/v1/app/monitors/monitor_runs_spec.rb
      sign_in_as(admin)
      get "/api/v1/app/monitors/runs/0"
      expect(response).to have_http_status(:not_found)
      expect(parse_body.dig("error", "code")).to eq("not_found")

      sign_in_as(member)
      get "/api/v1/app/monitors/runs/#{run.id}"
      expect(response).to have_http_status(:ok)
    end

    it "shows a dry run without a monitor and cannot run it again" do
      dry = Monitors::RunLauncher.new.dry_run(target: create_target(name: "dry"), definition: definition).value
      sign_in_as(admin)

      get "/api/v1/app/monitors/runs/#{dry.id}"

      expect(parse_body.fetch("run")).to include("dry_run" => true, "monitor" => nil)
      expect(parse_body.fetch("run_again")).to include("available" => false, "reason" => "no_monitor")
    end
  end

  describe "POST /:id/run_again" do
    it "queues a manual run of the same version, creating no core work" do
      sign_in_as(admin)
      before = core_work_counts

      expect { post "/api/v1/app/monitors/runs/#{run.id}/run_again" }.to have_enqueued_job(Monitors::ExecuteRunJob)

      expect(response).to have_http_status(:created)
      queued = Monitors::Run.find(parse_body.dig("run", "id"))
      expect(queued).to have_attributes(trigger: "manual", state: "queued", monitor_id: monitor.id, monitor_version_id: run.monitor_version_id)
      expect(core_work_counts).to eq(before)
    end

    it "refuses with the run in the way when one is in flight" do
      run
      blocker = create_run(monitor)
      sign_in_as(admin)

      post "/api/v1/app/monitors/runs/#{run.id}/run_again"

      expect(response).to have_http_status(:conflict)
      expect(parse_body.fetch("error")).to include("code" => "run_in_flight")
      expect(parse_body.dig("error", "message")).to include(blocker.id.to_s)
    end

    it "refuses a dry run" do
      dry = Monitors::RunLauncher.new.dry_run(target: create_target(name: "dry"), definition: definition).value
      sign_in_as(admin)

      post "/api/v1/app/monitors/runs/#{dry.id}/run_again"

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.fetch("error")).to include("code" => "run_again_unavailable")
    end

<<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_runs_spec.rb
    it "is available to signed-in members" do
========
    it "is available to a non-admin user" do
>>>>>>>> 9643038886 (Serve Monitors from top-level routes and main nav):plugins/monitors/spec/requests/api/v1/app/monitors/monitor_runs_spec.rb
      sign_in_as(member)

      post "/api/v1/app/monitors/runs/#{run.id}/run_again"

<<<<<<<< HEAD:plugins/monitors/spec/requests/api/v1/app/monitor_runs_spec.rb
      expect(response).to have_http_status(:created)
========
      expect(response).not_to have_http_status(:forbidden)
      expect(response).not_to have_http_status(:unauthorized)
>>>>>>>> 9643038886 (Serve Monitors from top-level routes and main nav):plugins/monitors/spec/requests/api/v1/app/monitors/monitor_runs_spec.rb
    end
  end

  describe "GET /:run_id/artifacts/:id" do
    let(:result) { record_result(run, "health") }

    it "serves a screenshot inline as its image type" do
      shot = result.artifacts.create!(kind: "screenshot", payload_blob: "PNGDATA", content_type: "image/png", byte_size: 7)
      sign_in_as(admin)

      get "/api/v1/app/monitors/runs/#{run.id}/artifacts/#{shot.id}"

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("image/png")
      expect(response.headers["Content-Disposition"]).to start_with("inline")
      expect(response.body).to eq("PNGDATA")
    end

    it "serves a stored response body as a plain-text attachment, never as markup" do
      body = result.artifacts.create!(kind: "response_body", content: "<script>alert(1)</script>", content_type: "text/html", byte_size: 25)
      sign_in_as(admin)

      get "/api/v1/app/monitors/runs/#{run.id}/artifacts/#{body.id}"

      expect(response.media_type).to eq("text/plain")
      expect(response.headers["Content-Disposition"]).to start_with("attachment")
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
    end

    it "does not serve another run's artifact" do
      other = finished_run(monitor, "passed")
      foreign = record_result(other, "health").artifacts.create!(kind: "script_log", content: "x", byte_size: 1)
      sign_in_as(admin)

      get "/api/v1/app/monitors/runs/#{run.id}/artifacts/#{foreign.id}"

      expect(response).to have_http_status(:not_found)
    end
  end
end
