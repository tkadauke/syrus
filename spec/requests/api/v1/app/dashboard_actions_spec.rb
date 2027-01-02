require "rails_helper"

RSpec.describe "Dashboard selection actions", type: :request do
  # The first account is promoted automatically. Exercise normal member permissions.
  let_it_be(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: user) }
  let(:jobs) { [ 1, 2 ].map { |number| Factories.job_record(repository: repo, issue_number: number, state: "backlog") } }
  let(:targets) { jobs.map { |job| { type: "job", id: job.id.to_s, revision: job.updated_at.utc.iso8601(6) } } }
  let(:input) { { account: user.id, job_ids: jobs.map(&:id), targets:, bulk_action: "set_priority", priority: "high" } }

  before { sign_in_as(user) }

  def submit(**options)
    post "/api/v1/app/dashboard/jobs/bulk", params: input.merge(options), as: :json
  end

  it "discovers scoped operations and consumes every revision once" do
    post "/api/v1/app/actions/discover", params: {
      provider: "core.dashboard_jobs", account: user.id, route: "/jobs", selection: targets,
      current: { type: "dashboard", id: "job", revision: "1" }
    }, as: :json
    expect(response.parsed_body.fetch("rows")).to include(hash_including("key" => "set_priority", "disabled" => nil))
    submit
    expect(response).to have_http_status(:ok)
    expect(jobs.map { |job| job.reload.priority }).to all(eq("high"))
    submit(priority: "low")
    expect(response).to have_http_status(:conflict)
    expect(jobs.map { |job| job.reload.priority }).to all(eq("high"))
  end

  it "rejects a stale member before changing its peers" do
    targets
    jobs.last.update!(priority: "urgent")
    expect { submit }.not_to change { jobs.first.reload.priority }
    expect(response).to have_http_status(:conflict)
  end

  it "rejects a substituted target, actor or unavailable state" do
    submit(job_ids: jobs.reverse.map(&:id))
    expect(response).to have_http_status(:conflict)
    submit(account: user.id + 1)
    expect(response).to have_http_status(:conflict)
    submit(bulk_action: "unpause")
    expect(response).to have_http_status(:conflict)
  end

  it "attaches pre-execution Jobs only to a writable Epic in the same repository" do
    epic = Factories.epic(repository: repo)
    submit(bulk_action: "add_to_epic", options_only: true)
    expect(response.parsed_body.fetch("options").map(&:first)).to include(epic.id.to_s)
    submit(bulk_action: "add_to_epic", epic_id: Factories.epic.id)
    expect(response).to have_http_status(:conflict)
    submit(bulk_action: "add_to_epic", epic_id: epic.id)
    expect(response).to have_http_status(:ok)
    expect(jobs.map { |job| job.reload.epic }).to all(eq(epic))
  end

  it "restricts owner choices to administrators and repository members" do
    submit(bulk_action: "assign_owner", options_only: true)
    expect(response).to have_http_status(:conflict)
    user.update!(global_role: "admin")
    submit(bulk_action: "assign_owner", options_only: true)
    expect(response.parsed_body.fetch("options").map(&:first)).to include(user.id.to_s)
  end

  it "applies a personal tag to the full selection and rejects a replay" do
    submit(bulk_action: "apply_tag", tag_name: "Verified")
    expect(response).to have_http_status(:ok)
    expect(jobs.map { |job| job.tags.pluck(:name) }).to all(eq([ "Verified" ]))
    submit(bulk_action: "apply_tag", tag_name: "Stale")
    expect(response).to have_http_status(:conflict)
  end

  it "checks permissions again for every selected Job" do
    other = Factories.job_record
    mixed = [ targets.first, { type: "job", id: other.id.to_s, revision: other.updated_at.utc.iso8601(6) } ]
    expect { submit(job_ids: [ jobs.first.id, other.id ], targets: mixed) }.not_to change { jobs.first.reload.priority }
    expect(response).to have_http_status(:conflict)
  end

  it "keeps the chosen ordering inside a group" do
    jobs.first.update!(priority: "low", issue_title: "Alpha")
    jobs.last.update!(priority: "high", issue_title: "Beta")
    third = Factories.job_record(repository: repo, issue_number: 3, issue_title: "Gamma", state: "backlog", priority: "low")
    get "/api/v1/app/dashboard", params: { subject: "job", view: "list", group_by: "priority", sort_column: "title", sort_direction: "desc", smart_folder_id: "" }
    expect(response.parsed_body.fetch("items").pluck("id")).to eq([ jobs.last.id, third.id, jobs.first.id ])
  end

  it "opens review without approving and requires explicit approval for every Job" do
    jobs.each { |job| job.update!(state: "implemented", auto_merge_enabled: true) }
    submit(bulk_action: "review_approve")
    expect(response.parsed_body.fetch("review_jobs").pluck("id")).to match_array(jobs.map(&:id))
    revisions = response.parsed_body.fetch("review_jobs").to_h { |row| [ row.fetch("id"), row.fetch("review_revision") ] }
    submit(bulk_action: "commit_review_approval", approval_choices: { jobs.first.id => "approve" }, review_revisions: revisions)
    expect(response).to have_http_status(:conflict)
    expect(jobs.map { |job| job.reload.state }).to all(eq("implemented"))
    choices = jobs.to_h { |job| [ job.id, "approve" ] }
    submit(bulk_action: "commit_review_approval", approval_choices: choices, review_revisions: revisions.merge(jobs.last.id => "stale"))
    expect(response).to have_http_status(:conflict)
    submit(bulk_action: "commit_review_approval", approval_choices: choices, review_revisions: revisions)
    expect(jobs.map { |job| job.reload.state }).to all(eq("approved"))
  end

  it "claims and releases all selected Jobs using fresh revisions" do
    submit(bulk_action: "claim")
    expect(jobs.map { |job| job.reload.claimed_by_user_id }).to all(eq(user.id))
    updated = jobs.map { |job| { type: "job", id: job.id.to_s, revision: job.updated_at.utc.iso8601(6) } }
    submit(bulk_action: "release_claim", targets: updated)
    expect(jobs.map { |job| job.reload.claimed_by_user_id }).to all(be_nil)
  end

  it "pauses and resumes every selected Job" do
    submit(bulk_action: "pause")
    expect(jobs.map { |job| job.reload.manual_paused? }).to all(be(true))
    updated = jobs.map { |job| { type: "job", id: job.id.to_s, revision: job.updated_at.utc.iso8601(6) } }
    submit(bulk_action: "unpause", targets: updated)
    expect(jobs.map { |job| job.reload.manual_paused? }).to all(be(false))
  end

  it "starts eligible backlog Jobs via normal admission" do
    submit(bulk_action: "release_from_backlog")
    expect(jobs.map { |job| job.reload.state }).to all(eq("queued"))
    expect(jobs.map(&:workflows)).to all(be_present)
  end

  it "moves early Jobs to backlog" do
    jobs.each { |job| job.update!(state: "triaging") }
    submit(bulk_action: "move_to_backlog")
    expect(jobs.map { |job| job.reload.state }).to all(eq("backlog"))
  end

  it "closes every open Job" do
    submit(bulk_action: "close")
    expect(jobs.map { |job| job.reload.state }).to all(eq("closed"))
  end

  it "approves the full eligible selection" do
    jobs.each { |job| job.update!(state: "implemented", auto_merge_enabled: true) }
    submit(bulk_action: "approve")
    expect(jobs.map { |job| job.reload.state }).to all(eq("approved"))
  end

  it "admits selected triage decisions" do
    jobs.each { |job| job.update!(state: "triaging", triaging_reason: "classifier_uncertain") }
    submit(bulk_action: "accept_triage")
    expect(jobs.map { |job| job.reload.state }).to all(eq("queued"))
  end

  it "retries implemented Jobs through the existing retry workflow" do
    jobs.each do |job|
      Workflow.create!(job: job, trigger_kind: "initial", state: "succeeded", finished_at: Time.current)
      job.update!(state: "implemented")
    end
    submit(bulk_action: "retry")
    expect(response).to have_http_status(:ok)
    expect(jobs.map { |job| job.reload.latest_workflow&.trigger_kind }).to all(eq("retry"))
  end
end
