require "rails_helper"

RSpec.describe "Visual workflow actions", type: :request do
  let(:user) { Factories.user }
  let(:job) { Factories.job_record(user:, state: "implemented", pr_number: 17) }
  let(:provider) { "browser.visual" }
  let(:target) { Actions::Review::PullRequest.new(user, job).identity }

  before do
    sign_in_as(user)
    stub_workflow_judge(step_kind: "visual_review")
  end

  def discover
    post "/api/v1/app/actions/discover", params: {
      account: user.id, provider:, route: "/jobs", current: target, selection: []
    }, as: :json
    expect(response).to be_successful
    expect(response.parsed_body.fetch("failed")).to be(false)
    response.parsed_body.fetch("rows").pluck("key")
  end

  it "launches the selected manual visual review" do
    expect {
      post "/api/v1/app/jobs/#{job.id}/visual_review",
        params: { review_action: target.merge(account: user.id, provider:) }, as: :json
    }.to change { job.workflows.where(trigger_kind: "manual_visual_review").count }.by(1)
    expect(response).to be_successful
  end

  it "finds eligible comparison evidence behind newer Jobs without screenshots" do
    job.workflows.create!(trigger_kind: "manual_visual_review", state: "succeeded", artifacts: {
      "visual_review_iterations" => [ { "iteration" => 1, "artifacts" => [ { "image_url" => "/preview.png" } ] } ]
    })
    Actions::Catalog::MAX.times do |i|
      Factories.job_record(user:, repository: job.repository, state: "implemented", issue_number: 100 + i)
    end
    post "/api/v1/app/actions/lookup", params: {
      account: user.id, provider:, route: "/jobs", selection: [], command: "run_visual_diff", query: job.slug
    }, as: :json
    expect(response.parsed_body.fetch("rows").pluck("id")).to include(job.id.to_s)
  end

  it "offers comparison only with evidence and launches a comparison for the selected Job" do
    expect(discover).to include("run_visual_review")
    expect(discover).not_to include("run_visual_diff")
    job.workflows.create!(trigger_kind: "manual_visual_review", state: "succeeded", artifacts: {
      "visual_review_iterations" => [ { "iteration" => 1, "artifacts" => [ { "image_url" => "/preview.png" } ] } ]
    })
    fresh = Actions::Review::PullRequest.new(user, job.reload).identity
    expect {
      post "/api/v1/app/jobs/#{job.id}/visual_diff", params: { review_action: fresh.merge(account: user.id, provider:) }, as: :json
    }.to change { job.workflows.where(trigger_kind: "visual_diff").count }.by(1)
  end

  it "rejects a different enabled provider that does not own the command" do
    expect(discover).to include("run_visual_review")
    expect {
      post "/api/v1/app/jobs/#{job.id}/visual_review",
        params: { review_action: target.merge(account: user.id, provider: "core.review") }, as: :json
    }.not_to change { job.workflows.count }
    expect(response).to have_http_status(:conflict)
  end

  it "rejects a prepared review when the owner is disabled" do
    expect(discover).to include("run_visual_review")
    PluginRecord.find_by!(name: "browser").update!(enabled: false)
    expect {
      post "/api/v1/app/jobs/#{job.id}/visual_review", params: { review_action: target.merge(account: user.id, provider:) }, as: :json
    }.not_to change { job.workflows.count }
    expect(response).to have_http_status(:conflict)
  end
end
