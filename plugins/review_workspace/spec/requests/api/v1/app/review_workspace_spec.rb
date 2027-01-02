require "rails_helper"

RSpec.describe "API: review workspace", type: :request do
  let_it_be(:instance_admin) { Factories.user }
  let_it_be(:user) { Factories.user(global_role: "user") }
  let_it_be(:repository) { Factories.repository(user:, auto_merge_enabled: true) }

  before { sign_in_as(user) unless RSpec.current_example.metadata[:skip_sign_in] }

  it "reserves review keys only while enabled and allows disabling a preexisting binding" do
    plugin = PluginRecord.find_by!(name: "review_workspace")
    save = lambda do |expected, shortcut|
      patch "/api/v1/app/actions/shortcut", params: { account: user.id, expected:, shortcut: }, as: :json
    end
    original = { character: ">", enabled: true }
    custom = { character: "a", enabled: true }
    plugin.update!(enabled: false)
    save.call(original, custom)
    expect(response).to have_http_status(:ok)

    plugin.update!(enabled: true)
    get "/api/v1/app/me"
    expect(response.parsed_body.dig("current_user", "action_reserved_keys")).to include("a", "f", "d", "j", "k")
    disabled = custom.merge(enabled: false)
    save.call(custom, disabled)
    expect(response).to have_http_status(:ok)
    %w[a F d J k].each do |key|
      save.call(disabled, custom.merge(character: key))
      expect(response).to have_http_status(:bad_request)
    end
    plugin.update!(enabled: false)
    save.call(disabled, custom)
    expect(response).to have_http_status(:ok)
  end

  it "uses the same eligible stack for the list and badge" do
    job = Factories.job_record(user:, repository:, state: "implemented", issue_title: "Review me", finished_at: 1.hour.ago)

    get "/api/v1/app/review_workspace"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("count" => 1)
    expect(response.parsed_body.fetch("jobs")).to contain_exactly(
      include(
        "id" => job.id,
        "revision" => job.entity_revision,
        "slug" => job.slug,
        "title" => "Review me",
        "approval" => {
          "can_approve" => true,
          "path" => "/api/v1/app/jobs/#{job.id}/approve",
          "unavailable_reason" => nil
        }
      )
    )

    get "/api/v1/app/review_workspace/count"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("count" => 1)
  end

  it "rejects a review decision rendered from an older Job revision" do
    job = Factories.job_record(user:, repository:, state: "implemented", issue_title: "Review me")
    rendered_revision = job.entity_revision
    job.update!(pr_checks_state: "failing")

    expect {
      post "/api/v1/app/jobs/#{job.id}/approve", params: { expected_revision: rendered_revision }
    }.not_to change(JobApproval, :count)

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.dig("error", "code")).to eq("approval_revision_mismatch")
  end

  it "fails closed after the plugin is disabled" do
    PluginRecord.find_by!(name: "review_workspace").update!(enabled: false)

    get "/api/v1/app/review_workspace"

    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body.fetch("error").fetch("code")).to eq("plugin_disabled")
  end

  it "limits run invocation tokens to their current Job", :skip_sign_in do
    admin = Factories.user(admin: true)
    scoped_repository = Factories.repository(user: admin, auto_merge_enabled: true)
    current_job = Factories.job_with_run(
      user: admin,
      repository: scoped_repository,
      state: "implemented",
      issue_title: "Current invocation",
      run_attrs: { state: "running" }
    )
    outside_job = Factories.job_record(
      user: admin,
      repository: scoped_repository,
      state: "implemented",
      issue_title: "Outside invocation"
    )
    token = McpInvocationContext.issue_for_app_run(current_job.runs.first, expires_in: 5.minutes)

    get "/api/v1/app/review_workspace", headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("count" => 1)
    expect(response.parsed_body.fetch("jobs").pluck("id")).to eq([ current_job.id ])
    expect(response.body).not_to include(outside_job.issue_title)

    get "/api/v1/app/review_workspace/count", headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("count" => 1)

    get "/api/v1/app/dashboard", params: { subject: "job", section: "chrome" },
      headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("ui_panels").pluck("id")).to include("review_workspace.ready_jobs")
  end

  describe "GET /api/v1/app/review_workspace/:id/summary" do
    it "aggregates change scope from the stored diff review version" do
      job = Factories.job_record(user:, repository:, state: "implemented", issue_title: "Scope me")
      Syrus::Host::DiffReviews.versions.create!(
        job:, version_index: 1, base_sha: "a" * 40, head_sha: "b" * 40, source_key: "k", reason: "source_diff",
        files_snapshot: [ { "path" => "a.rb", "additions" => 3, "deletions" => 1 }, { "path" => "b.rb", "additions" => 2, "deletions" => 0 } ]
      )

      get "/api/v1/app/review_workspace/#{job.id}/summary"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("change_scope")).to eq("files_changed" => 2, "additions" => 5, "deletions" => 1, "truncated" => false)
    end

    it "reports the head of the newest succeeded implementation step" do
      job = Factories.job_with_run(
        user:, repository:, state: "implemented", issue_title: "Head",
        step_attrs: { state: "succeeded" }, run_attrs: { state: "succeeded", head_sha: "c" * 40 }
      )

      get "/api/v1/app/review_workspace/#{job.id}/summary"

      expect(response.parsed_body).to include("current_head_sha" => "c" * 40)
    end

    it "resolves the head across many workflows with a bounded number of queries" do
      job = Factories.job_with_run(
        user:, repository:, state: "implemented", issue_title: "History",
        step_attrs: { state: "succeeded" }, run_attrs: { state: "succeeded", head_sha: "d" * 40 }
      )
      measure = lambda do
        queries = []
        callback = ->(*, payload) { queries << payload[:sql] unless %w[SCHEMA TRANSACTION].include?(payload[:name]) }
        head = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { ReviewWorkspacePlugin::CurrentHead.call(job.reload) }
        expect(head).to eq("d" * 40)
        queries.size
      end
      baseline = measure.call
      5.times do
        workflow = Workflow.create!(job:, user:, trigger_kind: "pr_comment", agent_provider: job.agent_provider, priority: job.priority, state: "succeeded")
        Step.create!(workflow:, kind: "grader", position: 0, state: "succeeded")
      end

      expect(measure.call).to eq(baseline)
    end

    it "returns a null change scope when no diff was stored" do
      job = Factories.job_record(user:, repository:, state: "implemented", issue_title: "No diff")

      get "/api/v1/app/review_workspace/#{job.id}/summary"

      expect(response.parsed_body).to include("change_scope" => nil, "current_head_sha" => nil)
    end
  end
end
