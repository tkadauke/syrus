require "rails_helper"

RSpec.describe "landing failure handling" do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", auto_merge_enabled: true) }
  let_it_be(:job) do
    Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 42,
      pr_number: 7,
      branch_name: "syrus/issue-42-1",
      state: "implemented"
    )
  end

  def stub_github(path, response)
    stub_request(:get, "https://api.github.com/repos/#{repository.slug}/#{path}").with(query: hash_including({}))
      .to_return(body: response.to_json, headers: { "Content-Type" => "application/json" })
  end

  it "returns a failed landing Job to implemented with a reason" do
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    workflow = Workflow.create!(job: job, trigger_kind: "auto_merge")
    step = Step.create!(workflow: workflow, kind: "auto_merge", position: 0)
    run = step.runs.create!(job: job, trigger_kind: "auto_merge", agent_provider: workflow.agent_provider)

    stub_github("pulls/7", merged: false, state: "open", mergeable_state: "blocked", labels: [], head: { sha: "abc" })
    stub_github("pulls/7/reviews", [
      { state: "APPROVED", commit_id: "abc", author_association: "MEMBER", user: { login: "reviewer" } }
    ])
    stub_github("issues/7/comments", [])
    stub_github("pulls/7/commits", [])

    expect {
      RunJob.perform_now(run.id)
    }.to raise_error(Steps::Base::StepFailed)
    expect(step.reload).to be_failed

    expect(job.reload).to be_implemented
    expect(job.landing_failure_reason).to include(step.kind)
    expect(job.approved_at).to be_nil
  end
end
