require "rails_helper"

RSpec.describe "API: /api/v1/app/workflows/:workflow_id/coverage_hit_map", type: :request do
  let(:user) { Factories.user }

  def parse_body
    JSON.parse(response.body)
  end

  def workflow_for(user)
    job = Factories.job_with_run(user: user)
    job.workflows.first
  end

  it "rejects the card's revision after the hit map is replaced" do
    sign_in_as(user)
    workflow = workflow_for(user)
    SyrusCoverage::Artifact.write!(workflow, { "hit_map_attached" => true })
    SyrusCoverage::HitMap.store!(workflow, { "a.rb" => { "1" => 0 } })
    props = SyrusCoverage::UiSlots.job_panels(workflow.job.reload).sole.fetch(:props)
    expect(props[:workflowId]).to eq(workflow.id)
    path = "/api/v1/app/workflows/#{workflow.id}/coverage_hit_map"
    get path, params: { file: "a.rb", revision: props.fetch(:revision) }
    expect(parse_body["lines"]).to eq("1" => 0)
    SyrusCoverage::HitMap.store!(workflow, { "a.rb" => { "1" => 1 } })
    get path, params: { file: "a.rb", revision: props.fetch(:revision) }
    expect(response).to have_http_status(:conflict)
  end

  it "returns hit_map_attached: false when no blob is attached" do
    sign_in_as(user)
    workflow = workflow_for(user)

    get "/api/v1/app/workflows/#{workflow.id}/coverage_hit_map", params: { file: "app/models/user.rb" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["hit_map_attached"]).to be false
    expect(body["file"]).to eq("app/models/user.rb")
    expect(body["lines"]).to eq({})
  end

  it "returns the hit counts for the requested file when a blob is attached" do
    sign_in_as(user)
    workflow = workflow_for(user)
    hit_map = {
      "app/models/user.rb"    => { "1" => 3, "2" => 0, "5" => 1 },
      "app/models/post.rb"    => { "1" => 1 }
    }
    SyrusCoverage::HitMap.store!(workflow, hit_map)

    get "/api/v1/app/workflows/#{workflow.id}/coverage_hit_map", params: { file: "app/models/user.rb" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["hit_map_attached"]).to be true
    expect(body["file"]).to eq("app/models/user.rb")
    expect(body["lines"]).to eq("1" => 3, "2" => 0, "5" => 1)
  end

  it "returns empty lines for a file not present in the hit map" do
    sign_in_as(user)
    workflow = workflow_for(user)
    SyrusCoverage::HitMap.store!(workflow, { "app/models/user.rb" => { "1" => 1 } })

    get "/api/v1/app/workflows/#{workflow.id}/coverage_hit_map", params: { file: "app/models/missing.rb" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["hit_map_attached"]).to be true
    expect(body["lines"]).to eq({})
  end

  it "returns empty lines when the file param is omitted" do
    sign_in_as(user)
    workflow = workflow_for(user)
    SyrusCoverage::HitMap.store!(workflow, { "app/models/user.rb" => { "1" => 1 } })

    get "/api/v1/app/workflows/#{workflow.id}/coverage_hit_map"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["hit_map_attached"]).to be true
    expect(body["lines"]).to eq({})
  end

  it "returns 401 when signed out" do
    workflow = workflow_for(user)

    get "/api/v1/app/workflows/#{workflow.id}/coverage_hit_map"

    expect(response).to have_http_status(:unauthorized)
  end

  it "returns 404 for a workflow belonging to another user" do
    user.update!(global_role: "user")
    sign_in_as(user)
    other_workflow = workflow_for(Factories.user)

    get "/api/v1/app/workflows/#{other_workflow.id}/coverage_hit_map"

    expect(response).to have_http_status(:not_found)
  end

  it "returns coverage for a workflow visible through repository membership" do
    workflow = workflow_for(user)
    member = Factories.user
    workflow.job.repository.repository_memberships.create!(user: member, role: "read")
    SyrusCoverage::HitMap.store!(workflow, { "app/models/user.rb" => { "1" => 2 } })
    sign_in_as(member)

    get "/api/v1/app/workflows/#{workflow.id}/coverage_hit_map", params: { file: "app/models/user.rb" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["lines"]).to eq("1" => 2)
  end

  it "returns coverage from any workflow to a global admin" do
    workflow = workflow_for(user)
    admin = Factories.user(admin: true)
    sign_in_as(admin)

    get "/api/v1/app/workflows/#{workflow.id}/coverage_hit_map"

    expect(response).to have_http_status(:ok)
  end

  it "does not let a global-admin run token read a workflow outside its invocation scope" do
    admin = Factories.user(admin: true)
    repo = Factories.repository(user: admin)
    current_job = Factories.job_with_run(repository: repo, issue_number: 100, run_attrs: { state: "running" })
    other_workflow = Factories.job_with_run(user: admin, repository: repo, issue_number: 101).workflows.first
    token = McpInvocationContext.issue_for_app_run(current_job.runs.first, expires_in: 5.minutes)
    allow_any_instance_of(Api::V1::App::CoverageController).to receive(:disallowed_invocation_param?).and_return(false)

    get "/api/v1/app/workflows/#{other_workflow.id}/coverage_hit_map",
        headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:not_found)
  end
end

RSpec.describe "API: /api/v1/app/workflows/:workflow_id/visual_artifact", type: :request do
  let(:user) { Factories.user }
  let(:png_bytes) { "\x89PNG\r\n\x1a\n".b }

  def workflow_for(user)
    job = Factories.job_with_run(user: user)
    job.workflows.first
  end

  it "returns the image bytes for an attached visual artifact" do
    sign_in_as(user)
    workflow = workflow_for(user)
    workflow.attach_visual_artifact!(type: "visual_review_screenshot", data: png_bytes, content_type: "image/png", filename: "screenshot.png")

    get "/api/v1/app/workflows/#{workflow.id}/visual_artifact", params: { type: "visual_review_screenshot" }

    expect(response).to have_http_status(:ok)
    expect(response.body).to eq(png_bytes)
    expect(response.headers["Content-Type"]).to eq("image/png")
    expect(response.headers["Content-Disposition"]).to include("inline")
    expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
    expect(response.headers["Content-Security-Policy"]).to eq("sandbox")
    expect(response.headers["Cache-Control"]).to include("private", "max-age=31536000", "immutable")
  end

  it "returns 404 when no visual artifact is attached for the type" do
    sign_in_as(user)
    workflow = workflow_for(user)

    get "/api/v1/app/workflows/#{workflow.id}/visual_artifact", params: { type: "visual_review_screenshot" }

    expect(response).to have_http_status(:not_found)
  end

  it "returns 404 when the type param is missing" do
    sign_in_as(user)
    workflow = workflow_for(user)
    workflow.attach_visual_artifact!(type: "visual_review_screenshot", data: png_bytes, content_type: "image/png", filename: "screenshot.png")

    get "/api/v1/app/workflows/#{workflow.id}/visual_artifact"

    expect(response).to have_http_status(:not_found)
  end

  it "returns 401 when signed out" do
    workflow = workflow_for(user)

    get "/api/v1/app/workflows/#{workflow.id}/visual_artifact", params: { type: "visual_review_screenshot" }

    expect(response).to have_http_status(:unauthorized)
  end

  it "returns 404 for a workflow belonging to another user" do
    user.update!(global_role: "user")
    sign_in_as(user)
    other_workflow = workflow_for(Factories.user)
    other_workflow.attach_visual_artifact!(type: "visual_review_screenshot", data: png_bytes, content_type: "image/png", filename: "screenshot.png")

    get "/api/v1/app/workflows/#{other_workflow.id}/visual_artifact", params: { type: "visual_review_screenshot" }

    expect(response).to have_http_status(:not_found)
  end

  it "returns a visual artifact visible through repository membership" do
    workflow = workflow_for(user)
    member = Factories.user
    workflow.job.repository.repository_memberships.create!(user: member, role: "read")
    workflow.attach_visual_artifact!(type: "visual_review_screenshot", data: png_bytes, content_type: "image/png", filename: "screenshot.png")
    sign_in_as(member)

    get "/api/v1/app/workflows/#{workflow.id}/visual_artifact", params: { type: "visual_review_screenshot" }

    expect(response).to have_http_status(:ok)
    expect(response.body).to eq(png_bytes)
  end

  it "returns retryable unavailable JSON when artifact storage is temporarily unreachable" do
    sign_in_as(user)
    workflow = workflow_for(user)
    workflow.attach_visual_artifact!(type: "visual_review_screenshot", data: png_bytes, content_type: "image/png", filename: "screenshot.png")
    allow(ActiveStorage::Blob.service).to receive(:download).and_raise(Errno::ECONNREFUSED, "minio:9000")

    get "/api/v1/app/workflows/#{workflow.id}/visual_artifact", params: { type: "visual_review_screenshot" }

    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq(StorageConnectivity::RETRY_AFTER_SECONDS.to_s)
    expect(response.headers["Cache-Control"]).not_to include("immutable")
    expect(JSON.parse(response.body)).to include(
      "v" => 1,
      "error" => include(
        "code" => "storage_unavailable",
        "message" => a_string_matching(/\S/)
      )
    )
  end
end
