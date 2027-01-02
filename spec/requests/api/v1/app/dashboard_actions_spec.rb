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

  it "excludes conflicting open children and rechecks the chosen Epic before adding Jobs" do
    incompatible = Factories.epic(repository: repo)
    other = Factories.user
    Factories.job_record(repository: repo, epic: incompatible, owner_user: other, issue_number: 51)
    submit(bulk_action: "add_to_epic", options_only: true)
    expect(response).to have_http_status(:conflict)
    available = Factories.epic(repository: repo)
    submit(bulk_action: "add_to_epic", options_only: true)
    ids = response.parsed_body.fetch("options").map(&:first)
    expect(ids).to include(available.id.to_s)
    expect(ids).not_to include(incompatible.id.to_s)
    Factories.job_record(repository: repo, epic: available, owner_user: other, issue_number: 52)
    submit(bulk_action: "add_to_epic", epic_id: available.id)
    expect(response).to have_http_status(:conflict)
    expect(jobs.map { |job| job.reload.epic_id }).to all(be_nil)
  end

  def selection_queries(records)
    count = 0
    counter = ->(*args) { count += 1 if args.last[:sql].match?(/SELECT/i) && !args.last[:cached] }
    ActiveRecord::Base.uncached do
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        selection = Actions::Providers::DashboardJobs.new(user, Job.where(id: records).includes(:repository).to_a)
        expect(selection.availability["add_to_epic"]).to be(true)
        expect(selection.owners).to include(user)
      end
    end
    count
  end

  it "batches discovery and owner grants as the selection and candidate pool grow" do
    Factories.epic(repository: repo)
    selection_queries(jobs)
    small = selection_queries(jobs)
    extras = (3..10).map do |number|
      RepositoryMembership.create!(repository: repo, user: Factories.user, role: "read")
      Factories.job_record(repository: repo, issue_number: number, state: "backlog")
    end
    # Allow a constant extra lookup for lazy configuration.
    expect(selection_queries(jobs + extras)).to be <= small + 1
  end

  it "restricts owner choices to administrators and repository members" do
    submit(bulk_action: "assign_owner", options_only: true)
    expect(response).to have_http_status(:conflict)
    user.update!(global_role: "admin")
    submit(bulk_action: "assign_owner", options_only: true)
    expect(response.parsed_body.fetch("options").map(&:first)).to include(user.id.to_s)
  end

  it "assigns a team member with access to every selected repository" do
    user.update!(global_role: "admin")
    member = Factories.user
    team = Team.create!(name: "Dashboard reviewers")
    TeamMembership.create!(team:, user: member, role: "member")
    TeamRepository.create!(team:, repository: repo, role: "read")
    second = Factories.repository(user: user)
    jobs << Factories.job_record(repository: second, state: "backlog")
    submit(bulk_action: "assign_owner", options_only: true)
    expect(response.parsed_body.fetch("options").map(&:first)).not_to include(member.id.to_s)
    RepositoryMembership.create!(repository: second, user: member, role: "read")
    submit(bulk_action: "assign_owner", options_only: true)
    expect(response.parsed_body.fetch("options").map(&:first)).to include(member.id.to_s)
    submit(bulk_action: "assign_owner", owner_user_id: member.id)
    expect(jobs.map { |job| job.reload.effective_owner_id }).to all(eq(member.id))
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

  def implementation(job, sha, position: 0)
    workflow = job.latest_workflow || job.workflows.create!(trigger_kind: "initial", state: "succeeded")
    step = workflow.steps.create!(kind: "implement", position:, state: "succeeded")
    Factories.run(job:, step:, state: "succeeded", head_sha: sha, agent_diff: "patch for #{sha}")
  end

  it "blocks a paused member before recording any votes" do
    jobs.each { |job| job.update!(state: "implemented", auto_merge_enabled: true) }
    jobs.last.update!(manual_paused: true)
    submit(bulk_action: "approve")
    expect(response).to have_http_status(:conflict)
    expect(JobApproval.where(job: jobs)).to be_empty
    expect(jobs.map { |job| job.reload.state }).to all(eq("implemented"))
  end

  it "records one vote per Job without advancing a two-person review" do
    repo.update!(review_policy: "two_person")
    jobs.each { |job| job.update!(state: "implemented", auto_merge_enabled: true) }
    submit(bulk_action: "approve")
    expect(response.parsed_body.fetch("pending_job_ids")).to match_array(jobs.map(&:id))
    expect(JobApproval.where(job: jobs, user: user).pluck(:job_id)).to match_array(jobs.map(&:id))
    expect(jobs.map { |job| job.reload.state }).to all(eq("implemented"))
  end

  it "reviews the repair and rejects a new implementation even with fresh Job revisions" do
    jobs.each do |job|
      implementation(job, "original")
      implementation(job, "repair", position: 1)
      job.update!(state: "implemented", auto_merge_enabled: true)
    end
    submit(bulk_action: "review_approve")
    reviews = response.parsed_body.fetch("review_jobs")
    expect(reviews).to all(include("diff" => "patch for repair", "head_sha" => "repair"))
    implementation(jobs.last, "replacement", position: 2)
    fresh = jobs.map { |job| { type: "job", id: job.id.to_s, revision: job.reload.updated_at.utc.iso8601(6) } }
    submit(bulk_action: "commit_review_approval", targets: fresh,
      approval_choices: jobs.to_h { |job| [ job.id, "approve" ] },
      review_revisions: reviews.to_h { |row| [ row.fetch("id"), row.fetch("review_revision") ] })
    expect(response).to have_http_status(:conflict)
    expect(JobApproval.where(job: jobs)).to be_empty
  end

  it "opens review without approving and requires explicit approval for every Job" do
    jobs.each { |job| job.update!(state: "implemented", auto_merge_enabled: true) }
    jobs.each { |job| implementation(job, "current") }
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

  it "retries with the chosen configured provider and refuses an unavailable provider" do
    user.update!(codex_auth_mode: "api_key", codex_api_key: "sk-test")
    jobs.each do |job|
      job.workflows.create!(trigger_kind: "initial", state: "succeeded", finished_at: Time.current)
      job.update!(state: "implemented")
    end
    submit(bulk_action: "retry_provider", options_only: true)
    expect(response.parsed_body.fetch("options").map(&:first)).to include("codex")
    provider = PluginRecord.find_by!(name: "codex_agent")
    begin
      provider.update!(enabled: false)
      expect { submit(bulk_action: "retry:codex") }.not_to change { Workflow.where(job: jobs).count }
      expect(response).to have_http_status(:conflict)
    ensure
      provider.update!(enabled: true)
    end
    submit(bulk_action: "retry:unknown")
    expect(response).to have_http_status(:unprocessable_content)
    submit(bulk_action: "retry:codex")
    expect(response).to have_http_status(:ok)
    expect(jobs.map { |job| job.reload.latest_workflow.agent_provider }).to all(eq("codex"))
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
