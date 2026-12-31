require "rails_helper"
require "support/unlanding_feature"
require "support/request_git_remote"

RSpec.describe "API: /api/v1/app/epics", :ci_only, type: :request do
  include RequestGitRemote

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  def parse_body
    JSON.parse(response.body)
  end

  def expect_epic_receipt(epic)
    expect(parse_body).to include("v" => ApiVersion::CURRENT, "message" => be_present, "epic" => include("id" => epic.id))
    expect(parse_body).not_to include("jobs", "graph", "dependencies", "dependents", "versions", "state_transitions")
  end

  def capture_sql
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      sql = payload[:sql].to_s
      queries << sql.squish unless payload[:name].to_s.match?(/SCHEMA|TRANSACTION/)
    end
    yield
    queries
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/epics/new"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "rejects Epic unland preflight and mutation while the flag is off and reports it unavailable" do
    with_local_git do
      epic = Factories.epic(user: user, repository: repository, state: "done")
      clone_path = RepositoryBareClone.path_for(repository)
      sign_in_as(user)

      get "/api/v1/app/epics/#{epic.id}"
      expect(parse_body.dig("epic", "can_unland")).to be(false)
      expect(parse_body.dig("paths", "app_unland_path")).to be_nil
      expect(parse_body.dig("unland", "available")).to be(false)
      expect(parse_body.dig("unland", "state")).to be_nil

      get "/api/v1/app/epics/#{epic.id}/unland"
      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("unland_disabled")

      expect { post "/api/v1/app/epics/#{epic.id}/unland" }.not_to change(Job, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(clone_path).not_to exist
    end
  end

  it "keeps historical rollback visible on the Epic when the flag is off" do
    epic = Factories.epic(user: user, repository: repository, state: "done")
    rollback = Factories.job_record(user: user, repository: repository, rollback_epic: epic, state: "running")
    sign_in_as(user)

    get "/api/v1/app/epics/#{epic.id}"

    expect(parse_body.dig("unland", "state")).to eq("in_progress")
    expect(parse_body.dig("unland", "rollback_job", "id")).to eq(rollback.id)
  end

  it "preflights an Epic unland before explicitly creating its rollback" do
    enable_unlanding!
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    child = Factories.job_record(user: user, repository: repository, epic: epic, state: "closed", closure_reason: "pr_merged")
    epic.auto_complete! unless epic.reload.done?
    sign_in_as(user)
    with_landed_commit(child) do |sha|
      expect {
        get "/api/v1/app/epics/#{epic.id}/unland"
      }.not_to change(Job, :count)
      expect(response).to have_http_status(:ok), response.body
      expect(parse_body).to include("subject" => epic.slug, "commits" => [ sha ], "graders" => [ "smoke" ])

      expect {
        post "/api/v1/app/epics/#{epic.id}/unland"
      }.to change { epic.rollback_jobs.count }.by(1)
      expect(response).to have_http_status(:created)
      rollback = epic.rollback_jobs.sole
      expect(rollback.user).to eq(user)
      expect(parse_body).to include("rollback_job_id" => rollback.id, "rollback_job_slug" => rollback.slug)
    end
  end

  it "forbids a read-only collaborator from preflighting an Epic unland" do
    owner = Factories.user(email_address: "unland-owner@example.com")
    shared_repository = Factories.repository(user: owner, owner: "shared", name: "unland-read-only")
    shared_repository.repository_memberships.create!(user: user, role: "read")
    epic = Factories.epic(user: owner, repository: shared_repository, state: "in_progress")
    child = Factories.job_record(user: owner, repository: shared_repository, epic: epic, state: "closed", closure_reason: "pr_merged")
    epic.auto_complete! unless epic.reload.done?
    enable_unlanding!
    user.update!(github_token: "ghp_test")
    sign_in_as(user)

    with_landed_commit(child) do |_sha, remote_operations|
      expect {
        get "/api/v1/app/epics/#{epic.id}/unland"
      }.not_to change { remote_operations.dup }

      expect(response).to have_http_status(:forbidden)
      expect(parse_body.dig("error", "code")).to eq("forbidden")
      expect(epic.rollback_jobs).to be_empty
    end

    get "/api/v1/app/epics/#{epic.id}"
    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("epic", "can_unland")).to be(false)
  end

  it "returns the new epic form payload with the user's repositories" do
    user.update!(global_role: "user")
    sign_in_as(user)
    repository
    Factories.repository(user: Factories.user, owner: "other", name: "private")

    get "/api/v1/app/epics/new"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.dig("epic", "id")).to be_nil
    expect(body["repositories"]).to contain_exactly(include("id" => repository.id, "slug" => "acme/widgets"))
    expect(body["repositories"]).to contain_exactly(include("epic_dependency_policy" => "linear"))
    expect(body.to_s).not_to include("other/private")
    expect(body["dashboard_epics_path"]).to eq(dashboard_epics_path)
  end

  it "includes repositories writable through a team grant and permits creating an Epic there" do
    owner = Factories.user(email_address: "team-repo-owner@example.com")
    team_repository = Factories.repository(user: owner, owner: "shared", name: "team-writable")
    team = Team.create!(name: "Epic writers #{SecureRandom.hex(4)}")
    team.team_memberships.create!(user: user, role: "member")
    team.team_repositories.create!(repository: team_repository, role: "write")
    sign_in_as(user)

    get "/api/v1/app/epics/new"

    expect(response).to have_http_status(:ok)
    expect(parse_body["repositories"]).to include(include("id" => team_repository.id, "slug" => "shared/team-writable"))

    expect {
      post "/api/v1/app/epics", params: { epic: { title: "Team-owned work", repository_id: team_repository.id } }
    }.to change(Epic, :count).by(1)
    expect(response).to have_http_status(:created)
    expect(Epic.order(:id).last.repository_id).to eq(team_repository.id)
  end

  it "loads the writable repository picker with bounded access queries" do
    owner = Factories.user(email_address: "picker-repo-owner@example.com")
    team = Team.create!(name: "Picker writers #{SecureRandom.hex(4)}")
    team.team_memberships.create!(user: user, role: "member")
    sign_in_as(user)
    access_pattern = /repository_memberships|team_memberships|team_repositories/i
    add_repository = lambda do |index|
      shared_repository = Factories.repository(user: owner, owner: "shared", name: "picker-#{index}")
      team.team_repositories.create!(repository: shared_repository, role: "write")
      shared_repository
    end
    repositories = [ add_repository.call(0) ]
    baseline = capture_sql { get "/api/v1/app/epics/new" }.grep(access_pattern)
    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("repositories").pluck("id")).to eq(repositories.map(&:id))
    repositories.concat((1..3).map(&add_repository))

    queries = capture_sql { get "/api/v1/app/epics/new" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("repositories").pluck("id")).to match_array(repositories.map(&:id))
    expect(queries.grep(access_pattern).size).to be <= baseline.size
  end

  it "includes all active repositories for global admins and permits creating an Epic" do
    admin = Factories.user(email_address: "epic-admin@example.com", admin: true)
    other_repository = Factories.repository(user: user, owner: "shared", name: "admin-writable")
    sign_in_as(admin)

    get "/api/v1/app/epics/new"

    expect(response).to have_http_status(:ok)
    expect(parse_body["repositories"]).to include(include("id" => other_repository.id, "slug" => "shared/admin-writable"))

    expect {
      post "/api/v1/app/epics", params: { epic: { title: "Admin-created work", repository_id: other_repository.id } }
    }.to change(Epic, :count).by(1)
    expect(response).to have_http_status(:created)
  end

  it "lists epics for bearer-token CLI clients with repository scoping" do
    user.update!(api_token: "syrus_cli_token")
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum", state: "in_progress")
    Factories.job_record(user: user, repository: repository, epic: epic, state: "closed", closure_reason: "pr_merged")
    Factories.job_record(user: user, repository: repository, epic: epic, state: "open")
    other_user = Factories.user
    Factories.epic(user: other_user, repository: Factories.repository(user: other_user, owner: "other", name: "repo"), title: "Private")

    get "/api/v1/app/epics", params: { repo: "acme/widgets" },
      headers: { "Authorization" => "Bearer syrus_cli_token" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["epics"]).to contain_exactly(include(
      "id" => epic.id,
      "title" => "Raise the forum",
      "repository_slug" => "acme/widgets",
      "done_jobs_count" => 1,
      "total_jobs_count" => 2
    ))
    expect(parse_body.to_s).not_to include("Private")
  end

  it "returns picker epics without loading child Jobs" do
    epic = Factories.epic(user: user, repository: repository, title: "Pick me", state: "ready")
    Factories.job_record(user: user, repository: repository, epic: epic)
    sign_in_as(user)

    queries = capture_sql { get "/api/v1/app/epics", params: { compact: "picker" } }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("epics")).to contain_exactly(
      "id" => epic.id, "number" => epic.number, "title" => "Pick me", "state" => "ready", "repository_slug" => "acme/widgets"
    )
    expect(queries.grep(/FROM [`\"]jobs[`\"]/i)).to be_empty
  end

  it "shares current blockers and multi-Job activity across detail, compact and Epic progress" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    paused, waiting, repairing = %w[running queued failed].each_with_index.map do |state, index|
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: index + 1, state: state)
    end
    review = paused.workflows.create!(trigger_kind: "manual_visual_review", state: "running")
    attach_work_unit(review, state: "blocked", blocked_reason: "provider_availability")
    initial = waiting.workflows.create!(trigger_kind: "initial", state: "queued")
    attach_work_unit(initial, state: "blocked", blocked_reason: "dependency_failed")
    owner = Factories.job_record(user: user, repository: repository, issue_number: 4, state: "running")
    repair = owner.workflows.create!(trigger_kind: "ci_failure", state: "running")
    attach_work_unit(repair, member_jobs: [ owner, repairing ])
    sign_in_as(user)

    expected = { paused.id => "paused", waiting.id => "dependency_failed", repairing.id => "repairing" }
    statuses = expected.to_h do |id, stage|
      get "/api/v1/app/jobs/#{id}"
      status = parse_body.fetch("job").fetch("work_status")
      expect(status.fetch("effective_state")).to eq(stage)
      [ id, status ]
    end

    compact_path = "/api/v1/app/jobs?include_active_work=true"
    epic_path = "/api/v1/app/epics/#{epic.id}"
    [ compact_path, epic_path, "#{epic_path}/preview" ].each do |path|
      queries = capture_sql { get path }
      rows = parse_body.fetch("jobs").index_by { |row| row.fetch("id") }
      statuses.each { |id, status| expect(rows.fetch(id).fetch("work_status")).to eq(status) }
      if path == compact_path
        expect(rows.fetch(paused.id).fetch("current_step")).to be_nil
        expect(rows.fetch(repairing.id).fetch("current_step")).to eq("currently: ci failure")
      end
      # At most one batch for all three Jobs, including paths that can skip the lookup.
      expect(queries.grep(/FROM ["`]work_unit_members["`].*ORDER BY CASE work_units.state/i).size).to be <= 1
    end
    expect(parse_body.fetch("work_status_counts")).to eq(expected.values.tally)
    expect(parse_body.fetch("state_counts")).to eq("running" => 1, "queued" => 1, "failed" => 1)
  end

  it "returns aggregate progress and attention-prioritized Jobs in the bounded preview" do
    epic = Factories.epic(user: user, repository: repository, title: "Preview me")
    5.times { |index| Factories.job_record(user: user, repository: repository, epic: epic, issue_number: index + 1, state: "closed") }
    failed = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 6, state: "failed")
    sign_in_as(user)

    get "/api/v1/app/epics/#{epic.id}/preview"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("epic", "jobs_count")).to eq(6)
    expect(parse_body.fetch("jobs").size).to eq(5)
    expect(parse_body.dig("jobs", 0, "work_status", "effective_state")).to eq("failed")
    expect(parse_body.fetch("work_status_counts").values.sum).to eq(6)
    expect(parse_body.fetch("jobs").first).to include("id" => failed.id, "state" => "failed")
    expect(parse_body.fetch("state_counts")).to include("failed" => 1, "closed" => 5)
  end

  it "returns the edit epic form payload" do
    sign_in_as(user)
    epic = Factories.epic(
      user: user,
      repository: repository,
      title: "Raise the forum",
      description: "Install tasteful columns.",
      github_issue_url: "https://github.com/acme/widgets/issues/12"
    )

    get "/api/v1/app/epics/#{epic.id}/edit"

    expect(response).to have_http_status(:ok)
    expect(parse_body["epic"]).to include(
      "id" => epic.id,
      "title" => "Raise the forum",
      "description" => "Install tasteful columns.",
      "repository_id" => repository.id,
      "github_issue_url" => "https://github.com/acme/widgets/issues/12",
      "epic_dependency_policy" => "linear",
      "resolved_epic_dependency_policy" => "linear",
      "epic_path" => epic_path(epic)
    )
  end

  it "revalidates unchanged Epic form repository lists with an ETag" do
    sign_in_as(user)
    get "/api/v1/app/epics/new"
    etag = response.headers.fetch("ETag")

    get "/api/v1/app/epics/new", headers: { "If-None-Match" => etag }

    expect(response).to have_http_status(:not_modified)
  end

  it "returns the Epic detail payload with child Jobs and dependency graph data" do
    sign_in_as(user)
    epic = Factories.epic(
      user: user,
      repository: repository,
      title: "Raise the forum",
      description: "Build **columns**.",
      state: "ready",
      owner_user: user
    )
    blocker = Factories.epic(user: user, repository: repository, title: "Deliver marble", state: "done")
    EpicDependency.create!(epic: epic, depends_on_epic: blocker, derived: false)
    epic.versions.create!(
      user: user,
      title_before: "Old forum",
      title_after: "Raise the forum",
      description_before: "Build columns.",
      description_after: "Build **columns**."
    )
    job = Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      issue_number: 12,
      issue_title: "Survey forum",
      branch_name: "syrus/issue-12-#{epic.id}",
      state: "closed",
      closure_reason: "pr_merged"
    )
    dependent = Factories.job_record(user: user, repository: repository, epic: epic)
    dependent.dependencies.create!(depends_on_job: job, source: "manual", created_by_user: user)

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.dig("epic", "display_number")).to eq(epic.slug)
    expect(body.dig("epic", "description")).to eq("Build **columns**.")
    expect(body.dig("epic", "work_status", "effective_state")).to eq("ready")
    expect(body["jobs"]).to include(include("id" => job.id, "work_status" => include("outcome" => "merged")))
    expect(body.dig("epic", "stuck")).to eq(false)
    expect(body.dig("epic", "owner")).to be_nil
    expect(body.dig("epic", "owned_by_current_user")).to eq(true)
    expect(body.dig("epic", "claimable")).to eq(true)
    expect(body["epic"]).to include(
      "owner_user_id" => user.id,
      "owner_status" => "mine",
      "owner_user" => include("id" => user.id, "email_address" => user.email_address)
    )
    expect(body.dig("epic", "repository")).to include(
      "slug" => "acme/widgets",
      "repository_path" => repository_path(repository),
      "epic_dependency_policy" => "linear"
    )
    expect(body["epic"]).to include(
      "epic_dependency_policy" => "linear",
      "resolved_epic_dependency_policy" => "linear"
    )
    expect(body["summary"]).to include(
      "done_jobs_count" => 1,
      "total_jobs_count" => 2,
      "dependency_edge_count" => 1,
      "blocked" => false,
      "blocked_reason" => nil
    )
    expect(body["state_transitions"]).to contain_exactly(
      include("label" => "Move to backlog", "target_state" => "backlog"),
      include("label" => "Start", "target_state" => "in_progress"),
      include("label" => "Archive", "target_state" => "archived", "confirm" => "Archive this Epic?")
    )
    expect(body.keys).not_to include("graph", "dependencies", "dependents", "versions")
    get "/api/v1/app/epics/#{epic.id}/dependencies"
    dependency_body = parse_body
    expect(dependency_body["graph"]).to include(
      "empty" => false,
      "node_count" => 2,
      "epic_dependency_count" => 1,
      "job_blocker_count" => 0,
      "initially_open" => true
    )
    expect(dependency_body.dig("graph", "nodes")).to include(
      hash_including("kind" => "epic", "label" => include("Deliver marble"), "is_focal" => false)
    )
    expect(dependency_body.dig("graph", "edges")).to contain_exactly(
      hash_including("from_id" => "epic_#{blocker.id}", "to_id" => "epic_#{epic.id}")
    )
    expect(dependency_body["dependencies"]).to contain_exactly(include(
      "epic_id" => blocker.id,
      "title" => "Deliver marble",
      "state" => "done",
      "url" => epic_path(blocker)
    ))
    expect(dependency_body["dependents"]).to eq([])
    expect(body["jobs"]).to include(include(
      "id" => job.id,
      "slug" => job.slug,
      "label" => "#12",
      "title" => "Survey forum",
      "path" => job_path(job),
      "state" => "closed",
      "repository_slug" => "acme/widgets"
    ))
    expect(body["jobs"]).to include(include(
      "id" => dependent.id
    ))
    expect(body["jobs"].first.keys).not_to include("kind", "branch_name", "job_provider_setting", "depends_on_job_ids", "goal_provenance", "provider_availability")
    expect(body).not_to have_key("versions")

    get "/api/v1/app/epics/#{epic.id}/history"
    expect(parse_body["versions"]).to contain_exactly(include(
      "actor" => include("id" => user.id, "email_address" => user.email_address),
      "title_before" => "Old forum",
      "title_after" => "Raise the forum",
      "description_before" => "Build columns.",
      "description_after" => "Build **columns**."
    ))
    expect(body["paths"]).to include(
      "dashboard_epics_path" => dashboard_epics_path,
      "edit_epic_path" => edit_epic_path(epic),
      "app_state_path" => "/api/v1/app/epics/#{epic.id}/state",
      "app_archive_path" => "/api/v1/app/epics/#{epic.id}/archive",
      "app_claim_path" => "/api/v1/app/epics/#{epic.id}/claim",
      "app_unclaim_path" => "/api/v1/app/epics/#{epic.id}/unclaim",
      "app_reassign_path" => "/api/v1/app/epics/#{epic.id}/reassign",
      "app_dependencies_path" => "/api/v1/app/epics/#{epic.id}/dependencies"
    )
  end

  it "deduplicates overlapping historical Epic dependency rows in the detail payload" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Build forum", state: "in_progress")
    blocker = Factories.epic(user: user, repository: repository, title: "Deliver marble")
    now = Time.current
    EpicDependency.insert_all!([
      { epic_id: epic.id, depends_on_epic_id: blocker.id, derived: false, created_at: now, updated_at: now },
      { epic_id: epic.id, depends_on_epic_id: blocker.id, derived: true, created_at: now, updated_at: now }
    ])

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.dig("summary", "dependency_edge_count")).to eq(1)
    expect(body.dig("epic", "execution_blocked_on")).to eq([ "Deliver marble" ])

    # The dependency list and graph are their own endpoint now, fetched when
    # the Epic's dependency view is opened rather than on every detail load.
    get "/api/v1/app/epics/#{epic.id}/dependencies"

    expect(response).to have_http_status(:ok)
    detail = parse_body
    expect(detail["dependencies"]).to contain_exactly(include("epic_id" => blocker.id, "title" => "Deliver marble"))
    expect(detail.dig("graph", "epic_dependency_count")).to eq(1)
    expect(detail.dig("graph", "edges")).to contain_exactly(
      include("from_id" => "epic_#{blocker.id}", "to_id" => "epic_#{epic.id}")
    )
  end

  it "does not preload every child Job workflow on the Epic detail payload" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum", state: "ready")
    2.times do |index|
      job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: index + 1)
      3.times do
        Workflow.create!(job: job, trigger_kind: "retry", state: "failed")
      end
    end

    queries = capture_sql do
      get "/api/v1/app/epics/#{epic.id}"
    end

    expect(response).to have_http_status(:ok)
    broad_workflow_preload = /SELECT\s+["`]?workflows["`]?\.\*\s+FROM\s+["`]?workflows["`]?\s+WHERE\s+["`]?workflows["`]?\.[ "`]?job_id["`]?\s+IN/i
    expect(queries).not_to include(match(broad_workflow_preload))
  end

  it "omits per-Job deployment stages from Epic detail rows" do
    sign_in_as(user)
    RepoDeploymentStagesReader.clear_cache!(repository)
    stub_repository_content(repository, files: { ".syrus.yml" => <<~YAML })
      deployment_stages:
        - { name: staging, label: Staging, tag: staging }
        - { name: production, label: Production, tag: production }
    YAML
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum")
    landed = Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      issue_number: 12,
      issue_title: "Survey forum",
      landed_sha: "merge-sha",
      state: "closed",
      closure_reason: "pr_merged"
    )
    unlanded = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 13, issue_title: "Open forum", state: "open")
    reached_at = Time.zone.parse("2026-07-30 12:00:00 UTC")
    JobDeploymentStageStatus.create!(job: landed, stage_name: "staging", reached_at: reached_at, tag_sha: "tag-sha")

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    jobs = parse_body.fetch("jobs")
    expect(jobs.find { |job| job.fetch("id") == landed.id }).to include("landed" => true)
    expect(jobs.find { |job| job.fetch("id") == unlanded.id }).to include("landed" => false)
    expect(jobs).to all(satisfy { |job| !job.key?("deployment_stages") })
  ensure
    RepoDeploymentStagesReader.clear_cache!(repository)
  end

  it "orders Epic detail child Jobs by dependency chain, not creation id" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum")
    # Created in ascending-id order 1, 2, 3, but chained so job3 (highest id,
    # filed first on GitHub) is actually the first to implement: job1 depends
    # on job2, job2 depends on job3, job3 has no upstream dependency.
    job1 = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 3)
    job2 = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 2)
    job3 = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 1)
    job1.dependencies.create!(depends_on_job: job2, source: "manual", created_by_user: user)
    job2.dependencies.create!(depends_on_job: job3, source: "manual", created_by_user: user)

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("jobs").map { |job| job.fetch("id") }).to eq([ job3.id, job2.id, job1.id ])
  end

  it "omits deployment stage data on Epic detail child Jobs when no stages are configured" do
    sign_in_as(user)
    stub_repository_content(repository, files: {})
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum")
    job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 12)

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    rendered = parse_body.fetch("jobs").find { |candidate| candidate.fetch("id") == job.id }
    expect(rendered).not_to have_key("deployment_stages")
  end

  it "batches provider availability lookups for Epic detail child Jobs" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum")
    ProviderAvailabilityEvidence.record_codex_success!(user: user, source: "chat_turn_success")
    path = "/api/v1/app/epics/#{epic.id}/provider_availability"
    Factories.job_record(user: user, repository: repository, epic: epic, job_provider_setting: "codex")
    baseline = capture_sql { get path }
    expect(response).to have_http_status(:ok)
    4.times do |index|
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: index + 50, job_provider_setting: "codex")
    end
    App::ProviderAvailability.clear_cache!(user: user, provider: "codex")
    queries = capture_sql { get path }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("provider_availability", "codex")).to include("provider" => "codex", "state" => "available")
    # Default account resolution precedes the evidence cache, so repeated
    # lookups can still issue one account query per child on a cache hit.
    %w[provider_accounts provider_availability_evidences].each do |table|
      reads = /FROM ["`]?#{table}\b/i
      expect(queries.grep(reads).size).to be <= baseline.grep(reads).size,
        "Expected #{table} reads to stay bounded as children were added"
    end
  end

  it "includes aggregate deployment_stages on the epic payload for a done epic with landed jobs" do
    sign_in_as(user)
    RepoDeploymentStagesReader.clear_cache!(repository)
    stub_repository_content(repository, files: { ".syrus.yml" => <<~YAML })
      deployment_stages:
        - { name: staging, label: Staging, tag: staging }
        - { name: production, label: Production, tag: production }
    YAML
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum")
    job1 = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 12, landed_sha: "sha1", state: "closed", closure_reason: "pr_merged")
    job2 = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 13, landed_sha: "sha2", state: "closed", closure_reason: "pr_merged")
    epic.update_columns(state: "done")
    staging_at_1 = Time.zone.parse("2026-07-28 10:00:00 UTC")
    staging_at_2 = Time.zone.parse("2026-07-29 10:00:00 UTC")
    production_at_1 = Time.zone.parse("2026-07-30 10:00:00 UTC")
    JobDeploymentStageStatus.create!(job: job1, stage_name: "staging", reached_at: staging_at_1, tag_sha: "staging-sha")
    JobDeploymentStageStatus.create!(job: job2, stage_name: "staging", reached_at: staging_at_2, tag_sha: "staging-sha-2")
    JobDeploymentStageStatus.create!(job: job1, stage_name: "production", reached_at: production_at_1, tag_sha: "prod-sha")

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    stages = parse_body.fetch("deployment_stages")
    expect(stages).to contain_exactly(
      {
        "name" => "staging",
        "label" => "Staging",
        "scope" => "repository",
        "reached_count" => 2,
        "total" => 2,
        "reached_at" => staging_at_2.iso8601
      },
      {
        "name" => "production",
        "label" => "Production",
        "scope" => "repository",
        "reached_count" => 1,
        "total" => 2,
        "reached_at" => production_at_1.iso8601
      }
    )
  ensure
    RepoDeploymentStagesReader.clear_cache!(repository)
  end

  it "omits aggregate deployment_stages from the epic payload when the epic is not done" do
    sign_in_as(user)
    RepoDeploymentStagesReader.clear_cache!(repository)
    stub_repository_content(repository, files: { ".syrus.yml" => <<~YAML })
      deployment_stages:
        - { name: staging, label: Staging, tag: staging }
    YAML
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum", state: "in_progress")
    job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 12, landed_sha: "sha1", state: "closed", closure_reason: "pr_merged")
    JobDeploymentStageStatus.create!(job: job, stage_name: "staging", reached_at: Time.current, tag_sha: nil)

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body).not_to have_key("deployment_stages")
  ensure
    RepoDeploymentStagesReader.clear_cache!(repository)
  end

  it "omits aggregate deployment_stages from the epic payload when no stages are configured" do
    sign_in_as(user)
    stub_repository_content(repository, files: {})
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum", state: "done")
    Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 12, landed_sha: "sha1", state: "closed", closure_reason: "pr_merged")

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body).not_to have_key("deployment_stages")
  end

  it "omits aggregate deployment_stages from the epic payload when no jobs have landed" do
    sign_in_as(user)
    RepoDeploymentStagesReader.clear_cache!(repository)
    stub_repository_content(repository, files: { ".syrus.yml" => <<~YAML })
      deployment_stages:
        - { name: staging, label: Staging, tag: staging }
    YAML
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum", state: "done")
    Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 12, state: "open")

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body).not_to have_key("deployment_stages")
  ensure
    RepoDeploymentStagesReader.clear_cache!(repository)
  end

  it "reports landing as an apparent status when a child Job is landing" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Ship it", state: "in_progress")
    Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 12, state: "landing")

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.dig("epic", "state")).to eq("in_progress")
    expect(body.dig("epic", "landing")).to eq(true)
  end

  it "reports landing false when no child Job is landing" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Ship it", state: "in_progress")
    Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 12, state: "approved")

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("epic", "landing")).to eq(false)
  end

  it "includes stuck status in the Epic detail payload" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Stalled forum", state: "in_progress")
    Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      issue_number: 12,
      issue_title: "Cancelled child",
      state: "closed",
      closure_reason: "cancelled"
    )

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("epic", "stuck")).to eq(true)
  end

  it "offers Mark as done for in-progress Epics whose child Jobs are all closed" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Stalled forum", state: "in_progress")
    Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      issue_number: 12,
      issue_title: "Cancelled child",
      state: "closed",
      closure_reason: "cancelled"
    )

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["state_transitions"]).to include(
      include("label" => "Mark as done", "target_state" => "done")
    )
  end

  it "keeps a generic blocker for private proposal and Job targets on a shared Epic" do
    owner = Factories.user
    shared = Factories.repository(user: owner)
    shared.repository_memberships.create!(user: user, role: "read")
    epic = Factories.epic(user: owner, repository: shared)
    chat = ChatSession.create!(user: owner, repository: shared)
    card = chat.proposals.create!(slug: "sensitive", title: "API", body: "Build.", kind: "job")
    gate = EpicDependency.create!(epic: epic, unresolved_chat_proposal: card)
    sign_in_as(user)
    generic = { "key" => "stack_dependencies_not_ready" }

    get "/api/v1/app/epics/#{epic.id}"
    expect(parse_body["summary"]).to include("blocked" => true, "blocked_reason" => generic)

    upstream = Factories.job_record(user: owner, repository: Factories.repository(user: owner))
    gate.resolve!(depends_on_job: upstream)
    get "/api/v1/app/epics/#{epic.id}"
    expect(parse_body["summary"]).to include("blocked" => true, "blocked_reason" => generic)
  end

  it "reports the stage still blocking an Epic after merge" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    upstream = Factories.job_record(user: user, repository: repository, state: "closed", closure_reason: "pr_merged")
    stage = SyrusYml::DeploymentStage.new(name: "production", label: "Production", tag: "prod", tag_pattern: nil)
    allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(
      RepoDeploymentStagesReader::Result.new(stages: [ stage ], source: ".syrus.yml", note: nil)
    )
    EpicDependency.create!(epic: epic, depends_on_job: upstream, satisfaction_mode: "deployment_stage",
                           required_deployment_stage_name: "production")
    get "/api/v1/app/epics/#{epic.id}"
    expect(parse_body.dig("summary", "blocked_reason")).to eq(
      "key" => "waiting_for_deployment_stage", "params" => { "slug" => upstream.slug, "stage" => "production" }
    )
  end

  it "surfaces Job dependency blocked reasons on the Epic detail payload" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, state: "ready")
    prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 8, state: "queued")
    EpicDependency.create!(epic: epic, depends_on_job: prerequisite)

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["summary"]).to include(
      "blocked" => true,
      "blocked_reason" => {
        "key" => "waiting_to_merge",
        "params" => { "slug" => prerequisite.slug }
      }
    )
    expect(parse_body).not_to have_key("dependencies")
  end

  it "creates an Epic dependency and returns the updated detail payload" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Chat search UI")
    blocker = Factories.epic(user: user, repository: repository, title: "Chat FTS5 infrastructure", state: "in_progress")

    expect {
      post "/api/v1/app/epics/#{epic.id}/dependencies", params: { depends_on_epic_id: blocker.id }, as: :json
    }.to change(EpicDependency, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.epics.dependency_added"))
    expect_epic_receipt(epic)
    expect(epic.reload.dependencies.pluck(:depends_on_epic_id)).to eq([ blocker.id ])
  end

  it "reports derived landing in both directions of an Epic dependency" do
    sign_in_as(user)
    upstream, downstream = %w[Upstream Downstream].each_with_index.map do |title, index|
      epic = Factories.epic(user: user, repository: repository, title: title, state: "in_progress")
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: index + 1, state: "landing")
      epic
    end
    downstream.dependencies.create!(depends_on_epic: upstream)

    get "/api/v1/app/epics/#{downstream.id}/dependencies"
    expect(parse_body.dig("dependencies", 0, "work_status", "effective_state")).to eq("landing")
    get "/api/v1/app/epics/#{upstream.id}/dependencies"
    expect(parse_body.dig("dependents", 0, "work_status", "effective_state")).to eq("landing")
  end

  it "rejects Epic dependencies that would create a cycle" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Chat search UI")
    blocker = Factories.epic(user: user, repository: repository, title: "Chat FTS5 infrastructure")
    EpicDependency.create!(epic: blocker, depends_on_epic: epic)

    expect {
      post "/api/v1/app/epics/#{epic.id}/dependencies", params: { depends_on_epic_id: blocker.id }, as: :json
    }.not_to change(EpicDependency, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
  end

  it "rejects adding a dependency when the user cannot write to the prerequisite Epic's repository" do
    owner = Factories.user(email_address: "prerequisite-owner@example.com")
    prerequisite_repository = Factories.repository(user: owner, owner: "shared", name: "read-only-prerequisite")
    prerequisite_repository.repository_memberships.create!(user: user, role: "read")
    epic = Factories.epic(user: user, repository: repository, title: "Writable dependent")
    blocker = Factories.epic(user: owner, repository: prerequisite_repository, title: "Read-only prerequisite")
    sign_in_as(user)

    expect {
      post "/api/v1/app/epics/#{epic.id}/dependencies", params: { depends_on_epic_id: blocker.id }, as: :json
    }.not_to change(EpicDependency, :count)

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  it "removes an Epic dependency and treats double-delete as success" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Chat search UI")
    blocker = Factories.epic(user: user, repository: repository, title: "Chat FTS5 infrastructure")
    EpicDependency.create!(epic: epic, depends_on_epic: blocker)

    expect {
      delete "/api/v1/app/epics/#{epic.id}/dependencies/#{blocker.id}", as: :json
    }.to change(EpicDependency, :count).by(-1)

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.epics.dependency_removed"))
    expect_epic_receipt(epic)

    expect {
      delete "/api/v1/app/epics/#{epic.id}/dependencies/#{blocker.id}", as: :json
    }.not_to change(EpicDependency, :count)

    expect(response).to have_http_status(:ok)
    expect_epic_receipt(epic)
  end

  it "claims and unclaims ready Epics through the app API" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, state: "ready")

    patch "/api/v1/app/epics/#{epic.id}/claim"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.epics.claimed"))
    expect(parse_body.dig("epic", "owner")).to include("id" => user.id, "email_address" => user.email_address)
    expect(epic.reload.owner).to eq(user)
    expect(epic.claimed_at).to be_present

    patch "/api/v1/app/epics/#{epic.id}/unclaim"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.epics.unclaimed"))
    expect(parse_body.dig("epic", "owner")).to be_nil
    expect(epic.reload.owner).to be_nil
    expect(epic.claimed_at).to be_nil
  end

  it "does not accept the legacy owner_id parameter from a repository writer" do
    admin = Factories.user(admin: true)
    writer = Factories.user(admin: false)
    shared_repository = Factories.repository(user: admin, owner: "acme", name: "legacy-reassign")
    shared_repository.repository_memberships.create!(user: writer, role: "write")
    first_owner = Factories.user(email_address: "first@example.com")
    next_owner = Factories.user(email_address: "next@example.com")
    shared_repository.repository_memberships.create!(user: next_owner, role: "write")
    epic = Factories.epic(user: admin, repository: shared_repository, state: "ready", owner: first_owner, claimed_at: 1.hour.ago)
    sign_in_as(writer)

    patch "/api/v1/app/epics/#{epic.id}/reassign", params: { owner_id: next_owner.id }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(epic.reload.owner).to eq(first_owner)
  end

  it "marks unclaimed Epics in app payloads" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, owner_user: nil)

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["epic"]).to include(
      "owner_user_id" => nil,
      "owner_status" => "unclaimed",
      "owner_user" => nil
    )
  end

  it "claims an unclaimed Epic atomically through the app API" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, owner_user: nil)
    unowned_child = Factories.job_record(user: user, repository: repository, epic: epic, owner_user: nil)
    existing_owner = Factories.user(email_address: "already-owned@example.com")
    # A mismatched owner can no longer be assigned into a populated Epic
    # through the normal create/update path (Job's
    # epic_children_share_one_effective_owner validation); simulate this
    # legacy multi-owner state by flipping the owner directly after create.
    owned_child = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 43, owner_user: user)
    owned_child.update_column(:owner_user_id, existing_owner.id)

    patch "/api/v1/app/epics/#{epic.id}/claim"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.epics.claimed"))
    expect(parse_body["epic"]).to include(
      "owner_user_id" => user.id,
      "owner_status" => "mine",
      "owner_user" => include("id" => user.id, "email_address" => user.email_address)
    )
    expect(epic.reload.owner_user).to eq(user)
    expect(unowned_child.reload.owner_user).to eq(user)
    expect(owned_child.reload.owner_user).to eq(existing_owner)
    expect_epic_receipt(epic)
  end

  it "rejects claim races instead of overwriting the current owner" do
    sign_in_as(user)
    current_owner = Factories.user(email_address: "owner@example.com")
    epic = Factories.epic(user: user, repository: repository, owner_user: current_owner)
    unowned_child = Factories.job_record(user: user, repository: repository, epic: epic)
    unowned_child.update_columns(owner_user_id: nil) # simulate a legacy child that predates owner propagation

    patch "/api/v1/app/epics/#{epic.id}/claim"

    expect(response).to have_http_status(:conflict)
    expect(parse_body.dig("error", "code")).to eq("epic_already_owned")
    expect(parse_body.dig("error", "message")).to include("owner@example.com")
    expect(epic.reload.owner_user).to eq(current_owner)
    expect(unowned_child.reload.owner_user).to be_nil
  end

  it "returns a clear error when claiming an Epic already claimed by the current user" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, owner_user: user)

    patch "/api/v1/app/epics/#{epic.id}/claim"

    expect(response).to have_http_status(:conflict)
    expect(parse_body.dig("error", "code")).to eq("epic_already_owned")
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.epics.already_claimed_by_you"))
    expect(epic.reload.owner_user).to eq(user)
  end

  it "unclaims an Epic owned by the current user" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, owner_user: user)

    patch "/api/v1/app/epics/#{epic.id}/unclaim"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.epics.unclaimed"))
    expect(parse_body["epic"]).to include(
      "owner_user_id" => nil,
      "owner_status" => "unclaimed",
      "owner_user" => nil
    )
    expect(epic.reload.owner_user).to be_nil
  end

  it "does not let a non-owner unclaim someone else's Epic" do
    admin = Factories.user(admin: true)
    regular = Factories.user(admin: false)
    regular_repo = Factories.repository(user: regular, owner: "acme", name: "tiles")
    owner = Factories.user(email_address: "owner@example.com")
    epic = Factories.epic(user: regular, repository: regular_repo, owner_user: owner)
    sign_in_as(regular)

    patch "/api/v1/app/epics/#{epic.id}/unclaim"

    expect(admin).to be_admin
    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(epic.reload.owner_user).to eq(owner)
  end

  it "lets an admin unclaim an Epic owned by another user" do
    admin = Factories.user(admin: true)
    admin_repo = Factories.repository(user: admin, owner: "acme", name: "roads")
    owner = Factories.user(email_address: "owner@example.com")
    epic = Factories.epic(user: admin, repository: admin_repo, owner_user: owner)
    sign_in_as(admin)

    patch "/api/v1/app/epics/#{epic.id}/unclaim"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.epics.unclaimed"))
    expect(epic.reload.owner_user).to be_nil
  end

  it "reassigns Epic ownership for admins" do
    admin = Factories.user(admin: true)
    admin_repo = Factories.repository(user: admin, owner: "acme", name: "forums")
    new_owner = Factories.user(email_address: "assignee@example.com")
    admin_repo.repository_memberships.create!(user: new_owner, role: "write")
    epic = Factories.epic(user: admin, repository: admin_repo, owner_user: nil)
    unowned_child = Factories.job_record(user: admin, repository: admin_repo, epic: epic, owner_user: nil)
    previous_child_owner = Factories.user(email_address: "previous-child@example.com")
    # A mismatched owner can no longer be assigned into a populated Epic
    # through the normal create/update path (Job's
    # epic_children_share_one_effective_owner validation); simulate this
    # legacy multi-owner state by flipping the owner directly after create.
    owned_child = Factories.job_record(user: admin, repository: admin_repo, epic: epic, issue_number: 43, owner_user: admin)
    owned_child.update_column(:owner_user_id, previous_child_owner.id)
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: owned_child)
    sign_in_as(admin)


    patch "/api/v1/app/epics/#{epic.id}/reassign", params: { owner_user_id: new_owner.id }

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.epics.reassigned"))
    expect(parse_body["epic"]).to include(
      "owner_user_id" => new_owner.id,
      "owner_status" => "other_owned",
      "owner_user" => include("id" => new_owner.id, "email_address" => "assignee@example.com")
    )
    expect(epic.reload.owner_user).to eq(new_owner)
    expect(unowned_child.reload.owner_user).to eq(new_owner)
    expect(owned_child.reload.owner_user).to eq(new_owner)
    expect(workflow.reload.user).to eq(new_owner)
  end

  it "rejects reassigning an Epic to a user without repository write access" do
    admin = Factories.user(admin: true)
    admin_repo = Factories.repository(user: admin, owner: "acme", name: "read-only-reassign")
    next_owner = Factories.user(email_address: "reader@example.com")
    admin_repo.repository_memberships.create!(user: next_owner, role: "read")
    epic = Factories.epic(user: admin, repository: admin_repo, state: "ready", owner_user: admin)
    child = Factories.job_record(user: admin, repository: admin_repo, epic: epic, owner_user: admin)
    sign_in_as(admin)

    patch "/api/v1/app/epics/#{epic.id}/reassign", params: { owner_user_id: next_owner.id }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(epic.reload.owner_user).to eq(admin)
    expect(child.reload.owner_user).to eq(admin)
  end

  it "requires admin access to reassign Epic ownership" do
    Factories.user(admin: true)
    regular = Factories.user(admin: false)
    regular_repo = Factories.repository(user: regular, owner: "acme", name: "baths")
    new_owner = Factories.user(email_address: "assignee@example.com")
    epic = Factories.epic(user: regular, repository: regular_repo, owner_user: regular)
    sign_in_as(regular)

    patch "/api/v1/app/epics/#{epic.id}/reassign", params: { owner_user_id: new_owner.id }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(epic.reload.owner_user).to eq(regular)
  end

  it "rejects reassigning to an unknown or current owner" do
    admin = Factories.user(admin: true)
    admin_repo = Factories.repository(user: admin, owner: "acme", name: "arches")
    owner = Factories.user(email_address: "owner@example.com")
    admin_repo.repository_memberships.create!(user: owner, role: "write")
    epic = Factories.epic(user: admin, repository: admin_repo, owner_user: owner)
    sign_in_as(admin)

    patch "/api/v1/app/epics/#{epic.id}/reassign", params: { owner_user_id: 999_999 }

    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "code")).to eq("owner_not_found")
    expect(epic.reload.owner_user).to eq(owner)

    patch "/api/v1/app/epics/#{epic.id}/reassign", params: { owner_user_id: owner.id }

    expect(response).to have_http_status(:conflict)
    expect(parse_body.dig("error", "code")).to eq("epic_already_owned")
    expect(parse_body.dig("error", "message")).to include("owner@example.com")
    expect(epic.reload.owner_user).to eq(owner)
  end

  it "advances Epic state through the app API and returns a refreshed detail payload" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, state: "ready")
    job = Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")

    expect {
      patch "/api/v1/app/epics/#{epic.id}/state", params: { target_state: "in_progress" }
    }.to change(Run, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.epics.updated"))
    expect(parse_body.dig("epic", "state")).to eq("in_progress")
    expect(parse_body.dig("epic", "owner")).to include("id" => user.id)
    expect(epic.reload).to be_in_progress
    expect(epic.owner).to eq(user)
    expect(job.reload).to be_queued
  end

  it "force-starts a backlog Epic with override (the chat Start action)" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, state: "backlog")
    job = Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")

    patch "/api/v1/app/epics/#{epic.id}/state", params: { target_state: "in_progress", override: true }

    expect(response).to have_http_status(:ok)
    expect(epic.reload).to be_in_progress
    expect(job.reload).not_to be_blocked_by_epic
  end

  describe "POST /api/v1/app/epics/:id/start" do
    it "starts a ready Epic and dispatches its held child Jobs" do
      sign_in_as(user)
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      job = Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")

      expect {
        post "/api/v1/app/epics/#{epic.id}/start"
      }.to change(Run, :count).by(1)

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("message" => I18n.t("api.epics.started"))
      expect(parse_body.dig("epic", "state")).to eq("in_progress")
      expect(parse_body.dig("epic", "startable")).to be(false)
      expect(epic.reload).to be_in_progress
      expect(epic.owner_user).to eq(user)
      expect(job.reload).to be_queued
    end

    it "starts a backlog Epic and releases only children whose dependencies are satisfied" do
      sign_in_as(user)
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      free_child = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 41, state: "blocked_by_epic")
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 40, state: "queued")
      gated_child = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 42, state: "blocked_by_epic")
      JobDependency.create!(job: gated_child, depends_on_job: prerequisite, source: "manual")
      epic.move_to_backlog!

      expect {
        post "/api/v1/app/epics/#{epic.id}/start"
      }.to change(Run, :count).by(1)

      expect(response).to have_http_status(:ok)
      expect(epic.reload).to be_in_progress
      expect(free_child.reload).to be_queued
      expect(free_child.runs.count).to eq(1)
      expect(gated_child.reload).to be_queued
      expect(gated_child.runs.count).to eq(0)
      expect(gated_child.workflows.queued.count).to eq(1)
    end

    it "is idempotent when the Epic is already in progress" do
      sign_in_as(user)
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")

      post "/api/v1/app/epics/#{epic.id}/start"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("epic", "state")).to eq("in_progress")
      expect(epic.reload).to be_in_progress
    end

    it "409s when the Epic is claimed by another user" do
      sign_in_as(user)
      claimant = Factories.user(email_address: "claimant@example.com")
      epic = Factories.epic(user: user, repository: repository, state: "ready", owner: claimant, owner_user: claimant, claimed_at: 1.hour.ago)
      Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")

      post "/api/v1/app/epics/#{epic.id}/start"

      expect(response).to have_http_status(:conflict)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.epics.start_claimed_by_other"))
      expect(epic.reload).to be_ready
    end

    it "records start intent when Epic dependencies are unfinished without releasing held children" do
      sign_in_as(user)
      blocker = Factories.epic(user: user, repository: repository, title: "Pave the road first", state: "in_progress")
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      child = Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")
      epic.dependencies.create!(depends_on_epic: blocker)

      expect {
        post "/api/v1/app/epics/#{epic.id}/start"
      }.not_to change(Run, :count)

      expect(response).to have_http_status(:ok)
      expect(epic.reload).to be_in_progress
      expect(child.reload).to be_blocked_by_epic
    end

    it "409s when the Epic has no child Jobs" do
      sign_in_as(user)
      epic = Factories.epic(user: user, repository: repository, state: "backlog")

      expect {
        post "/api/v1/app/epics/#{epic.id}/start"
      }.not_to change(Run, :count)

      expect(response).to have_http_status(:conflict)
      expect(parse_body.dig("error", "code")).to eq("epic_not_startable")
      expect(parse_body.dig("error", "message")).to eq(
        I18n.t("api.epics.start_children_empty")
      )
      expect(epic.reload).to be_backlog
    end

    it "404s for Epics the user cannot access" do
      sign_in_as(user)
      other_user = Factories.user
      other_epic = Factories.epic(user: other_user, repository: Factories.repository(user: other_user, owner: "other", name: "repo"), state: "ready")

      post "/api/v1/app/epics/#{other_epic.id}/start"

      expect(response).to have_http_status(:not_found)
      expect(other_epic.reload).to be_ready
    end

    it "403s for product owners" do
      user.update!(role: "product_owner")
      sign_in_as(user)
      epic = Factories.epic(user: user, repository: repository, state: "ready")

      post "/api/v1/app/epics/#{epic.id}/start"

      expect(response).to have_http_status(:forbidden)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.epics.product_owner_forbidden"))
      expect(epic.reload).to be_ready
    end

    it "exposes startable and the start path in the detail payload" do
      sign_in_as(user)
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")

      get "/api/v1/app/epics/#{epic.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("epic", "startable")).to be(true)
      expect(parse_body.dig("epic", "execution_blocked_on")).to eq([])
      expect(parse_body.dig("paths", "app_start_path")).to eq("/api/v1/app/epics/#{epic.id}/start")
    end

    it "marks dependency-blocked Epics startable because readiness only gates child execution" do
      sign_in_as(user)
      blocker = Factories.epic(user: user, repository: repository, title: "Pave the road first", state: "backlog")
      epic = Factories.epic(user: user, repository: repository, state: "backlog")
      Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")
      epic.dependencies.create!(depends_on_epic: blocker)

      get "/api/v1/app/epics/#{epic.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("epic", "startable")).to be(true)
      expect(parse_body.dig("epic", "execution_blocked_on")).to eq([])
    end
  end

  it "does not take over an already-owned Epic when moving to in-progress" do
    sign_in_as(user)
    owner = Factories.user(email_address: "owner@example.com")
    epic = Factories.epic(user: user, repository: repository, state: "ready", owner: owner, claimed_at: 1.hour.ago)
    Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")

    patch "/api/v1/app/epics/#{epic.id}/state", params: { target_state: "in_progress" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("transition_not_allowed")
    expect(epic.reload.owner).to eq(owner)
    expect(epic).to be_ready
  end

  it "claims an unclaimed Epic for the current user when moving it to in-progress" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, state: "ready", owner_user: nil)
    unowned_child = Factories.job_record(user: user, repository: repository, epic: epic, owner_user: nil)
    existing_owner = Factories.user(email_address: "already-owned@example.com")
    # A mismatched owner can no longer be assigned into a populated Epic
    # through the normal create/update path (Job's
    # epic_children_share_one_effective_owner validation); simulate this
    # legacy multi-owner state by flipping the owner directly after create.
    owned_child = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 43, owner_user: user)
    owned_child.update_column(:owner_user_id, existing_owner.id)

    patch "/api/v1/app/epics/#{epic.id}/state", params: { target_state: "in_progress" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("epic", "state")).to eq("in_progress")
    expect(parse_body["epic"]).to include(
      "owner_user_id" => user.id,
      "owner_status" => "mine",
      "owner_user" => include("id" => user.id, "email_address" => user.email_address)
    )
    expect(epic.reload.owner_user).to eq(user)
    expect(unowned_child.reload.owner_user).to eq(user)
    expect(owned_child.reload.owner_user).to eq(existing_owner)
    expect_epic_receipt(epic)
  end

  it "does not take over an already-owned Epic when moving it to in-progress" do
    sign_in_as(user)
    owner = Factories.user(email_address: "owner@example.com")
    epic = Factories.epic(user: user, repository: repository, state: "ready", owner_user: owner)
    unowned_child = Factories.job_record(user: user, repository: repository, epic: epic)
    unowned_child.update_columns(owner_user_id: nil) # simulate a legacy child that predates owner propagation

    patch "/api/v1/app/epics/#{epic.id}/state", params: { target_state: "in_progress" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("epic", "state")).to eq("in_progress")
    expect(parse_body["epic"]).to include(
      "owner_user_id" => owner.id,
      "owner_status" => "other_owned",
      "owner_user" => include("id" => owner.id, "email_address" => "owner@example.com")
    )
    expect(epic.reload.owner_user).to eq(owner)
    expect(unowned_child.reload.owner_user).to be_nil
  end

  it "moves ready Epics back to backlog through the app API" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, state: "ready")

    patch "/api/v1/app/epics/#{epic.id}/state", params: { target_state: "backlog" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("epic", "state")).to eq("backlog")
    expect(epic.reload).to be_backlog
  end

  it "moves backlog Epics with child Jobs to ready through the app API" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, state: "ready")
    Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")
    epic.move_to_backlog!

    patch "/api/v1/app/epics/#{epic.id}/state", params: { target_state: "ready" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("epic", "state")).to eq("ready")
    expect(epic.reload).to be_ready
  end

  it "rejects product-owner attempts to advance Epics through the app API" do
    user.update!(role: "product_owner")
    sign_in_as(user)

    backlog = Factories.epic(user: user, repository: repository, state: "backlog")
    Factories.job_record(user: user, repository: repository, epic: backlog, state: "blocked_by_epic")
    backlog.move_to_backlog!
    patch "/api/v1/app/epics/#{backlog.id}/state", params: { target_state: "ready" }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.epics.product_owner_forbidden"))
    expect(backlog.reload).to be_backlog

    ready = Factories.epic(user: user, repository: repository, state: "ready")
    patch "/api/v1/app/epics/#{ready.id}/state", params: { target_state: "in_progress" }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.epics.product_owner_forbidden"))
    expect(ready.reload).to be_ready

    in_progress = Factories.epic(user: user, repository: repository, state: "in_progress")
    Factories.job_record(user: user, repository: repository, epic: in_progress, state: "closed", closure_reason: "pr_merged")
    patch "/api/v1/app/epics/#{in_progress.id}/state", params: { target_state: "done" }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.epics.product_owner_forbidden"))
    expect(in_progress.reload).to be_in_progress
  end

  it "marks an in-progress Epic as done when all child Jobs are closed" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      issue_number: 34,
      state: "closed",
      closure_reason: "cancelled"
    )

    patch "/api/v1/app/epics/#{epic.id}/state", params: { target_state: "done" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("epic", "state")).to eq("done")
    expect(epic.reload).to be_done
    expect(epic.done_at).to be_present
  end

  it "does not mark an in-progress Epic as done while child Jobs remain open" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 34, state: "closed", closure_reason: "cancelled")
    Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 35, state: "queued")

    patch "/api/v1/app/epics/#{epic.id}/state", params: { target_state: "done" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("transition_not_allowed")
    expect(epic.reload).to be_in_progress
  end

  it "rejects unavailable and unknown app API Epic state transitions" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, state: "backlog")

    patch "/api/v1/app/epics/#{epic.id}/state", params: { target_state: "ready" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("transition_not_allowed")
    expect(epic.reload).to be_backlog

    patch "/api/v1/app/epics/#{epic.id}/state", params: { target_state: "done" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("transition_not_allowed")
    expect(epic.reload).to be_backlog

    patch "/api/v1/app/epics/#{epic.id}/state", params: { target_state: "defenestrated" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("unknown_state")
    expect(epic.reload).to be_backlog
  end

  it "archives an Epic through the app API" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, state: "ready")

    patch "/api/v1/app/epics/#{epic.id}/archive"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.epics.archived"))
    expect(parse_body.dig("epic", "state")).to eq("archived")
    expect(epic.reload).to be_archived
  end

  it "creates an epic and returns its redirect path" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/epics", params: {
        epic: {
          title: "Raise the forum",
          description: "Install tasteful columns.",
          repository_id: repository.id,
          github_issue_url: "https://github.com/acme/widgets/issues/12"
        }
      }
    }.to change { user.epics.count }.by(1)

    expect(response).to have_http_status(:created)
    epic = user.epics.order(:id).last
    expect(epic).to have_attributes(
      title: "Raise the forum",
      description: "Install tasteful columns.",
      repository_id: repository.id,
      github_issue_url: "https://github.com/acme/widgets/issues/12",
      epic_dependency_policy: "linear"
    )
    expect(parse_body).to include(
      "message" => I18n.t("api.epics.created"),
      "redirect_to" => epic_path(epic)
    )
    expect(parse_body.dig("epic", "number")).to eq(epic.number)
    expect(parse_body.dig("epic", "display_number")).to eq(epic.slug)
  end

  it "creates an epic using a repository slug" do
    sign_in_as(user)

    post "/api/v1/app/epics", params: {
      epic: {
        title: "Raise the slugged forum",
        repository: repository.slug
      }
    }

    expect(response).to have_http_status(:created)
    expect(user.epics.order(:id).last).to have_attributes(
      title: "Raise the slugged forum",
      repository_id: repository.id
    )
  end

  it "rejects creating an epic on a repository the user cannot access" do
    user.update!(global_role: "user")
    sign_in_as(user)
    private_repository = Factories.repository(user: Factories.user, owner: "other", name: "private")

    expect {
      post "/api/v1/app/epics", params: {
        epic: {
          title: "Borrow the forum",
          repository_id: private_repository.id
        }
      }
    }.not_to change(Epic, :count)

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.epics.access_forbidden"))
  end

  it "returns an actionable error instead of silently creating when create-with-start cannot start" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/epics", params: {
        epic: {
          title: "Raise the forum, now",
          description: "Install tasteful columns immediately.",
          repository_id: repository.id
        },
        start: true
      }
    }.not_to change { user.epics.count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("epic_not_startable")
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.epics.start_children_empty"))
  end

  it "creates without starting when the start param is absent" do
    sign_in_as(user)

    post "/api/v1/app/epics", params: {
      epic: { title: "Idle forum", repository_id: repository.id }
    }

    expect(response).to have_http_status(:created)
    expect(user.epics.order(:id).last).to be_backlog
  end

  it "returns an actionable create-with-start error for product owners" do
    user.update!(role: "product_owner")
    sign_in_as(user)

    post "/api/v1/app/epics", params: {
      epic: { title: "Planned forum", repository_id: repository.id },
      start: true
    }

    expect(response).to have_http_status(:unprocessable_content)
    expect(user.epics).to be_empty
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.epics.product_owner_forbidden"))
  end

  it "returns validation errors without creating an epic" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/epics", params: {
        epic: {
          title: "",
          repository_id: repository.id
        }
      }
    }.not_to change { user.epics.count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
  end

  it "updates an epic" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum")
    other_repo = Factories.repository(user: user, owner: "acme", name: "marble")

    patch "/api/v1/app/epics/#{epic.id}", params: {
      epic: {
        title: "Raise the basilica",
        description: "Install louder columns.",
        repository_id: other_repo.id,
        github_issue_url: "https://github.com/acme/marble/issues/7",
        epic_dependency_policy: "linear"
      }
    }

    expect(response).to have_http_status(:ok)
    expect(epic.reload).to have_attributes(
      title: "Raise the basilica",
      description: "Install louder columns.",
      repository_id: other_repo.id,
      github_issue_url: "https://github.com/acme/marble/issues/7",
      epic_dependency_policy: "linear"
    )
    expect(parse_body).to include("message" => I18n.t("api.epics.updated"), "redirect_to" => epic_path(epic))
  end

  it "rejects invalid Epic dependency policy overrides" do
    sign_in_as(user)

    post "/api/v1/app/epics", params: {
      epic: {
        title: "Bad policy",
        repository_id: repository.id,
        epic_dependency_policy: "mesh"
      }
    }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(repository.epics.where(title: "Bad policy")).not_to exist
  end

  it "rejects the retired inherited Epic dependency policy" do
    sign_in_as(user)

    post "/api/v1/app/epics", params: {
      epic: {
        title: "Inherited policy",
        repository_id: repository.id,
        epic_dependency_policy: "inherit"
      }
    }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(repository.epics.where(title: "Inherited policy")).not_to exist
  end

  it "rejects an unknown Epic dependency policy on create" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/epics", params: {
        epic: {
          title: "Fan-in feature",
          repository_id: repository.id,
          epic_dependency_policy: "nonlinear"
        }
      }
    }.not_to change(Epic, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
  end

  it "rejects an unknown Epic dependency policy on update" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum", epic_dependency_policy: "linear")

    patch "/api/v1/app/epics/#{epic.id}", params: {
      epic: { epic_dependency_policy: "nonlinear" }
    }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(epic.reload.epic_dependency_policy).to eq("linear")
  end

  it "exposes Epics on shared repositories (any membership role)" do
    sign_in_as(user)
    owner = Factories.user(email_address: "owner@example.com")
    shared = Factories.repository(user: owner, owner: "shared", name: "monolith")
    shared.repository_memberships.create!(user: user, role: "read")
    epic = Factories.epic(user: owner, repository: shared, title: "Shared feature")

    get "/api/v1/app/epics/#{epic.id}"
    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("epic", "title")).to eq("Shared feature")
  end

  it "exposes Epics on upstream repositories of a user's fork" do
    sign_in_as(user)
    upstream_user = Factories.user(email_address: "upstream@example.com")
    upstream = Factories.repository(user: upstream_user, owner: "upstream", name: "lib")
    Factories.repository(user: user, owner: "acme", name: "lib-fork", upstream_repository: upstream)
    upstream_epic = Factories.epic(user: upstream_user, repository: upstream, title: "Upstream feature")

    get "/api/v1/app/epics/#{upstream_epic.id}"
    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("epic", "title")).to eq("Upstream feature")
  end

  it "lists Epics from accessible repositories (membership and upstream) in the index" do
    sign_in_as(user)
    my_epic = Factories.epic(user: user, repository: repository, title: "My work")
    upstream_user = Factories.user(email_address: "upstream@example.com")
    upstream = Factories.repository(user: upstream_user, owner: "upstream", name: "lib")
    Factories.repository(user: user, owner: "acme", name: "lib-fork", upstream_repository: upstream)
    upstream_epic = Factories.epic(user: upstream_user, repository: upstream, title: "Upstream work")
    private_user = Factories.user
    Factories.epic(user: private_user, repository: Factories.repository(user: private_user, owner: "private", name: "stuff"), title: "Private")

    get "/api/v1/app/epics"

    expect(response).to have_http_status(:ok)
    titles = parse_body["epics"].map { |e| e["title"] }
    expect(titles).to include("My work", "Upstream work")
    expect(titles).not_to include("Private")
  end

  it "blocks moving an Epic to a repository the user has no membership on" do
    user.update!(global_role: "user")
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Orphan road")
    other_owner = Factories.user(email_address: "other@example.com")
    inaccessible = Factories.repository(user: other_owner, owner: "other", name: "locked")

    patch "/api/v1/app/epics/#{epic.id}", params: {
      epic: { title: "Orphan road", repository_id: inaccessible.id }
    }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(epic.reload.repository_id).to eq(repository.id)
  end

  it "allows moving an Epic to a repository the user has membership on" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Traveling Epic")
    target = Factories.repository(user: user, owner: "acme", name: "destination")

    patch "/api/v1/app/epics/#{epic.id}", params: {
      epic: { title: "Traveling Epic", repository_id: target.id }
    }

    expect(response).to have_http_status(:ok)
    expect(epic.reload.repository_id).to eq(target.id)
  end

  it "blocks moving an Epic to a repository where the user only has read-tier membership" do
    user.update!(global_role: "user")
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Traveling Epic")
    other_owner = Factories.user(email_address: "other@example.com")
    read_only_target = Factories.repository(user: other_owner, owner: "acme", name: "readonly")
    read_only_target.repository_memberships.create!(user: user, role: "read")

    patch "/api/v1/app/epics/#{epic.id}", params: {
      epic: { title: "Traveling Epic", repository_id: read_only_target.id }
    }

    expect(response).to have_http_status(:forbidden)
    expect(epic.reload.repository_id).to eq(repository.id)
  end

  it "forbids read-tier collaborators from every Epic mutation" do
    owner = Factories.user(email_address: "epic-owner@example.com")
    shared_repository = Factories.repository(user: owner, owner: "shared", name: "read-only-epics")
    shared_repository.repository_memberships.create!(user: user, role: "read")
    blocker = Factories.epic(user: owner, repository: shared_repository, title: "Prerequisite", state: "done")
    sign_in_as(user)

    requests = {
      update: ->(epic) { patch "/api/v1/app/epics/#{epic.id}", params: { epic: { title: "Unauthorized rename" } } },
      archive: ->(epic) { patch "/api/v1/app/epics/#{epic.id}/archive" },
      claim: ->(epic) { patch "/api/v1/app/epics/#{epic.id}/claim" },
      unclaim: ->(epic) { patch "/api/v1/app/epics/#{epic.id}/unclaim" },
      reassign: ->(epic) { patch "/api/v1/app/epics/#{epic.id}/reassign", params: { owner_user_id: user.id } },
      start: ->(epic) { post "/api/v1/app/epics/#{epic.id}/start" },
      update_state: ->(epic) { patch "/api/v1/app/epics/#{epic.id}/state", params: { target_state: "in_progress", override: true } },
      add_dependency: ->(epic) { post "/api/v1/app/epics/#{epic.id}/dependencies", params: { depends_on_epic_id: blocker.id } },
      remove_dependency: ->(epic) { delete "/api/v1/app/epics/#{epic.id}/dependencies/#{blocker.id}" }
    }

    requests.each do |action, request|
      epic = Factories.epic(user: owner, repository: shared_repository, title: "Protected #{action}", state: "ready")
      EpicDependency.create!(epic: epic, depends_on_epic: blocker) if action == :remove_dependency
      original_attributes = epic.attributes.slice("title", "state", "archived_at", "owner_user_id")
      original_dependency_ids = epic.dependencies.pluck(:depends_on_epic_id)

      request.call(epic)

      expect(response).to have_http_status(:forbidden), "expected #{action} to be forbidden: #{response.body}"
      expect(parse_body.dig("error", "code")).to eq("forbidden")
      expect(epic.reload.attributes.slice("title", "state", "archived_at", "owner_user_id")).to eq(original_attributes)
      expect(epic.dependencies.reload.pluck(:depends_on_epic_id)).to eq(original_dependency_ids)
    end
  end

  it "allows moving an Epic to a repository where the user has write-tier membership" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Traveling Epic")
    other_owner = Factories.user(email_address: "other@example.com")
    write_target = Factories.repository(user: other_owner, owner: "acme", name: "writable")
    write_target.repository_memberships.create!(user: user, role: "write")

    patch "/api/v1/app/epics/#{epic.id}", params: {
      epic: { title: "Traveling Epic", repository_id: write_target.id }
    }

    expect(response).to have_http_status(:ok)
    expect(epic.reload.repository_id).to eq(write_target.id)
  end

  it "does not expose another user's epic" do
    sign_in_as(user)
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user)
    epic = Factories.epic(user: other_user, repository: other_repo, title: "Private aqueduct")

    get "/api/v1/app/epics/#{epic.id}/edit"
    expect(response).to have_http_status(:not_found)

    get "/api/v1/app/epics/#{epic.id}"
    expect(response).to have_http_status(:not_found)

    patch "/api/v1/app/epics/#{epic.id}", params: { epic: { title: "Rename it", repository_id: repository.id } }
    expect(response).to have_http_status(:not_found)
    expect(epic.reload.title).to eq("Private aqueduct")

    patch "/api/v1/app/epics/#{epic.id}/state", params: { target_state: "ready" }
    expect(response).to have_http_status(:not_found)

    patch "/api/v1/app/epics/#{epic.id}/claim"
    expect(response).to have_http_status(:not_found)

    patch "/api/v1/app/epics/#{epic.id}/unclaim"
    expect(response).to have_http_status(:not_found)

    patch "/api/v1/app/epics/#{epic.id}/reassign", params: { owner_user_id: user.id }
    expect(response).to have_http_status(:not_found)
  end

  it "includes merge_train_branch in the detail payload when an active train has an integration branch" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum")
    train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "main", state: "building",
      integration_branch: "syrus/merge-train-epic-#{epic.id}-1")

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["merge_train_branch"]).to eq(train.integration_branch)
  end

  it "returns merge_train_branch as null when no active merge train exists" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum")

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["merge_train_branch"]).to be_nil
  end

  it "returns merge_train_branch as null when the merge train is terminal" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum")
    MergeTrain.create!(epic: epic, repository: repository, base_branch: "main", state: "succeeded",
      integration_branch: "syrus/merge-train-epic-#{epic.id}-1")

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["merge_train_branch"]).to be_nil
  end

  it "omits stale failed merge-train status when every Epic work job is closed" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum")
    job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 12, pr_number: 412)
    train = MergeTrain.create!(
      epic: epic,
      repository: repository,
      base_branch: "main",
      state: "failed",
      failure_reason: "merge train failed",
      integration_branch: "syrus/merge-train-epic-#{epic.id}-1"
    )
    MergeTrainMember.create!(merge_train: train, job: job, position: 0, state: "failed")
    workflow = Workflow.create!(
      job: job,
      trigger_kind: "merge_train",
      state: "failed",
      artifacts: { "merge_train_id" => train.id },
      failure_reason: "merge train failed"
    )
    Step.create!(workflow: workflow, kind: "merge_train_land", position: 0, state: "failed")
    job.update_columns(state: "closed", closure_reason: "pr_merged", finished_at: Time.current)

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["merge_train_status"]).to be_nil
  end

  it "includes origin_chat in the detail payload when the Epic has a chat proposal with a message" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Chat-originated Epic")
    chat_session = ChatSession.create!(user: user)
    proposal = ChatProposal.create!(
      chat_session: chat_session, slug: "chat-originated-epic", kind: "epic",
      title: "Chat-originated Epic", body: "From chat.", state: "confirmed",
      epic: epic
    )
    message = ChatMessage.create!(chat_session: chat_session, proposal: proposal, role: "assistant", content: { "text" => "Proposal created." })

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["origin_chat"]).to include(
      "chat_session_id" => chat_session.id,
      "message_id" => message.id
    )
  end

  it "returns null for origin_chat when the Epic has no chat proposal" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Direct Epic")

    get "/api/v1/app/epics/#{epic.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["origin_chat"]).to be_nil
  end

  it "resolves an epic by its human-readable slug" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Raise the aqueduct walls")

    get "/api/v1/app/epics/#{epic[:slug]}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("epic", "id")).to eq(epic.id)
  end

  it "resolves an EPIC display ref by number instead of primary key" do
    sign_in_as(user)
    epic_with_matching_id = Factories.epic(user: user, repository: repository, title: "Primary key match")
    target = Factories.epic(user: user, repository: repository, title: "Number match")
    # Epic#number is attr_readonly, so update_columns refuses it. This example
    # needs a display number that collides with another Epic's primary key,
    # which only exists to be resolved the right way round -- so write it
    # straight to the table.
    Epic.where(id: epic_with_matching_id.id)
      .update_all(number: 10_000 + epic_with_matching_id.id, slug: "EPIC-#{10_000 + epic_with_matching_id.id}")
    Epic.where(id: target.id)
      .update_all(number: epic_with_matching_id.id, slug: "EPIC-#{epic_with_matching_id.id}")

    get "/api/v1/app/epics/EPIC-#{epic_with_matching_id.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("epic", "id")).to eq(target.id)
    expect(parse_body.dig("epic", "title")).to eq("Number match")
  end

  it "returns 404 for an unknown epic slug" do
    sign_in_as(user)

    get "/api/v1/app/epics/does-not-exist"

    expect(response).to have_http_status(:not_found)
  end

  describe "max_commits_behind_base" do
    it "includes max_commits_behind_base in the epic list from root jobs only" do
      sign_in_as(user)
      epic = Factories.epic(user: user, repository: repository)
      root_job = Factories.job_record(user: user, repository: repository, epic: epic)
      child_job = Factories.job_record(user: user, repository: repository, epic: epic)
      child_job.update_columns(parent_job_id: root_job.id, commits_behind_base: 99)
      root_job.update_columns(commits_behind_base: 7)

      get "/api/v1/app/epics"

      expect(response).to have_http_status(:ok)
      item = parse_body["epics"].find { |e| e["id"] == epic.id }
      # Only the root job (7) is counted; the child job (99) is excluded
      expect(item["max_commits_behind_base"]).to eq(7)
    end

    it "returns nil max_commits_behind_base when no root jobs have a distance" do
      sign_in_as(user)
      epic = Factories.epic(user: user, repository: repository)
      Factories.job_record(user: user, repository: repository, epic: epic)

      get "/api/v1/app/epics"

      expect(response).to have_http_status(:ok)
      item = parse_body["epics"].find { |e| e["id"] == epic.id }
      expect(item["max_commits_behind_base"]).to be_nil
    end

    it "includes max_commits_behind_base and furthest_behind_job fields in the epic detail" do
      sign_in_as(user)
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      root_a = Factories.job_record(user: user, repository: repository, epic: epic)
      root_b = Factories.job_record(user: user, repository: repository, epic: epic)
      root_a.update_columns(commits_behind_base: 5)
      root_b.update_columns(commits_behind_base: 23)

      get "/api/v1/app/epics/#{epic.id}"

      expect(response).to have_http_status(:ok)
      epic_data = parse_body["epic"]
      expect(epic_data["max_commits_behind_base"]).to eq(23)
      expect(epic_data["furthest_behind_job_id"]).to eq(root_b.id)
      expect(epic_data["furthest_behind_job_path"]).to eq(job_path(root_b))
    end

    it "excludes child jobs from the furthest_behind computation in the epic detail" do
      sign_in_as(user)
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      root_job = Factories.job_record(user: user, repository: repository, epic: epic)
      child_job = Factories.job_record(user: user, repository: repository, epic: epic)
      child_job.update_columns(parent_job_id: root_job.id, commits_behind_base: 50)
      root_job.update_columns(commits_behind_base: 3)

      get "/api/v1/app/epics/#{epic.id}"

      expect(response).to have_http_status(:ok)
      epic_data = parse_body["epic"]
      expect(epic_data["max_commits_behind_base"]).to eq(3)
      expect(epic_data["furthest_behind_job_id"]).to eq(root_job.id)
    end

    it "returns nil furthest_behind fields when no root jobs have a distance" do
      sign_in_as(user)
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      Factories.job_record(user: user, repository: repository, epic: epic)

      get "/api/v1/app/epics/#{epic.id}"

      expect(response).to have_http_status(:ok)
      epic_data = parse_body["epic"]
      expect(epic_data["max_commits_behind_base"]).to be_nil
      expect(epic_data["furthest_behind_job_id"]).to be_nil
      expect(epic_data["furthest_behind_job_path"]).to be_nil
    end
  end


  describe "GET /api/v1/app/epics/graph" do
    let(:epic_a) { Factories.epic(user: user, repository: repository, title: "Alpha") }
    let(:epic_b) { Factories.epic(user: user, repository: repository, title: "Beta") }

    before { sign_in_as(user) }

    it "returns nodes and edges for all accessible epics" do
      epic_a
      epic_b
      EpicDependency.create!(epic: epic_b, depends_on_epic: epic_a)

      get "/api/v1/app/epics/graph"

      expect(response).to have_http_status(:ok)
      body = parse_body
      node_ids = body["nodes"].map { |n| n["id"] }
      expect(node_ids).to include("epic_#{epic_a.id}", "epic_#{epic_b.id}")
      expect(body["edges"]).to contain_exactly(
        { "from_id" => "epic_#{epic_a.id}", "to_id" => "epic_#{epic_b.id}" }
      )
    end

    it "returns one edge for overlapping historical explicit and derived rows" do
      now = Time.current
      EpicDependency.insert_all!([
        { epic_id: epic_b.id, depends_on_epic_id: epic_a.id, derived: false, created_at: now, updated_at: now },
        { epic_id: epic_b.id, depends_on_epic_id: epic_a.id, derived: true, created_at: now, updated_at: now }
      ])

      get "/api/v1/app/epics/graph"

      expect(response).to have_http_status(:ok)
      expect(parse_body["edges"]).to contain_exactly(
        { "from_id" => "epic_#{epic_a.id}", "to_id" => "epic_#{epic_b.id}" }
      )
    end

    it "returns only nodes with no edges when epics have no dependencies" do
      epic_a
      epic_b

      get "/api/v1/app/epics/graph"

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.fetch("nodes").pluck("id")).to contain_exactly("epic_#{epic_a.id}", "epic_#{epic_b.id}")
      expect(body["edges"]).to be_empty
    end

    it "filters by repository_id param" do
      epic_a
      other_repo = Factories.repository(user: user, owner: "acme", name: "other")
      Factories.epic(user: user, repository: other_repo, title: "Other repo epic")

      get "/api/v1/app/epics/graph", params: { repository_id: repository.id }

      expect(response).to have_http_status(:ok)
      node_ids = parse_body["nodes"].map { |n| n["id"] }
      expect(node_ids).to contain_exactly("epic_#{epic_a.id}")
    end

    it "excludes edges that cross out of the filtered set" do
      epic_a
      epic_b
      EpicDependency.create!(epic: epic_b, depends_on_epic: epic_a)
      other_repo = Factories.repository(user: user, owner: "acme", name: "other")
      Factories.epic(user: user, repository: other_repo, title: "Other")

      get "/api/v1/app/epics/graph", params: { repository_id: repository.id }

      body = parse_body
      expect(body["edges"]).to contain_exactly(
        { "from_id" => "epic_#{epic_a.id}", "to_id" => "epic_#{epic_b.id}" }
      )
    end

    it "excludes epics belonging to inaccessible repositories" do
      epic_a
      other_user = Factories.user
      Factories.epic(user: other_user, repository: Factories.repository(user: other_user, owner: "private", name: "repo"), title: "Private")

      get "/api/v1/app/epics/graph"

      node_ids = parse_body["nodes"].map { |n| n["id"] }
      expect(node_ids).to contain_exactly("epic_#{epic_a.id}")
    end

    it "includes derived landing alongside the stored Epic state" do
      Factories.job_record(user: user, repository: repository, epic: epic_a, state: "landing")
      get "/api/v1/app/epics/graph"

      expect(parse_body.fetch("nodes").first).to include(
        "state" => epic_a.state, "work_status" => hash_including("effective_state" => "landing")
      )
    end

    it "returns derivable graph node fields and pagination metadata" do
      epic_a

      get "/api/v1/app/epics/graph"

      node = parse_body["nodes"].first
      expect(node).to include(
        "id" => "epic_#{epic_a.id}",
        "kind" => "epic",
        "state" => epic_a.state,
        "number" => epic_a.number,
        "title" => "Alpha",
        "epic_id" => epic_a.id,
        "is_focal" => false
      )
      expect(node.keys).not_to include("label", "url")
      expect(parse_body["pagination"]).to include("limit" => 200, "offset" => 0, "total_count" => 1, "has_more" => false)
    end

    it "filters graph nodes by smart_folder_id" do
      epic_a
      epic_b
      epic_b.update!(state: "ready")
      folder = SmartFolder.create!(
        user: user,
        subject_type: "epic",
        name: "Backlog epics",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "backlog" } ] }
      )

      get "/api/v1/app/epics/graph", params: { smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      body = parse_body
      node_ids = body["nodes"].map { |n| n["id"] }
      expect(node_ids).to contain_exactly("epic_#{epic_a.id}")
    end

    it "ignores a smart_folder_id belonging to another user" do
      epic_a
      other_user = Factories.user
      folder = SmartFolder.create!(
        user: other_user,
        subject_type: "epic",
        name: "Private folder",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "ready" } ] }
      )

      get "/api/v1/app/epics/graph", params: { smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      node_ids = parse_body["nodes"].map { |n| n["id"] }
      expect(node_ids).to contain_exactly("epic_#{epic_a.id}")
    end

    it "applies a q param as a base64-encoded AST filter tree" do
      epic_a
      epic_b
      epic_b.update!(state: "ready")
      q = Filters::QueryParam.encode({ "and" => [ { "field" => "state", "op" => "is", "value" => "backlog" } ] })

      get "/api/v1/app/epics/graph", params: { q: q }

      node_ids = parse_body["nodes"].map { |n| n["id"] }
      expect(node_ids).to contain_exactly("epic_#{epic_a.id}")
    end

    it "suppresses smart folder filter when q filter is active" do
      epic_a
      epic_b
      epic_b.update!(state: "ready")
      folder = SmartFolder.create!(
        user: user,
        subject_type: "epic",
        name: "Ready only",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "ready" } ] }
      )
      q = Filters::QueryParam.encode({ "and" => [ { "field" => "state", "op" => "is", "value" => "backlog" } ] })

      get "/api/v1/app/epics/graph", params: { smart_folder_id: folder.id, q: q }

      node_ids = parse_body["nodes"].map { |n| n["id"] }
      expect(node_ids).to contain_exactly("epic_#{epic_a.id}")
    end
  end
end
