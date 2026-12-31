require "rails_helper"
require "support/request_git_remote"

RSpec.describe "App API job ref-movement actions", type: :request do
  include RequestGitRemote

  around { |example| with_local_git { example.run } }

  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:canonical) { Factories.repository(user: user, default_branch: "main") }
  let_it_be(:fork_repo) { Factories.repository(user: user, default_branch: "main", upstream_repository: canonical) }
  let_it_be(:job) { Factories.job_record(user: user, repository: fork_repo, issue_number: 7, state: "approved", branch_name: "syrus/issue-7") }

  def app_job_path(path) = "/api/v1/app/jobs/#{job.id}#{path}"

  def enable_send_job_upstream!
    create_remote(fork_repo, config: <<~YAML)
      delivery:
        upstream_export:
          enabled: true
        ref_movement_actions:
          send_job_upstream:
            enabled: true
            source: { kind: job_branch }
            target: { kind: upstream_intake }
            mode: manual_pr
    YAML
    RepositoryBareClone.new(fork_repo).sync!(user: user)
  end

  it "dispatches send_job_upstream for an eligible job and returns 200" do
    sign_in_as(user)
    enable_send_job_upstream!

    expect {
      post app_job_path("/ref_movement_actions"), params: { action_name: "send_job_upstream" }, as: :json
    }.to change(RefMovementAction, :count).by(1)

    expect(response).to have_http_status(:ok)
    record = RefMovementAction.last
    expect(record).to be_dispatched
    expect(record.job).to eq(job)
    expect(record.workflow.trigger_kind).to eq("upstream_export")
  end

  it "returns 422 with the blocked reason when the job is not eligible" do
    sign_in_as(user)
    enable_send_job_upstream!
    job.update_columns(state: "closed", closure_reason: "pr_merged")

    expect {
      post app_job_path("/ref_movement_actions"), params: { action_name: "send_job_upstream" }, as: :json
    }.to change(RefMovementAction, :count).by(1)

    expect(response).to have_http_status(:unprocessable_content)
    body = JSON.parse(response.body)
    expect(body.dig("error", "code")).to eq("validation_failed")
    action = RefMovementAction.where(job: job).sole
    expect(action).to be_blocked
    expect(body.dig("error", "message")).to eq(action.blocked_reason)
  end

  it "rejects ref-movement actions that are not job-scoped" do
    sign_in_as(user)

    post app_job_path("/ref_movement_actions"), params: { action_name: "submit_branch_upstream" }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
  end

  it "requires sign-in" do
    post app_job_path("/ref_movement_actions"), params: { action_name: "send_job_upstream" }, as: :json

    expect(response).to have_http_status(:unauthorized)
  end
end
