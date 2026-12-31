require "rails_helper"

RSpec.describe "Landing lanes API", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:, landing_concurrency: 2) }

  before do
    sign_in_as(user)
    Feature.create!(slug: "landing_lanes", category: "Labs", name: "Landing lanes", enabled: true, experimental: false)
  end

  def occupy_lane(workflow)
    job = workflow.job
    intent = WorkIntent.create!(
      kind: "auto_merge", state: "requested", repository:, scope_type: "job", scope_id: job.id,
      actor: user, source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent, workflow:, kind: "auto_merge", state: "running", repository:,
      scope_type: "job", scope_id: job.id
    )
    unit.work_unit_members.create!(job: job, role: "primary")
    unit.work_unit_locks.create!(lock_key: "landing:repository:#{repository.id}")
  end

  it "shows an upstream Epic to the browser and hides it from a fork-only run on the same Job" do
    upstream = Factories.repository(user:)
    repository.update!(upstream_repository: upstream)
    epic = Factories.epic(user:, repository: upstream)
    job = Factories.job_with_run(
      user:, repository:, epic:, state: "landing",
      workflow_attrs: { trigger_kind: "auto_merge", state: "running" }, run_attrs: { state: "running" }
    )
    run = job.runs.sole
    occupy_lane(run.workflow)

    get "/api/v1/app/landing_lanes"
    expect(response).to have_http_status(:ok)
    fork = response.parsed_body.fetch("repositories").find { |repo| repo.fetch("id") == repository.id }
    expect(fork.fetch("lanes")).to include(include(
      "anchor_job" => include("id" => job.id),
      "epic" => include("number" => epic.number, "slug" => epic.slug, "app_path" => "/epics/#{epic.id}")
    ))

    token = McpInvocationContext.issue_for_app_run(run, expires_in: 5.minutes)
    get "/api/v1/app/landing_lanes", headers: { "Authorization" => "Bearer #{token}" }
    expect(response).to have_http_status(:ok)
    lanes = response.parsed_body.fetch("repositories").sole.fetch("lanes")
    expect(lanes).to include(include("anchor_job" => include("id" => job.id), "epic" => nil))
  end

  it "returns the feature-disabled not-found response without exposing lane data when disabled" do
    Feature.find_by!(slug: "landing_lanes").update!(enabled: false)

    get "/api/v1/app/landing_lanes"

    expect(response).to have_http_status(:not_found)
    expect(JSON.parse(response.body)).to include(
      "error" => { "code" => "feature_disabled", "message" => I18n.t("api.landing_lanes.feature_disabled") }
    )
    expect(response.body).not_to include("repositories", repository.slug)
  end

  it "returns every visible repository with all configured slots" do
    get "/api/v1/app/landing_lanes"

    expect(response).to have_http_status(:ok)
    body = JSON.parse(response.body)
    expect(body).to include("estimate_kind" => "best_case")
    expect(body.fetch("repositories")).to include(
      include("id" => repository.id, "landing_concurrency" => 2, "busy_lane_count" => 0,
        "lanes" => [ include("number" => 1, "empty" => true), include("number" => 2, "empty" => true) ])
    )
  end

  it "does not expose a lane occupied by a policy-hidden Job" do
    Factories.job_record(user:, repository:, issue_number: 41)
    hidden = Factories.job_record(
      user:, repository:, issue_number: 42, state: "landing",
      origin: "private_tasks", origin_id: "hidden"
    )
    workflow = Workflow.create!(job: hidden, trigger_kind: "auto_merge", state: "running")
    occupy_lane(workflow)

    with_job_visibility_restriction(origin: "private_tasks", visible_origin_ids: []) do
      expect(Job.visible_to(user)).not_to include(hidden)
      get "/api/v1/app/landing_lanes"

      repo = JSON.parse(response.body).fetch("repositories").find { |entry| entry.fetch("id") == repository.id }
      expect(repo).to include("busy_lane_count" => 0)
      expect(repo.fetch("lanes").first).to include("empty" => true)
      expect(response.body).not_to include(hidden.slug, workflow.slug)
    end
  end
end
