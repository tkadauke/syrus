require "rails_helper"

RSpec.describe "App API invocation scope", type: :request do
  it "confines a run token to its own Job, Workflow, and Run", :skip_sign_in do
    admin = Factories.user(admin: true)
    repository = Factories.repository(user: admin)
    scoped_job = Factories.job_with_run(repository: repository, issue_number: 101, run_attrs: { state: "running" })
    other_job = Factories.job_with_run(repository: repository, issue_number: 102, run_attrs: { state: "running" })
    token = McpInvocationContext.issue_for_app_run(scoped_job.runs.first)
    headers = { "Authorization" => "Bearer #{token}" }

    get "/api/v1/app/workflows/#{other_job.workflows.first.id}/detail", headers: headers
    expect(response).to have_http_status(:forbidden)

    get "/api/v1/app/jobs/#{other_job.id}/runs/#{other_job.runs.first.id}/artifacts", headers: headers
    expect(response).to have_http_status(:forbidden)
  end
end
