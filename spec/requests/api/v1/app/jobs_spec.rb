require "rails_helper"
require "support/unlanding_feature"
require "support/request_git_remote"
require "tmpdir"

RSpec.describe "App API job detail", :ci_only, type: :request do
  include RequestGitRemote

  let(:user) { Factories.user }
  let(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }
  let(:job) do
    Factories.job(
      repository: repo,
      issue_number: 42,
      issue_title: "Repair aqueduct",
      issue_body: "Water should go uphill, apparently.",
      branch_name: "syrus/issue-42",
      pr_number: 7,
      pr_mergeable: true,
      pr_mergeable_checked_at: Time.current
    )
  end

  before { sign_in_as(user) unless RSpec.current_example.metadata[:skip_sign_in] }

  around do |example|
    old_data_root = ENV["SYRUS_DATA_ROOT"]
    Dir.mktmpdir("syrus-app-api-jobs") do |data_root|
      ENV["SYRUS_DATA_ROOT"] = data_root
      example.run
    end
  ensure
    ENV["SYRUS_DATA_ROOT"] = old_data_root
  end

  def parse_body = JSON.parse(response.body)

  it "omits inaccessible Jobs from both directions of dependency status and unsatisfied links" do
    private_repo = Factories.repository(user: Factories.user, owner: "other", name: "private")
    hidden_target = Factories.job_record(repository: private_repo, issue_number: 1, state: "queued", manual_paused: true)
    hidden_dependent = Factories.job_record(repository: private_repo, issue_number: 2, state: "closed", closure_reason: "external_pr_merged")
    visible_target = Factories.job_record(repository: repo, issue_number: 3, state: "queued")
    visible_dependent = Factories.job_record(repository: repo, issue_number: 4, state: "closed", closure_reason: "external_pr_merged")
    [ hidden_target, visible_target ].each { |target| JobDependency.create!(job: job, depends_on_job: target, source: "manual") }
    [ hidden_dependent, visible_dependent ].each { |child| JobDependency.create!(job: child, depends_on_job: job, source: "manual") }

    get "/api/v1/app/jobs/#{job.id}"

    expect(response).to have_http_status(:ok)
    body = parse_body
    %w[dependencies unsatisfied_dependencies].each do |key|
      expect(body.fetch(key).map { |edge| edge.dig("depends_on_job", "id") }).to eq([ visible_target.id ])
    end
    expect(body.fetch("dependents").map { |edge| edge.fetch("job") }).to contain_exactly(
      include("id" => visible_dependent.id, "work_status" => include("outcome" => "merged"))
    )
  end

  it "shows the latest repair workflow and shared landing work on visible linked Jobs" do
    target = Factories.job_with_run(repository: repo, issue_number: 1, state: "failed", workflow_attrs: { trigger_kind: "ci_failure" })
    dependent = Factories.job_record(repository: repo, issue_number: 2, state: "approved")
    owner = Factories.job_record(repository: repo, issue_number: 3, state: "approved")
    JobDependency.create!(job: job, depends_on_job: target, source: "manual")
    JobDependency.create!(job: dependent, depends_on_job: job, source: "manual")
    train = WorkUnits::Launcher.instantiate(kind: "merge_train", job: owner)
    train.work_unit.work_unit_members.create!(job: dependent, role: "member")

    get "/api/v1/app/jobs/#{job.id}"

    expect(response).to have_http_status(:ok)
    body = parse_body
    %w[dependencies unsatisfied_dependencies].each do |key|
      expect(body.fetch(key).sole.dig("depends_on_job", "work_status", "effective_state")).to eq("repairing")
    end
    expect(body.fetch("dependents").sole.dig("job", "work_status", "effective_state")).to eq("landing")
  end

  it "shares external merge outcomes between compact and detail records" do
    merged = Factories.job_record(repository: repo, state: "closed", closure_reason: "external_pr_merged")
    get "/api/v1/app/jobs/#{merged.id}"
    status = parse_body.fetch("job").fetch("work_status")
    expect(status).to include("state" => "closed", "outcome" => "merged", "effective_state" => "merged")
    get "/api/v1/app/jobs", params: { state: "all" }
    expect(parse_body.fetch("jobs")).to include(include("id" => merged.id, "work_status" => status))
  end

  describe "lock contention on job detail" do
    # SQLite cannot reproduce a MySQL lock wait or deadlock on demand.
    def fail_job_reads(error)
      job
      allow(Job.connection).to receive(:select_all).and_wrap_original do |select, query, *args, **kwargs|
        sql = query.respond_to?(:to_sql) ? query.to_sql : query.to_s
        raise error if sql.match?(/FROM ["`]?jobs["`]?\s/i)

        select.call(query, *args, **kwargs)
      end
    end

    it "answers 503 with a retry hint instead of a 500 on header lock wait" do
      fail_job_reads(ActiveRecord::LockWaitTimeout)

      get "/api/v1/app/jobs/#{job.id}"

      expect(response).to have_http_status(:service_unavailable)
      expect(response.headers["Retry-After"]).to eq("2")
      expect(parse_body.dig("error", "code")).to eq("temporary_lock")
    end

    it "answers 503 on tab lock wait" do
      fail_job_reads(ActiveRecord::Deadlocked)

      get "/api/v1/app/jobs/#{job.id}/tabs/summary"

      expect(response).to have_http_status(:service_unavailable)
    end
  end

  describe "default-branch configuration on job detail" do
    it "does not resolve repository content inline when the snapshot is cold" do
      job.update!(state: "implemented")
      reads = FakeRepositoryContentProvider.calls.dup
      expect {
        get "/api/v1/app/jobs/#{job.id}"
      }.to have_enqueued_job(RefreshRepoDefaultBranchSyrusYmlJob).with(repo.id, user.id)
      expect(response).to have_http_status(:ok)
      expect(FakeRepositoryContentProvider.calls).to eq(reads)
      expect(parse_body.dig("actions", "can_deploy")).to be(false)
    end
  end
  def app_job_chat_feedback_path(job_record) = "/api/v1/app/jobs/#{job_record.id}/chat_feedback"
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

  def serialized_workflows(body)
    return [ body.fetch("workflow") ] if body.key?("workflow")

    workflows = body.fetch("workflows", []) + body.fetch("work_units", []).filter_map { |unit| unit["workflow"] }
    workflows.uniq { |workflow| workflow.fetch("id") }
      .sort_by { |workflow| [ Time.zone.parse(workflow.fetch("created_at")).to_f, workflow.fetch("id") ] }
      .reverse
  end

  def serialized_steps(body)
    serialized_workflows(body).flat_map { |workflow| workflow.fetch("steps") }
  end

  def write_grade_log(run, name, contents)
    path = WorkflowWorkspace.path_for(run.workflow).join(".syrus", "grade-output", "iteration-#{run.iteration}", "#{name}.log")
    FileUtils.mkdir_p(path.dirname)
    path.write(contents)
  end

  def finish_existing_work!(job_record)
    job_record.workflows.update_all(state: "succeeded", finished_at: Time.current)
    units = WorkUnit.joins(:work_unit_members)
      .where(work_unit_members: { job_id: job_record.id })
    WorkUnitLock.where(work_unit_id: units.select(:id)).update_all(released_at: Time.current, active_lock_key: nil)
    units
      .update_all(state: "succeeded", finished_at: Time.current, blocked_reason: nil, blocked_until: nil, blocked_details: {})
  end

  it "returns curated and retained visual evidence and serves images through Job authorization" do
    workflow = job.workflows.first
    run = workflow.runs.first
    evidence = workflow.visual_evidences.create!(
      run: run, step: run.step, sequence: 1, status: "draft", captured_at: Time.zone.parse("2026-11-04 10:00:00"),
      page_identity: { "path" => "/dashboard", "title" => "Dashboard" },
      viewport: { "width" => 390, "height" => 844 }, content_digest: "digest", submission_failed_at: Time.current
    )
    image_data = Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
    evidence.image.attach(io: StringIO.new(image_data), filename: "dashboard.png", content_type: "image/png")

    get "/api/v1/app/jobs/#{job.id}/tabs/review"

    expect(response).to have_http_status(:ok)
    gallery = parse_body.fetch("visual_evidence")
    expect(gallery).to include("captured_count" => 1, "submitted_count" => 0)
    expect(gallery.fetch("screenshots").first).to include(
      "id" => evidence.stable_id, "sequence" => 1, "status" => "draft", "submission_failed" => true,
      "page" => { "path" => "/dashboard", "title" => "Dashboard" }, "viewport" => { "width" => 390, "height" => 844 },
      "image_url" => "/api/v1/app/jobs/#{job.id}/visual_evidence/#{evidence.stable_id}",
      "original_url" => "/api/v1/app/jobs/#{job.id}/visual_evidence/#{evidence.stable_id}",
      "thumbnail_url" => "/api/v1/app/jobs/#{job.id}/visual_evidence/#{evidence.stable_id}/thumbnail"
    )

    get gallery.fetch("screenshots").first.fetch("original_url")
    expect(response).to have_http_status(:ok)
    expect(response.body).to eq(image_data)
    expect(response.headers["Cache-Control"]).to include("private", "max-age=31536000", "immutable")

    get gallery.fetch("screenshots").first.fetch("thumbnail_url")
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("image/png")
    expect(response.body.bytesize).to be < image_data.bytesize * 10

    sign_in_as(Factories.user)
    get gallery.fetch("screenshots").first.fetch("thumbnail_url")
    expect(response).to have_http_status(:not_found)
    expect(response.headers["Cache-Control"]).to eq("no-cache")

    sign_in_as(user)
    get "/api/v1/app/jobs/#{job.id}/visual_evidence/missing/thumbnail"
    expect(response).to have_http_status(:not_found)
  end

  # Regression: evidence whose file is missing from storage (an upload lost in
  # a storage outage) answered with a 500.
  it "answers not found when the evidence image is missing from storage" do
    workflow = job.workflows.first
    run = workflow.runs.first
    evidence = workflow.visual_evidences.create!(
      run: run, step: run.step, sequence: 1, status: "draft", captured_at: Time.current,
      page_identity: {}, viewport: {}, content_digest: "digest"
    )
    evidence.image.attach(io: StringIO.new("png-data"), filename: "evidence.png", content_type: "image/png")
    ActiveStorage::Blob.service.delete(evidence.image.blob.key)

    get "/api/v1/app/jobs/#{job.id}/visual_evidence/#{evidence.stable_id}"
    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "code")).to eq("file_missing")

    get "/api/v1/app/jobs/#{job.id}/visual_evidence/#{evidence.stable_id}/thumbnail"
    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "code")).to eq("file_missing")
  end

  # Regression: a storage stall while a thumbnail was first generated left its
  # variant recorded with no file, and the thumbnail answered file_missing
  # forever while the original image was intact.
  it "regenerates a thumbnail whose recorded variant is missing from storage" do
    workflow = job.workflows.first
    run = workflow.runs.first
    evidence = workflow.visual_evidences.create!(
      run: run, step: run.step, sequence: 1, status: "submitted", captured_at: Time.current,
      page_identity: {}, viewport: {}, content_digest: "digest"
    )
    image_data = Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
    evidence.image.attach(io: StringIO.new(image_data), filename: "evidence.png", content_type: "image/png")
    lost = evidence.image.variant(resize_to_limit: [ 640, 480 ]).processed
    ActiveStorage::Blob.service.delete(lost.key)

    get "/api/v1/app/jobs/#{job.id}/visual_evidence/#{evidence.stable_id}/thumbnail"

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("image/png")
    expect(response.headers["ETag"]).not_to include(lost.key)
  end

  it "answers retryable unavailable JSON when storing a new thumbnail fails" do
    workflow = job.workflows.first
    run = workflow.runs.first
    evidence = workflow.visual_evidences.create!(
      run: run, step: run.step, sequence: 1, status: "submitted", captured_at: Time.current,
      page_identity: {}, viewport: {}, content_digest: "digest"
    )
    image_data = Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
    evidence.image.attach(io: StringIO.new(image_data), filename: "evidence.png", content_type: "image/png")
    allow(ActiveStorage::Blob.service).to receive(:upload).and_raise(Aws::S3::Errors::IncompleteBody.new(nil, "short body"))

    get "/api/v1/app/jobs/#{job.id}/visual_evidence/#{evidence.stable_id}/thumbnail"

    expect(response).to have_http_status(:service_unavailable)
    expect(parse_body.dig("error", "code")).to eq("storage_unavailable")
    expect(ActiveStorage::VariantRecord.where(blob_id: evidence.image.blob.id)).to be_empty
  end

  it "returns retryable unavailable JSON when visual evidence storage is temporarily unreachable" do
    workflow = job.workflows.first
    run = workflow.runs.first
    evidence = workflow.visual_evidences.create!(
      run: run, step: run.step, sequence: 1, status: "draft", captured_at: Time.current,
      page_identity: {}, viewport: {}, content_digest: "digest"
    )
    evidence.image.attach(io: StringIO.new("png-data"), filename: "evidence.png", content_type: "image/png")
    service = evidence.image.blob.service
    allow(service).to receive(:download).and_call_original
    allow(service).to receive(:download).with(evidence.image.blob.key, any_args).and_raise(Errno::ECONNREFUSED)

    get "/api/v1/app/jobs/#{job.id}/visual_evidence/#{evidence.stable_id}"

    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq(StorageConnectivity::RETRY_AFTER_SECONDS.to_s)
    expect(response.headers["Cache-Control"]).not_to include("immutable")
    expect(parse_body.dig("error", "code")).to eq("storage_unavailable")
  end

  it "rejects Job unland preflight and mutation without resolving commits while the flag is off" do
    original = Factories.job_record(
      user: user, repository: repo, state: "closed", closure_reason: "pr_merged", landed_sha: "landed"
    )
    clone_path = RepositoryBareClone.path_for(repo)

    get "/api/v1/app/jobs/#{original.id}/unland"
    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("unland_disabled")

    expect { post "/api/v1/app/jobs/#{original.id}/unland" }.not_to change(Job, :count)
    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("unland_disabled")
    expect(clone_path).not_to exist
  end

  it "preflights and explicitly starts a confirmed Job unland" do
    enable_unlanding!
    original = Factories.job_record(
      user: user, repository: repo, state: "closed", closure_reason: "pr_merged", landed_sha: "landed"
    )
    with_landed_commit(original) do |sha|
      expect {
        get "/api/v1/app/jobs/#{original.id}/unland"
      }.not_to change(Job, :count)
      expect(response).to have_http_status(:ok), response.body
      expect(parse_body).to include("subject" => original.slug, "commits" => [ sha ], "graders" => [ "smoke" ])

      expect {
        post "/api/v1/app/jobs/#{original.id}/unland"
      }.to change { original.rollback_jobs.count }.by(1)
      expect(response).to have_http_status(:created)
      rollback = original.rollback_jobs.sole
      expect(rollback.user).to eq(user)
      expect(parse_body).to include("rollback_job_id" => rollback.id, "rollback_job_path" => job_path(rollback))
    end
  end

  it "localizes Job validation errors in German without changing the machine contract" do
    user.update!(locale: "de")

    patch "/api/v1/app/jobs/#{job.id}/priority", params: { priority: "impossible" }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("invalid_priority")
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.jobs.errors.invalid_priority", locale: :de))
  end

  it "localizes Job validation errors in Latin without changing the machine contract" do
    user.update!(locale: "la")

    patch "/api/v1/app/jobs/#{job.id}/provider_setting",
      params: { job_provider_setting: "impossible" }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("invalid_provider_setting")
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.jobs.errors.invalid_provider_setting", locale: :la))
  end

  it "localizes claim errors in German without changing the machine contract" do
    user.update!(locale: "de")
    job.update!(claimed_by_user: Factories.user, claimed_at: Time.current)

    post "/api/v1/app/jobs/#{job.id}/claim", as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_claims.already_claimed", locale: :de))
  end

  it "localizes claim notices in Latin without changing canonical Job fields" do
    user.update!(locale: "la")

    post "/api/v1/app/jobs/#{job.id}/claim", as: :json

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.job_claims.claimed", locale: :la))
    expect(parse_body.dig("job", "id")).to eq(job.id)
    expect(parse_body.dig("job", "claimed_by_current_user")).to eq(true)
  end

  it "grants a one-shot landing override for the current inherited PR-check blocker" do
    repo.update!(auto_merge_enabled: true, main_branch_health_enabled: true)
    finish_existing_work!(job)
    job.update!(
      state: "approved",
      approved_at: Time.current,
      approved_via: "operator",
      github_mergeable_state: "clean",
      mergeability_checked_at: Time.current,
      mergeability_base_sha: "base-sha",
      pr_checks_checked_at: Time.current,
      pr_checks_state: "failing",
      pr_checks_sha: "head-sha",
      pr_checks_base_sha: "base-sha",
      pr_checks_failing_names: [ "rails-test" ]
    )
    MainBranchHealth::HealthCheck.create!(
      repository: repo, sha: "base-sha", checked_at: Time.current, source: "ci_poll",
      ci_health: "broken", ci_failed_checks: [ { "name" => "rails-test" } ]
    )

    expect {
      post "/api/v1/app/jobs/#{job.id}/override_landing_blocker",
           params: { blocker_key: "pr_checks_failing_inherited", reason: "Reviewed base failure." },
           as: :json
      expect(response).to have_http_status(:ok), response.body
    }.to have_enqueued_job(LandingQueueProcessorJob)

    expect(job.reload.landing_blocker_override_key).to eq("pr_checks_failing_inherited")
    # Bound to the checks the operator reviewed, not every inherited failure.
    expect(job.landing_blocker_override_params).to eq("slug" => job.slug, "checks" => "rails-test")
    expect(job.landing_blocker_override_reason).to eq("Reviewed base failure.")
    expect(job.landing_blocker_override_requested_by_user_id).to eq(user.id)
    expect(parse_body.dig("actions", "can_override_inherited_pr_checks")).to eq(false)
  end

  it "lists jobs without sorting wide Step rows across an id list" do
    user.update!(api_token: "syrus_cli_token", global_role: "user")
    # Several Jobs each with a Workflow, so the compact-list preload batches
    # their workflow ids into an IN list. One id emits `workflow_id = ?`,
    # which the (workflow_id, position) index serves and which hides this.
    listed_ids = [ 101, 102, 103 ].map do |issue_number|
      listed = Factories.job(repository: repo, issue_number: issue_number)
      workflow = Workflow.create!(job: listed, user: user, trigger_kind: "initial", state: "succeeded",
        finished_at: Time.current)
      Step.create!(workflow: workflow, kind: "grader", position: 1, state: "succeeded",
        finished_at: Time.current, details: { "output" => "x" * 2_048 })
      # The list drops Jobs with active runtime work, which would leave one
      # workflow id and hide the regression behind `workflow_id = ?`.
      finish_existing_work!(listed)
      listed.id
    end

    offenders = wide_row_sort_statements do
      get "/api/v1/app/jobs", params: { repo: "acme/widgets", state: "all", limit: 10 },
        headers: { "Authorization" => "Bearer syrus_cli_token" }
    end

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("jobs").pluck("id")).to include(*listed_ids)
    expect(offenders).to be_empty
  end

  # Regression: the job detail payload loaded every visible Step by id with
  # ORDER BY workflow_id, position -- an id list no index can sort -- and
  # grader output in `details` exhausted MySQL's sort buffer.
  it "shows a job without sorting wide Step rows across an id list" do
    2.times do
      workflow = Workflow.create!(job: job, user: user, trigger_kind: "retry", state: "succeeded",
        finished_at: Time.current)
      Step.create!(workflow: workflow, kind: "grader", position: 1, state: "succeeded",
        finished_at: Time.current, details: { "name" => "rspec", "output" => "x" * 2_048 })
    end

    offenders = wide_row_sort_statements { get "/api/v1/app/jobs/#{job.id}", as: :json }

    expect(response).to have_http_status(:ok)
    # Steps (grader output) and runs (agent diffs) are the rows that blew the
    # buffer; the single-Job workflow scan reads in primary-key order.
    expect(offenders.grep(/[`"]?(steps|runs)[`"]?\.\*/i)).to be_empty
  end

  it "lists jobs for bearer-token CLI clients without admin access" do
    user.update!(api_token: "syrus_cli_token", global_role: "user")
    epic = Factories.epic(user: user, repository: repo, title: "Raise the aqueduct")
    job
    job.update!(epic: epic)
    finish_existing_work!(job)
    Factories.job(repository: Factories.repository(user: Factories.user, owner: "other", name: "repo"), issue_title: "Private")

    get "/api/v1/app/jobs", params: { repo: "acme/widgets", state: "all", limit: 5 },
      headers: { "Authorization" => "Bearer syrus_cli_token" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["jobs"]).to contain_exactly(include(
      "id" => job.id,
      "epic_id" => epic.id,
      "epic_title" => "Raise the aqueduct",
      "title" => "Repair aqueduct",
      "issue_title" => "Repair aqueduct",
      "repository_id" => repo.id,
      "repository_slug" => "acme/widgets",
      "branch_name" => "syrus/issue-42",
      "pr_number" => 7
    ))
    expect(body.to_s).not_to include("Private")
  end

  it "treats state=open as active work for CLI clients" do
    queued = Factories.job_record(repository: repo, issue_number: 101, issue_title: "Queued work", state: "queued")
    running = Factories.job_record(repository: repo, issue_number: 102, issue_title: "Running work", state: "running")
    implemented = Factories.job_record(repository: repo, issue_number: 103, issue_title: "Implemented work", state: "implemented")
    no_change_needed = Factories.job_record(repository: repo, issue_number: 104, issue_title: "No change needed", state: "no_change_needed")
    closed = Factories.job_record(repository: repo, issue_number: 105, issue_title: "Closed work", state: "closed")

    get "/api/v1/app/jobs", params: { repo: "acme/widgets", state: "open", limit: 10 }

    expect(response).to have_http_status(:ok)
    job_ids = parse_body.fetch("jobs").map { |item| item.fetch("id") }
    expect(job_ids).to include(queued.id, running.id, implemented.id)
    expect(job_ids).not_to include(no_change_needed.id, closed.id)
  end

  it "keeps state=closed scoped to closed jobs" do
    Factories.job_record(repository: repo, issue_number: 101, issue_title: "Queued work", state: "queued")
    closed = Factories.job_record(repository: repo, issue_number: 102, issue_title: "Closed work", state: "closed")

    get "/api/v1/app/jobs", params: { repo: "acme/widgets", state: "closed", limit: 10 }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("jobs")).to contain_exactly(include(
      "id" => closed.id,
      "state" => "closed",
      "title" => "Closed work"
    ))
  end

  it "scopes invocation-context CLI clients to the current run's job", :skip_sign_in do
    current_job = Factories.job_with_run(
      repository: repo,
      issue_number: 101,
      issue_title: "Current scoped work",
      run_attrs: { state: "running" }
    )
    other_job = Factories.job_record(
      repository: repo,
      issue_number: 102,
      issue_title: "Same repository but outside the run",
      state: "queued"
    )
    token = McpInvocationContext.issue_for_app_run(current_job.runs.first, expires_in: 5.minutes)

    get "/api/v1/app/jobs", params: { state: "all", limit: 10 },
      headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["jobs"]).to contain_exactly(include(
      "id" => current_job.id,
      "title" => "Current scoped work"
    ))
    expect(body.to_s).not_to include("Same repository but outside the run")

    get "/api/v1/app/jobs/#{other_job.id}", headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:not_found)
  end

  it "does not let a chat invocation token read jobs", :skip_sign_in do
    Factories.job_record(
      repository: repo,
      issue_number: 103,
      issue_title: "Outside the chat",
      state: "queued"
    )
    chat = ChatSession.create!(user: user, repository: repo)
    token = McpInvocationContext.issue_for_app_chat(chat, expires_in: 5.minutes)

    get "/api/v1/app/jobs", params: { state: "all", limit: 10 },
      headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("jobs")).to be_empty
  end

  def capture_cli_audit
    Feature.find_or_initialize_by(slug: "operational_log_indexing").update!(category: "Labs", name: "Operational log indexing", enabled: true)
    Factories.repository(user: user, owner: "tkadauke", name: "syrus")
    events = -> { Observability::EventSink.recent(kind: :operational, limit: Observability::EventSink::MEMORY_LIMIT) }
    before = events.call
    yield
    (events.call - before).find { |event| event["source"] == "internal_cli" }
  end

  it "audits allowed read-only internal CLI invocations without storing invocation secrets", :skip_sign_in do
    current_job = Factories.job_with_run(
      repository: repo,
      issue_number: 103,
      issue_title: "Current scoped work",
      run_attrs: { state: "running" }
    )
    run = current_job.runs.first
    token = McpInvocationContext.issue_for_app_run(run, expires_in: 5.minutes)
    event = capture_cli_audit do
      get "/api/v1/app/jobs", params: { state: "all", limit: 10 },
        headers: {
          "Authorization" => "Bearer #{token}",
          AppApi::InternalCliInvocation::HEADER => "get.jobs?SYRUS_CLI_INVOCATION_CONTEXT=#{token}"
        }
    end

    expect(response).to have_http_status(:ok)
    expect(event.to_json).not_to include(token)
    expect(event).to include(
      "job_id" => current_job.id, "workflow_id" => run.workflow_id, "run_id" => run.id,
      "message" => include("SYRUS_CLI_INVOCATION_CONTEXT=[REDACTED]", "allowed"),
      "context" => include(
        "method" => "GET", "path" => "/api/v1/app/jobs", "outcome" => "allowed",
        "command_namespace" => "get.jobs?SYRUS_CLI_INVOCATION_CONTEXT=[REDACTED]",
        "user_id" => user.id.to_s, "repository_id" => repo.id.to_s
      )
    )
  end

  it "denies mutating internal CLI invocations before approval side effects", :skip_sign_in do
    current_job = Factories.job_with_run(
      repository: repo,
      issue_number: 104,
      issue_title: "Current scoped work",
      run_attrs: { state: "running" }
    )
    token = McpInvocationContext.issue_for_app_run(current_job.runs.first, expires_in: 5.minutes)
    event = capture_cli_audit do
      expect {
        post "/api/v1/app/jobs/#{current_job.id}/approve",
          headers: {
            "Authorization" => "Bearer #{token}",
            AppApi::InternalCliInvocation::HEADER => "post.jobs.approve credential_lease_id=lease-secret"
          }
      }.not_to change { JobApproval.count }
    end

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(event.to_json).not_to include(token, "lease-secret")
    expect(event).to include(
      "job_id" => current_job.id,
      "message" => include("credential_lease_id=[REDACTED]", "denied"),
      "context" => include(
        "method" => "POST", "path" => "/api/v1/app/jobs/#{current_job.id}/approve",
        "status" => "403", "outcome" => "denied",
        "command_namespace" => "post.jobs.approve credential_lease_id=[REDACTED]"
      )
    )
  end

  it "includes epic_title for jobs with an epic and nil for epicless jobs" do
    user.update!(api_token: "syrus_cli_token")
    epic = Factories.epic(user: user, repository: repo, title: "Fix the pipes")
    with_epic = Factories.job_record(repository: repo, issue_number: 101, issue_title: "Epic job", state: "implemented")
    with_epic.update!(epic: epic)
    without_epic = Factories.job_record(repository: repo, issue_number: 102, issue_title: "Plain job", state: "implemented")

    get "/api/v1/app/jobs", params: { repo: "acme/widgets", state: "implemented", limit: 10 },
      headers: { "Authorization" => "Bearer syrus_cli_token" }

    expect(response).to have_http_status(:ok)
    jobs_payload = parse_body["jobs"]
    expect(jobs_payload.find { |j| j["id"] == with_epic.id }).to include("epic_title" => "Fix the pipes")
    expect(jobs_payload.find { |j| j["id"] == without_epic.id }).to include("epic_title" => nil)
  end

  it "includes latest_deployment_stage for compact jobs when stages are configured" do
    user.update!(api_token: "syrus_cli_token")
    RepoDeploymentStagesReader.clear_cache!(repo)
    stub_repository_content(repo, files: { ".syrus.yml" => <<~YAML })
      deployment_stages:
        - { name: staging, label: On Staging, tag: staging }
        - { name: production, label: In Production, tag: production }
    YAML
    landed = Factories.job_record(repository: repo, issue_number: 101, issue_title: "Deploy me", state: "implemented", landed_sha: "abc123")
    landed.deployment_stage_statuses.create!(stage_name: "staging", reached_at: Time.zone.parse("2026-07-30T12:00:00Z"))

    get "/api/v1/app/jobs", params: { repo: "acme/widgets", state: "implemented", limit: 10 },
      headers: { "Authorization" => "Bearer syrus_cli_token" }

    expect(response).to have_http_status(:ok)
    payload = parse_body.fetch("jobs").find { |item| item.fetch("id") == landed.id }
    expect(payload.fetch("latest_deployment_stage")).to eq(
      "name" => "staging",
      "label" => "On Staging",
      "scope" => "repository",
      "reached_at" => "2026-07-30T12:00:00Z"
    )
  ensure
    RepoDeploymentStagesReader.clear_cache!(repo)
  end

  it "updates the job provider setting and job-level model override without rewriting existing workflow pins" do
    user.update!(codex_auth_mode: "api_key", codex_api_key: "sk-test")
    old_workflow = job.latest_workflow
    old_workflow.update!(agent_provider: "claude")

    patch "/api/v1/app/jobs/#{job.id}/provider_setting",
      params: { job_provider_setting: "codex", model: "gpt-5.2-codex", effort_level: "high" },
      as: :json

    expect(response).to have_http_status(:ok)
    expect(job.reload.job_provider_setting).to eq("codex")
    expect(job.agent_provider).to eq("codex")
    expect(job.model).to eq("gpt-5.2-codex")
    expect(job.effort_level).to eq("high")
    expect(old_workflow.reload.agent_provider).to eq("claude")
    expect(parse_body.dig("job", "agent_provider")).to eq("codex")
    expect(parse_body.dig("job", "job_provider_setting")).to eq("codex")
    expect(parse_body.dig("job", "model")).to eq("gpt-5.2-codex")
    expect(parse_body.dig("job", "effort_level")).to eq("high")
    expect(parse_body).to include("v" => ApiVersion::CURRENT, "job" => include("id" => job.id), "actions" => be_a(Hash))
    expect(parse_body).not_to include("workflows", "work_units", "dependencies", "feedback_history")
  end

  it "repins and wakes unstarted workflows paused on the previous provider" do
    user.update!(codex_auth_mode: "api_key", codex_api_key: "sk-test")
    paused_job = Factories.job_record(
      user: user,
      repository: repo,
      state: "queued",
      agent_provider: "claude",
      job_provider_setting: "default"
    )
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: paused_job, agent_provider: "claude")
    workflow.work_unit.block!(
      reason: WorkUnits::Gates::ProviderAvailability::REASON,
      blocked_until: 10.minutes.from_now,
      details: { "provider" => "claude" }
    )
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    expect(WorkflowPhaseAdmissionJob.enqueue_once(workflow.id)).to be(true)
    expect(WorkflowPhaseAdmissionJob.enqueue_once(workflow.id)).to be(false)
    clear_enqueued_jobs

    expect {
      patch "/api/v1/app/jobs/#{paused_job.id}/provider_setting",
        params: { job_provider_setting: "codex" },
        as: :json
    }.to have_enqueued_job(WorkflowPhaseAdmissionJob).with(workflow.id)

    expect(response).to have_http_status(:ok)
    expect(paused_job.reload.job_provider_setting).to eq("codex")
    expect(workflow.reload.agent_provider).to eq("codex")
    expect(workflow.steps.joins(:runs)).to be_empty
  end

  it "rejects unconfigured explicit job provider settings" do
    patch "/api/v1/app/jobs/#{job.id}/provider_setting",
      params: { job_provider_setting: "codex" },
      as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(job.reload.job_provider_setting).to eq("default")
  end

  it "hides jobs with active workflows from the app job list" do
    user.update!(api_token: "syrus_cli_token")
    idle = Factories.job_record(repository: repo, issue_number: 101, issue_title: "Ready", state: "implemented")
    active = Factories.job_record(repository: repo, issue_number: 102, issue_title: "Still running", state: "implemented")
    finished = Factories.job_record(repository: repo, issue_number: 103, issue_title: "Finished", state: "implemented")

    attach_work_unit(Workflow.create!(job: active, trigger_kind: "manual", state: "running"))
    Workflow.create!(job: finished, trigger_kind: "manual", state: "succeeded")

    get "/api/v1/app/jobs", params: { repo: "acme/widgets", state: "implemented", limit: 10 },
      headers: { "Authorization" => "Bearer syrus_cli_token" }

    expect(response).to have_http_status(:ok)
    ids = parse_body.fetch("jobs").map { |payload| payload.fetch("id") }
    expect(ids).to contain_exactly(idle.id, finished.id)
  end

  it "can include jobs with active workflows for compact operator clients" do
    user.update!(api_token: "syrus_cli_token")
    idle = Factories.job_record(repository: repo, issue_number: 101, issue_title: "Ready", state: "implemented")
    active = Factories.job_record(repository: repo, issue_number: 102, issue_title: "Still running", state: "running")

    attach_work_unit(Workflow.create!(job: active, trigger_kind: "manual", state: "running"))

    get "/api/v1/app/jobs", params: { state: "all", include_active_work: "true", limit: 10 },
      headers: { "Authorization" => "Bearer syrus_cli_token" }

    expect(response).to have_http_status(:ok)
    ids = parse_body.fetch("jobs").map { |payload| payload.fetch("id") }
    expect(ids).to contain_exactly(idle.id, active.id)
  end

  it "returns a slim picker projection and only counts when requested" do
    picker_job = Factories.job_record(repository: repo, issue_number: 104, issue_title: "Pick me", state: "implemented")

    get "/api/v1/app/jobs", params: { fields: "picker", include_active_work: "true", limit: 10 }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body).not_to have_key("count")
    expect(body.fetch("jobs").find { |item| item["id"] == picker_job.id }).to eq(
      "id" => picker_job.id,
      "slug" => picker_job.slug,
      "title" => "Pick me",
      "issue_title" => "Pick me",
      "state" => "implemented",
      "repository_slug" => repo.slug,
      "pr_url" => nil
    )

    get "/api/v1/app/jobs", params: { fields: "picker", include_count: "true", include_active_work: "true", limit: 10 }
    expect(parse_body.fetch("count")).to be >= 1
  end

  it "filters compact job results to jobs with pull requests before applying the limit" do
    user.update!(api_token: "syrus_cli_token")
    without_pr = Factories.job_record(repository: repo, issue_number: 101, issue_title: "Newest without PR", state: "implemented")
    external_pr = Factories.job_record(repository: repo, issue_number: 103, issue_title: "Newer external PR", state: "implemented")
    with_pr = Factories.job_record(repository: repo, issue_number: 102, issue_title: "Older with PR", state: "implemented")
    external_pr.update!(external_pr_number: 11, updated_at: 1.hour.ago)
    with_pr.update!(pr_number: 12, updated_at: 1.day.ago)
    without_pr.update!(updated_at: Time.current)

    get "/api/v1/app/jobs", params: { with_pr: "true", include_active_work: "true", limit: 1 },
      headers: { "Authorization" => "Bearer syrus_cli_token" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("jobs").map { |payload| payload.fetch("id") }).to eq([ with_pr.id ])
  end

  it "returns the latest run transcript without marking an open job complete" do
    user.update!(api_token: "syrus_cli_token")
    run = job.initial_run
    run.start!
    run.succeed!
    run.save!
    run.job_logs.create!(sequence: 0, kind: "stdout", chunk: "digging trench")
    run.job_logs.create!(sequence: 1, kind: "stdout", chunk: "water flows")

    get "/api/v1/app/jobs/#{job.id}/transcript", headers: { "Authorization" => "Bearer syrus_cli_token" }

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "job_id" => job.id,
      "run_id" => run.id,
      "state" => "succeeded",
      "complete" => false,
      "lines" => [ "digging trench", "water flows" ]
    )
  end

  it "marks the latest run transcript complete when the job is closed" do
    user.update!(api_token: "syrus_cli_token")
    run = job.initial_run
    run.start!
    run.succeed!
    run.save!
    job.update!(state: "closed")

    get "/api/v1/app/jobs/#{job.id}/transcript", headers: { "Authorization" => "Bearer syrus_cli_token" }

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "job_id" => job.id,
      "run_id" => run.id,
      "state" => "succeeded",
      "complete" => true
    )
  end

  it "caps the legacy transcript at the newest 200 lines" do
    user.update!(api_token: "syrus_cli_token")
    run = job.initial_run
    run.job_logs.delete_all
    205.times { |sequence| run.job_logs.create!(sequence: sequence, kind: "stdout", chunk: "line #{sequence}") }

    get "/api/v1/app/jobs/#{job.id}/transcript", headers: { "Authorization" => "Bearer syrus_cli_token" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("lines")).to eq((5..204).map { |sequence| "line #{sequence}" })
    expect(parse_body.fetch("lines_truncated")).to be(true)
  end

  it "supports a bounded head of the legacy transcript" do
    user.update!(api_token: "syrus_cli_token")
    run = job.initial_run
    run.job_logs.delete_all
    4.times { |sequence| run.job_logs.create!(sequence: sequence, kind: "stdout", chunk: "line #{sequence}") }

    get "/api/v1/app/jobs/#{job.id}/transcript", params: { tail: false, limit: 2 }, headers: { "Authorization" => "Bearer syrus_cli_token" }

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("lines" => [ "line 0", "line 1" ], "lines_truncated" => true)
  end

  it "preserves the earliest complete lines when byte-capping a legacy transcript head" do
    user.update!(api_token: "syrus_cli_token")
    run = job.initial_run
    run.job_logs.delete_all
    run.job_logs.create!(sequence: 0, kind: "stdout", chunk: "a" * 600.kilobytes)
    run.job_logs.create!(sequence: 1, kind: "stdout", chunk: "b" * 600.kilobytes)

    get "/api/v1/app/jobs/#{job.id}/transcript", params: { tail: false }, headers: { "Authorization" => "Bearer syrus_cli_token" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("lines")).to eq([ "a" * 600.kilobytes ])
    expect(parse_body.fetch("lines_truncated")).to be(true)
  end

  it "creates a chat feedback workflow for an implemented job" do
    finish_existing_work!(job)
    job.update!(state: "implemented")

    expect {
      post app_job_chat_feedback_path(job), params: { body: "Please tighten the copy." }, as: :json
    }.to change { job.reload.workflows.where(trigger_kind: "chat_feedback").count }.by(1)
      .and have_enqueued_job(RunJob)

    workflow = job.workflows.where(trigger_kind: "chat_feedback").last
    expect(response).to have_http_status(:created)
    expect(workflow.artifact("chat_feedback")).to eq("Please tighten the copy.")
    expect(parse_body).to include(
      "job" => include("id" => job.id, "state" => "implemented"),
      "workflow" => include("id" => workflow.id, "trigger_kind" => "chat_feedback")
    )
  end

  it "creates a chat feedback workflow for a failed job" do
    finish_existing_work!(job)
    job.update!(state: "failed")

    expect {
      post app_job_chat_feedback_path(job), params: { body: "Recover from the failing run." }, as: :json
    }.to change { job.reload.workflows.where(trigger_kind: "chat_feedback").count }.by(1)
      .and have_enqueued_job(RunJob)

    workflow = job.workflows.where(trigger_kind: "chat_feedback").last
    expect(response).to have_http_status(:created)
    expect(workflow.artifact("chat_feedback")).to eq("Recover from the failing run.")
  end

  it "rejects blank chat feedback bodies" do
    job.update!(state: "implemented")

    expect {
      post app_job_chat_feedback_path(job), params: { body: " " }, as: :json
    }.not_to change { job.reload.workflows.where(trigger_kind: "chat_feedback").count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
  end

  it "rejects chat feedback for jobs in the wrong state" do
    job.update!(state: "queued")

    expect {
      post app_job_chat_feedback_path(job), params: { body: "Please adjust this." }, as: :json
    }.not_to change { job.reload.workflows.where(trigger_kind: "chat_feedback").count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
  end

  it "requires authentication for chat feedback", :skip_sign_in do
    post app_job_chat_feedback_path(job), params: { body: "Please adjust this." }, as: :json

    expect(response).to have_http_status(:unauthorized)
  end

  it "does not expose another user's job for chat feedback" do
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
    other_job = Factories.job_with_run(repository: other_repo, issue_number: 99)
    other_job.update!(state: "implemented")

    post app_job_chat_feedback_path(other_job), params: { body: "Please adjust this." }, as: :json

    expect(response).to have_http_status(:not_found)
    expect(other_job.reload.workflows.where(trigger_kind: "chat_feedback")).to be_empty
  end

  it "returns a structured job detail payload for React rendering" do
    user.update!(global_role: "user")
    owner = Factories.user(email_address: "owner@example.com")
    job.update!(owner_user: owner)
    epic = Factories.epic(user: user, repository: repo, title: "Raise the aqueduct", state: "in_progress")
    job.update!(epic: epic)
    tag = Factories.tag(user: user, name: "priority:forum")
    job.job_tags.create!(tag: tag)
    target = Factories.job(repository: repo, issue_number: 41, issue_title: "Build hill")
    dependency = job.dependencies.create!(depends_on_job: target, source: "manual", created_by_user: user)
    attachment = job.job_attachments.build(user: user, kind: "file", title: "Roman hydraulics")
    attachment.file.attach(io: StringIO.new("hydraulics"), filename: "hydraulics.txt", content_type: "text/plain")
    attachment.save!
    run = job.initial_run
    run.start!
    run.save!
    run.job_logs.create!(sequence: 0, kind: "stdout", chunk: "digging trench")
    run.job_logs.create!(sequence: 1, kind: "rate_limited", chunk: "[rate-limited] core quota exhausted")
    run.run_health_snapshots.create!(run_state: "running", health_status: "stale", log_count: 0, created_at: 1.minute.ago, updated_at: 1.minute.ago)
    run.run_health_snapshots.create!(run_state: "running", health_status: "healthy", log_count: 1)
    run.create_run_diagnostic!(error_class: "Timeout::Error", error_message: "too much marble")
    ProviderSession.create!(resumable: run, provider: "codex", session_id: "session-1", transcript_jsonl: "first\nsecond\n")
    run.command_spans.create!(
      job: job,
      workflow: run.workflow,
      step: run.step,
      sequence: 1,
      name: "bundle check",
      command_excerpt: "bundle check",
      started_at: 2.minutes.ago,
      finished_at: 1.minute.ago,
      duration_ms: 60_000,
      exit_status: 0,
      outcome: "succeeded",
      hostname: "worker-a"
    )
    run.create_run_failure_classification!(
      classification: "timeout",
      confidence: 0.8,
      retryable: true,
      reason: "The run failed because an operation timed out.",
      diagnostic_summary: "Timeout::Error: too much marble",
      classifier_inputs: { "error_class" => "Timeout::Error" },
      classified_at: Time.current
    )

    sql = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      sql << payload[:sql].to_s if payload[:sql].to_s.match?(/provider_sessions/i)
    end
    get "/api/v1/app/jobs/#{job.id}"
    ActiveSupport::Notifications.unsubscribe(subscriber)

    expect(response).to have_http_status(:ok)
    expect(sql).not_to include(match(/SELECT\s+["`]provider_sessions["`]\.\*/i))
    expect(sql).not_to include(match(/transcript_jsonl/i))
    body = parse_body
    get "/api/v1/app/jobs/#{job.id}/tabs/summary"
    body.merge!(parse_body)
    expect(body.dig("job", "id")).to eq(job.id)
    expect(body.dig("job", "slug")).to eq(job.slug)
    expect(body.dig("job", "issue_title")).to eq("Repair aqueduct")
    expect(body.dig("job", "total_cost_usd")).to be_nil
    expect(body["job"]).to include(
      "owner_user_id" => owner.id,
      "owner_user" => include("id" => owner.id, "email_address" => "owner@example.com")
    )
    expect(body.dig("job", "pr_url")).to eq("https://github.com/acme/widgets/pull/7")
    expect(body.dig("job", "issue_url")).to eq("https://github.com/acme/widgets/issues/#{job.issue_number}")
    expect(body.dig("job", "retry_state")).to include(
      "classification" => nil,
      "classification_label" => "Unclassified",
      "state_label" => "No failure",
      "auto_retry_exhausted" => false
    )
    expect(body.dig("repository", "slug")).to eq("acme/widgets")
    expect(body["epic"]).to include(
      "id" => epic.id,
      "number" => epic.number,
      "display_number" => epic.slug,
      "title" => "Raise the aqueduct",
      "state" => "in_progress",
      "epic_path" => "/epics/#{epic.id}"
    )
    expect(body["pinned"]).to eq(false)
    expect(body["tags"]).to contain_exactly(include("id" => tag.id, "name" => "priority:forum"))
    expect(body["dependencies"]).to contain_exactly(include(
      "id" => dependency.id,
      "manual" => true,
      "depends_on_job" => include("id" => target.id, "repository_slug" => "acme/widgets")
    ))
    expect(body["attachments"]).to contain_exactly(include(
      "id" => attachment.id,
      "title" => "Roman hydraulics",
      "filename" => "hydraulics.txt",
      "app_delete_path" => "/api/v1/app/jobs/#{job.id}/attachments/#{attachment.id}"
    ))
    expect(body.dig("actions", "can_poll_feedback")).to eq(false)
    expect(body.dig("actions", "can_check_mergeability")).to eq(false)
    expect(body.dig("actions", "can_claim")).to eq(true)
    expect(body.dig("actions", "can_unclaim")).to eq(false)
    expect(body.dig("actions", "can_view_timeline")).to eq(false)
    expect(body.dig("actions", "can_manage_tags")).to eq(false)
    expect(body.dig("paths", "app_poll_feedback_path")).to eq("/api/v1/app/jobs/#{job.id}/poll_feedback")
    expect(body.dig("paths", "app_claim_path")).to eq("/api/v1/app/jobs/#{job.id}/claim")
    expect(body.dig("paths", "app_source_path")).to eq("/api/v1/app/jobs/#{job.id}/source")
    expect(body.dig("paths", "app_timeline_path")).to eq("/api/v1/app/jobs/#{job.id}/timeline")
    expect(body["workflows"]).to eq([])

    get "/api/v1/app/workflows/#{run.workflow.id}/detail"
    expect(response).to have_http_status(:ok)
    body = parse_body

    workflow = serialized_workflows(body).first
    expect(workflow).to include("trigger_kind" => "initial")
    expect(workflow).not_to have_key("app_retry_step_path")
    first_step = workflow["steps"].first
    expect(first_step["display_name"]).to be_present
    expect(first_step["display_status"]).to eq("running")
    future_step = workflow["steps"].find { |step| step["runs"].empty? && step["state"] == "queued" }
    expect(future_step).to include("display_status" => nil)
    first_run = workflow["steps"].flat_map { |step| step["runs"] }.find { |payload| payload["id"] == run.id }
    expect(first_run).to include(
      "state" => "running",
      "job_log_count" => 2,
      "rate_limited" => true,
      "can_stop" => true,
      "can_diagnose" => true
    )
    expect(first_run).not_to include("app_artifacts_path", "app_stop_path")
    expect(first_run["agent_session"]).to include(
      "session_id" => "session-1",
      "provider" => "codex",
      "transcript_pruned" => false,
      "transcript_bytes" => nil,
      "transcript_lines" => nil
    )
    expect(first_run["health_snapshots"]).to contain_exactly(include("health_status" => "healthy", "run_state" => "running"))
    expect(first_run["failure_classification"]).to include(
      "classification" => "timeout",
      "retryable" => true,
      "reason" => "The run failed because an operation timed out."
    )
    expect(first_run["failure_classification"]).not_to have_key("classifier_inputs")
    expect(first_run["run_diagnostic"]).to include("present" => true)
    expect(first_run["run_diagnostic"]).not_to have_key("error_message")
    expect(first_run["command_spans"]).to contain_exactly(include(
      "name" => "bundle check",
      "command_excerpt" => "bundle check",
      "outcome" => "succeeded",
      "hostname" => "worker-a"
    ))
    expect(first_run).not_to have_key("worker_health_correlation")
  end

  it "keeps the workflows payload bounded for jobs with long workflow and command histories" do
    stub_const("App::JobDetailPayload::WorkflowSerializers::MAX_COMMAND_SPANS_PER_RUN", 3)
    detail_job = Factories.job_record(user: user, repository: repo, issue_number: 188, issue_title: "Span-heavy history")
    old_run_ids = []

    add_history = lambda do |index|
      workflow = Workflow.create!(job: detail_job, trigger_kind: "pr_comment", state: "succeeded", created_at: (30 - index).minutes.ago)
      step = Step.create!(workflow: workflow, kind: "respond", position: 1, state: "succeeded")
      run = Factories.run(job: detail_job, step: step, trigger_kind: "pr_comment", agent_provider: "codex", state: "succeeded", created_at: (30 - index).minutes.ago)
      old_run_ids << run.id
      run.command_spans.create!(
        job: detail_job,
        workflow: workflow,
        step: step,
        sequence: 1,
        name: "old command #{index}",
        command_excerpt: "bin/old #{index}",
        started_at: (30 - index).minutes.ago,
        finished_at: (30 - index).minutes.ago + 1.second,
        outcome: "succeeded"
      )
    end

    14.times(&add_history)
    latest_workflow = Workflow.create!(job: detail_job, trigger_kind: "initial", state: "running", created_at: Time.current)
    latest_step = Step.create!(workflow: latest_workflow, kind: "prepare", position: 1, state: "running")
    latest_run = Factories.run(job: detail_job, step: latest_step, trigger_kind: "initial", agent_provider: "codex", state: "running", created_at: Time.current)
    9.times do |index|
      latest_run.command_spans.create!(
        job: detail_job,
        workflow: latest_workflow,
        step: latest_step,
        sequence: index + 1,
        name: "visible command #{index + 1}",
        command_excerpt: "bin/visible #{index + 1}",
        started_at: (9 - index).seconds.ago,
        finished_at: (9 - index).seconds.ago + 1.second,
        outcome: "succeeded"
      )
    end

    path = "/api/v1/app/workflows/#{latest_workflow.id}/detail"
    baseline = capture_performance_budget { get path }
    expect(response).to have_http_status(:ok)
    (14...28).each(&add_history)
    metrics = capture_performance_budget do
      get path
    end

    expect(response).to have_http_status(:ok)
    expect(metrics.fetch(:sql_count)).to be <= baseline.fetch(:sql_count)
    run_payload = parse_body.dig("workflow", "steps", 0, "runs", 0)
    expect(run_payload).to include(
      "id" => latest_run.id,
      "command_spans_total" => 9,
      "command_spans_displayed" => 3,
      "command_spans_truncated" => true
    )
    expect(run_payload.fetch("command_spans").map { |span| span.fetch("sequence") }).to eq([ 7, 8, 9 ])

    command_span_sql = metrics.fetch(:queries)
      .grep(/FROM [`"]?command_spans[`"]?/i)
      .grep(/run_command_span_count/i)
      .join("\n")
    command_span_run_ids = command_span_sql
      .match(/run_id IN \((?<ids>[^\)]+)\)/i)
      .then { |match| match[:ids] }
      .split(",")
      .map(&:to_i)
    expect(command_span_run_ids).to include(latest_run.id)
    off_page_run_ids = old_run_ids.first(old_run_ids.size - (App::WorkflowNavigation::PER_PAGE - 1))
    off_page_run_ids.each do |run_id|
      expect(command_span_run_ids).not_to include(run_id)
    end
    # Workflow detail uses about 57 queries. Allow 20% for fixed reads while
    # the checks below guard against loading spans separately for each run.
    expect_performance_budget(
      metrics,
      max_sql: 69,
      max_payload_bytes: 90_000,
      forbidden_sql: [
        /SELECT [`"]?command_spans[`"]?\.\*/i,
        /WHERE [`"]?command_spans[`"]?.[`"]?run_id[`"]? =/i
      ]
    )
  end

  it "returns job detail cost after a run records cost metadata" do
    job.initial_run.update!(cost_usd: 0.34)

    get "/api/v1/app/jobs/#{job.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("job", "total_cost_usd")).to eq(0.34)
  end

  it "omits the heavyweight workflow graph from the default job detail payload" do
    get "/api/v1/app/jobs/#{job.id}"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["workflows"]).to eq([])
    expect(body).not_to have_key("work_units")
    expect(body.dig("workflows_pagination", "total_workflows")).to eq(1)
  end

  it "keeps heavyweight tab sections out of the default job detail payload" do
    get "/api/v1/app/jobs/#{job.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.keys).not_to include(
      "attachments", "typed_artifacts", "feedback_history", "classification_attempts",
      "authorization_requests", "test_plan", "summary", "report", "ui_panels",
      "preview", "preview_projects", "deploy", "active_work", "work_units"
    )
    expect(parse_body.fetch("job").keys).not_to include(
      "job_provider_setting_options", "provider_routing_options", "provider_routing_rules",
      "inherited_provider_routing_context", "provider_routing_resolution", "active_provider_routing_holds",
      "coworker_review_configuration"
    )
  end

  it "loads heavyweight sections from their tab endpoints" do
    get "/api/v1/app/jobs/#{job.id}/tabs/summary"
    expect(response).to have_http_status(:ok)
    expect(parse_body.keys).to include("summary", "test_plan", "feedback_history", "authorization_requests")
    expect(parse_body.keys).not_to include("typed_artifacts", "visual_evidence")

    get "/api/v1/app/jobs/#{job.id}/tabs/review"
    expect(response).to have_http_status(:ok)
    expect(parse_body.keys).to include(
      "summary", "test_plan", "review_artifacts", "typed_artifacts", "visual_evidence", "review_contributions"
    )
    expect(parse_body.keys).not_to include("feedback_history", "workflows")
  end

  it "returns canonical Review content without the detailed workflow graph" do
    implementation = job.workflows.first
    implementation.update!(
      state: "succeeded",
      finished_at: 2.hours.ago,
      artifacts: {
        "test_plan" => { "steps" => [ "Run the focused request and frontend specs" ], "notes" => "Verify Review." },
        "adversarial_review_iterations" => [ { "iteration" => 1, "verdict" => "approved", "critique" => "No regressions found." } ],
        "security_review_iterations" => [ { "iteration" => 1, "verdict" => "approved", "critique" => "No security findings." } ],
        "visual_review_iterations" => [ { "iteration" => 1, "verdict" => "approved", "critique" => "Screenshots match." } ]
      }
    )
    job.initial_run.update!(agent_summary: "Restored the Review payload.", finished_at: 2.hours.ago)
    Workflow.create!(job: job, trigger_kind: "rebase", state: "succeeded", finished_at: 1.hour.ago, artifacts: {})

    get "/api/v1/app/jobs/#{job.id}/tabs/review"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.fetch("summary")).to include("text" => "Restored the Review payload.")
    expect(body.fetch("test_plan")).to include("steps" => [ "Run the focused request and frontend specs" ])
    expect(body.fetch("review_artifacts")).to eq([
      "Verify Review.",
      "Adversarial review 1: approved - No regressions found.",
      "Security review 1: approved - No security findings.",
      "Visual review 1: approved - Screenshots match."
    ])
    expect(body).not_to have_key("workflows")
  end

  it "does not load blank historical workflow artifacts on the default job detail payload" do
    3.times do
      Workflow.create!(job: job, trigger_kind: "retry", state: "failed", artifacts: {})
    end
    Workflow.create!(job: job, trigger_kind: "retry", state: "succeeded", artifacts: { "summary" => "Done" })

    queries = capture_sql do
      get "/api/v1/app/jobs/#{job.id}"
    end

    expect(response).to have_http_status(:ok)
    artifact_queries = queries.select do |sql|
      sql.match?(/FROM ["`]?workflow_artifact_values["`]?/i) && sql.match?(/workflow_id.* IN \(/i)
    end
    # A single batch covers this history. Even one read per blank workflow exceeds the ceiling.
    expect(artifact_queries.size).to be <= 1
  end

  it "counts runs without loading full run rows on the default job detail payload" do
    workflow = job.latest_workflow
    step = workflow.steps.first || Step.create!(workflow: workflow, kind: "implement", position: 1)
    3.times do |index|
      Factories.run(job: job, step: step, trigger_kind: "initial", state: "succeeded", started_at: index.minutes.ago)
    end

    queries = capture_sql do
      get "/api/v1/app/jobs/#{job.id}"
    end

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("job", "runs_count")).to eq(job.runs.count)
    # Provider availability runs its own bounded (provider_rank <= 50) window
    # query over the user's runs; that is unrelated to the job's run rows.
    broad_run_loads = queries.grep(/SELECT\s+["`]?runs["`]?\.\*/i).grep_v(/provider_rank/)
    expect(broad_run_loads).to be_empty
  end

  it "selects one preview environment without loading every historical preview" do
    PreviewEnvironment.create!(job: job, state: "failed", error_message: "old failure", created_at: 3.hours.ago)
    PreviewEnvironment.create!(job: job, state: "stopped", created_at: 2.hours.ago)
    active = PreviewEnvironment.create!(job: job, state: "running", expires_at: 10.minutes.from_now, created_at: 1.hour.ago)

    queries = capture_sql do
      get "/api/v1/app/jobs/#{job.id}/preview"
    end

    expect(response).to have_http_status(:ok)
    expect(parse_body["preview"]).to include("id" => active.id, "state" => "running")

    preview_queries = queries.grep(/FROM ["`]?preview_environments["`]?/i)
    expect(preview_queries).not_to be_empty
    expect(preview_queries).to include(match(/LIMIT/i))
  end

  it "finds external visual review artifacts without scanning inline JSON" do
    Feature.find_or_create_by!(slug: "visual_review") do |feature|
      feature.category = "labs"
      feature.name = "Visual review"
    end.update!(enabled: true)
    Feature.clear_enabled_cache!("visual_review")
    job.update!(state: "implemented")
    finish_existing_work!(job)
    Step.joins(:workflow).where(workflows: { job_id: job.id }).update_all(state: "succeeded", finished_at: Time.current)
    job.runs.update_all(state: "succeeded", finished_at: Time.current)

    3.times do
      Workflow.create!(job: job, trigger_kind: "retry", state: "succeeded", artifacts: { "summary" => "Done" })
    end
    Workflow.create!(
      job: job,
      trigger_kind: "manual_visual_review",
      state: "succeeded",
      artifacts: {
        "visual_review_iterations" => [
          {
            "artifacts" => [
              { "image_url" => "/api/v1/app/workflows/123/visual_artifact?type=after" }
            ]
          }
        ]
      }
    )

    queries = capture_sql do
      get "/api/v1/app/jobs/#{job.id}"
    end

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("actions", "can_run_visual_diff")).to eq(true)

    expect(queries.grep(/artifacts LIKE/i)).to be_empty
    expect(queries.grep(/FROM ["`]?workflow_artifact_values["`]?/i)).not_to be_empty
  ensure
    Feature.clear_enabled_cache!("visual_review")
  end

  it "returns active work from the current WorkUnit without loading the workflow graph" do
    AppSetting.current.update!(show_work_unit_debug: true)
    bare_job = Factories.job_record(
      user: user,
      repository: repo,
      issue_number: 142,
      issue_title: "Manual visual review",
      state: "implemented"
    )
    workflow = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: bare_job)

    get "/api/v1/app/jobs/#{bare_job.id}/tabs/summary"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["active_work"]).to include(
      "kind" => "manual_visual_review",
      "state" => "queued",
      "workflow_id" => workflow.id,
      "workflow_attached_job_id" => bare_job.id,
      "member_role" => "primary",
      "current_step" => include(
        "kind" => "prepare",
        "state" => "queued"
      )
    )
  end

  it "returns active Epic-wide work for member jobs whose workflow is attached elsewhere" do
    AppSetting.current.update!(show_work_unit_debug: true)
    epic = Factories.epic(user: user, repository: repo)
    first = Factories.job_record(user: user, repository: repo, epic: epic)
    second = Factories.job_record(user: user, repository: repo, epic: epic)
    train = MergeTrain.create!(epic: epic, repository: repo, base_branch: "main")
    MergeTrainMember.create!(merge_train: train, job: first, position: 0)
    MergeTrainMember.create!(merge_train: train, job: second, position: 1)
    workflow = WorkUnits::Launcher.instantiate(kind: "merge_train", job: second, artifacts: { "merge_train_id" => train.id })

    get "/api/v1/app/jobs/#{first.id}/tabs/summary"

    expect(response).to have_http_status(:ok)
    expect(parse_body["active_work"]).to include(
      "kind" => "merge_train",
      "state" => "queued",
      "workflow_id" => workflow.id,
      "workflow_attached_job_id" => second.id,
      "member_role" => "primary",
      "scope_type" => "epic",
      "scope_id" => epic.id
    )

    get "/api/v1/app/jobs/#{first.id}"
    expect(parse_body.fetch("active_affecting_workflows")).to include(include(
      "workflow_id" => workflow.id,
      "workflow_kind" => "merge_train",
      "directly_owned" => false,
      "scope" => include("type" => "epic", "id" => epic.id)
    ))
  end

  it "names an active Epic-scoped workflow attached to a sibling Job" do
    epic = Factories.epic(user: user, repository: repo)
    member = Factories.job_record(user: user, repository: repo, epic: epic, state: "implemented")
    owner = Factories.job_record(user: user, repository: repo, epic: epic)
    workflow = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: owner)
    unit = workflow.work_unit
    unit.update!(scope_type: "epic", scope_id: epic.id)
    unit.work_unit_members.find_or_create_by!(job: member, role: "member")
    workflow.update!(state: "running", started_at: Time.current)
    unit.update!(state: "running", started_at: Time.current)
    workflow.steps.first.update!(state: "running", started_at: Time.current)

    get "/api/v1/app/jobs/#{member.id}"

    affecting = parse_body.fetch("active_affecting_workflows").sole
    expect(affecting).to include(
      "workflow_id" => workflow.id,
      "workflow_slug" => workflow.slug,
      "workflow_path" => include("/jobs/#{owner.id}?", "#workflow-#{workflow.id}"),
      "workflow_kind" => "stack_rebase",
      "directly_owned" => false,
      "responsible_for_summary_state" => true,
      "scope" => include("type" => "epic", "id" => epic.id, "label" => epic.display_number),
      "current_step" => include("kind" => "stack_auto_rebase", "state" => "running"),
      "other_members" => include(include("id" => owner.id, "slug" => owner.slug))
    )
    expect(parse_body.dig("job", "summary_state")).to eq("running")

    unit.update!(state: "succeeded", finished_at: Time.current)
    workflow.update!(state: "succeeded", finished_at: Time.current)
    get "/api/v1/app/jobs/#{member.id}"
    expect(parse_body.fetch("active_affecting_workflows")).to be_empty
  end

  it "names active epicless bundle work without exposing the debug payload" do
    owner = Factories.job_record(user: user, repository: repo)
    member = Factories.job_record(user: user, repository: repo, state: "implemented")
    workflow = WorkUnits::Launcher.instantiate(kind: "job_bundle", job: owner, member_jobs: [ owner, member ])

    get "/api/v1/app/jobs/#{member.id}"

    body = parse_body
    expect(body).not_to have_key("active_work")
    expect(body.fetch("active_affecting_workflows").sole).to include(
      "workflow_id" => workflow.id,
      "directly_owned" => false,
      "scope" => include("type" => "job_bundle", "label" => "Job bundle")
    )
  end

  it "redacts an inaccessible Job scope from affecting Workflow details" do
    user.update!(global_role: "user")
    owner = Factories.job_record(user: user, repository: repo)
    member = Factories.job_record(user: user, repository: repo, state: "implemented")
    hidden_user = Factories.user
    hidden_repo = Factories.repository(user: hidden_user, owner: "hidden", name: "private")
    hidden_job = Factories.job_record(user: hidden_user, repository: hidden_repo)
    expect(Job.visible_to(user.reload)).not_to include(hidden_job)
    workflow = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: owner)
    workflow.work_unit.update!(scope_type: "job", scope_id: hidden_job.id)
    workflow.work_unit.work_unit_members.create!(job: member, role: "member")

    get "/api/v1/app/jobs/#{member.id}"

    expect(response).to have_http_status(:ok)
    affecting = parse_body.fetch("active_affecting_workflows").sole
    expect(affecting).to include(
      "workflow_id" => workflow.id,
      "owning_job" => include("id" => owner.id, "slug" => owner.slug),
      "scope" => { "type" => "job", "id" => nil, "label" => nil }
    )
    expect(response.body).not_to include(hidden_job.slug)
  end

  it "omits affecting Workflows whose owning Job is inaccessible" do
    user.update!(global_role: "user")
    member = Factories.job_record(user: user, repository: repo, state: "implemented")
    hidden_user = Factories.user
    hidden_repo = Factories.repository(user: hidden_user, owner: "hidden", name: "private")
    hidden_owner = Factories.job_record(user: hidden_user, repository: hidden_repo)
    workflow = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: hidden_owner)
    workflow.work_unit.work_unit_members.create!(job: member, role: "member")

    get "/api/v1/app/jobs/#{member.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("active_affecting_workflows")).to be_empty
    expect(response.body).not_to include(hidden_owner.slug, workflow.slug)
  end

  it "bounds other member context independently for each affecting Workflow" do
    member = Factories.job_record(user: user, repository: repo, state: "implemented")
    first_owner = Factories.job_record(user: user, repository: repo)
    first_workflow = WorkUnits::Launcher.instantiate(
      kind: "job_bundle",
      job: first_owner,
      member_jobs: [ first_owner, member, *Array.new(6) { Factories.job_record(user: user, repository: repo) } ]
    )
    second_owner = Factories.job_record(user: user, repository: repo)
    second_workflow = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: second_owner)
    second_workflow.work_unit.work_unit_members.create!(job: member, role: "member")

    get "/api/v1/app/jobs/#{member.id}"

    affecting = parse_body.fetch("active_affecting_workflows").index_by { |item| item.fetch("workflow_id") }
    expect(affecting.fetch(first_workflow.id)).to include(
      "other_members_count" => 7,
      "other_members_truncated" => true
    )
    expect(affecting.fetch(first_workflow.id).fetch("other_members").size).to eq(5)
    expect(affecting.fetch(second_workflow.id).fetch("other_members")).to include(
      include("id" => second_owner.id)
    )
  end

  it "changes the workflows ETag for membership and non-latest WorkUnit updates" do
    member = Factories.job_record(user: user, repository: repo, state: "implemented")
    first_owner = Factories.job_record(user: user, repository: repo)
    first_workflow = WorkUnits::Launcher.instantiate(kind: "job_bundle", job: first_owner, member_jobs: [ first_owner, member ])
    second_owner = Factories.job_record(user: user, repository: repo)
    second_workflow = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: second_owner)
    second_workflow.work_unit.work_unit_members.create!(job: member, role: "member")
    first_workflow.work_unit.update_column(:updated_at, 2.days.ago)
    second_workflow.work_unit.update_column(:updated_at, 1.day.ago)

    initial_etag = App::JobDetailPayload.workflows_etag(job: member, user: user)
    first_workflow.work_unit.update!(blocked_reason: "admission_control")
    work_unit_etag = App::JobDetailPayload.workflows_etag(job: member, user: user)
    expect(work_unit_etag).not_to eq(initial_etag)

    another_member = Factories.job_record(user: user, repository: repo)
    first_workflow.work_unit.work_unit_members.create!(job: another_member, role: "member")
    expect(App::JobDetailPayload.workflows_etag(job: member, user: user)).not_to eq(work_unit_etag)
  end

  it "loads affecting Workflow scopes and navigation positions with constant query counts" do
    member = Factories.job_record(user: user, repository: repo, state: "implemented")
    first_epic = Factories.epic(user: user, repository: repo)
    first_owner = Factories.job_record(user: user, repository: repo, epic: first_epic)
    first_workflow = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: first_owner)
    first_workflow.work_unit.update!(scope_type: "epic", scope_id: first_epic.id)
    first_workflow.work_unit.work_unit_members.create!(job: member, role: "member")
    baseline = capture_sql { get "/api/v1/app/jobs/#{member.id}/workflows" }
    expect(response).to have_http_status(:ok)
    second_epic = Factories.epic(user: user, repository: repo)
    second_owner = Factories.job_record(user: user, repository: repo, epic: second_epic)
    second_workflow = WorkUnits::Launcher.instantiate(kind: "job_bundle", job: second_owner, member_jobs: [ second_owner, member ])
    second_workflow.work_unit.update!(scope_type: "epic", scope_id: second_epic.id)

    queries = capture_sql do
      get "/api/v1/app/jobs/#{member.id}/workflows"
    end

    expect(response).to have_http_status(:ok)
    scopes = parse_body.fetch("active_affecting_workflows").to_h do |item|
      [ item.fetch("workflow_id"), item.dig("scope", "id") ]
    end
    expect(scopes).to include(first_workflow.id => first_epic.id, second_workflow.id => second_epic.id)
    expect(queries.grep(/ranked_affecting_workflows/i).size).to be <= baseline.grep(/ranked_affecting_workflows/i).size
    expect(queries.grep(/FROM ["`]?epics["`]?/i).size).to be <= baseline.grep(/FROM ["`]?epics["`]?/i).size
    expect(queries.grep(/COUNT\(\*\).*workflows.*created_at >/i)).to be_empty
  end

  it "returns only collapsed workflow summaries and pagination for live refreshes" do
    run = job.initial_run
    attach_work_unit(run.workflow)
    run.job_logs.create!(sequence: 0, kind: "stdout", chunk: "digging trench")
    run.job_logs.create!(sequence: 1, kind: "rate_limited", chunk: "[rate-limited] core quota exhausted")

    get "/api/v1/app/jobs/#{job.id}/workflows"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body).to include("v", "workflows", "active_affecting_workflows", "workflows_pagination", "ui_workflow_actions")
    expect(body).not_to include("job", "current_intent", "work_units", "work_intents", "work_unit_locks")
    summaries = body.fetch("workflows")
    expect(summaries).to include(include("id" => run.workflow_id))
    expect(summaries.flat_map(&:keys)).not_to include("app_retry_step_path", "app_push_commits_path")
    steps = summaries.flat_map { |summary| summary.fetch("steps") }
    expect(steps.pluck("id")).to include(run.step_id)
    expect(steps.flat_map(&:keys)).not_to include("runs", "details", "warnings")
    expect(body.fetch("active_affecting_workflows")).to include(include(
      "workflow_id" => run.workflow.id,
      "directly_owned" => true
    ))
  end

  it "keeps WorkUnit diagnostics out of the workflow list when debug mode is enabled" do
    AppSetting.current.update!(show_work_unit_debug: true)
    run = job.initial_run
    attach_work_unit(run.workflow)

    get "/api/v1/app/jobs/#{job.id}/workflows"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body).to include("v", "workflows", "active_affecting_workflows", "workflows_pagination", "ui_workflow_actions")
    expect(body).not_to include("job", "current_intent", "work_units", "work_intents", "work_unit_locks")
  end

  it "loads full step and run detail only from the expanded workflow endpoint" do
    run = job.initial_run
    span = run.command_spans.create!(
      job: job,
      workflow: run.workflow,
      step: run.step,
      sequence: 1,
      name: "bundle",
      command_excerpt: "bundle exec rspec",
      started_at: Time.current
    )

    get "/api/v1/app/workflows/#{run.workflow.id}/detail"

    expect(response).to have_http_status(:ok)
    workflow = parse_body.fetch("workflow")
    serialized_run = workflow.fetch("steps").flat_map { |step| step.fetch("runs") }.find { |candidate| candidate.fetch("id") == run.id }
    expect(serialized_run).to include("queued_at" => run.created_at.iso8601)
    expect(serialized_run).not_to include("app_artifacts_path", "app_stop_path", "queue_wait")
    serialized_span = serialized_run.fetch("command_spans").find { |candidate| candidate.fetch("id") == span.id }
    expect(serialized_span).not_to include("job_id", "workflow_id", "step_id", "run_id", "sample_count", "samples_missing", "retention_limited", "summary", "pressure")
  end

  it "keeps workflow-list ETags stable while a run remains queued" do
    job.initial_run.update!(state: "queued")

    get "/api/v1/app/jobs/#{job.id}/workflows"
    etag = response.headers.fetch("ETag")

    travel 2.seconds do
      get "/api/v1/app/jobs/#{job.id}/workflows", headers: { "If-None-Match" => etag }
    end

    expect(response).to have_http_status(:not_modified)
  end

  it "does not show repository-scoped requested intents as current work for unrelated jobs" do
    AppSetting.current.update!(show_work_unit_debug: true)
    bare_job = Factories.job_record(
      user: user,
      repository: repo,
      issue_number: 145,
      issue_title: "Unrelated job",
      state: "implemented"
    )
    WorkIntent.create!(
      kind: "job_bundle",
      state: "requested",
      repository: repo,
      scope_type: "repository",
      scope_id: repo.id,
      actor: user
    )

    get "/api/v1/app/jobs/#{bare_job.id}/tabs/summary"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["current_intent"]).to be_nil
    expect(body["work_units"]).to eq([])
  end

  it "shows repository-scoped work only through WorkUnit membership" do
    AppSetting.current.update!(show_work_unit_debug: true)
    bundle_owner = Factories.job_record(user: user, repository: repo, issue_number: 143, issue_title: "Bundle owner")
    member = Factories.job_record(user: user, repository: repo, issue_number: 144, issue_title: "Bundle member")
    workflow = Workflow.create!(job: bundle_owner, trigger_kind: "merge_train", state: "queued", agent_provider: "claude")
    intent = WorkIntent.create!(
      kind: "job_bundle",
      state: "requested",
      repository: repo,
      scope_type: "repository",
      scope_id: repo.id,
      actor: user
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      workflow: workflow,
      kind: "job_bundle",
      state: "queued",
      repository: repo,
      scope_type: "repository",
      scope_id: repo.id
    )
    unit.work_unit_members.create!(job: member, role: "member")

    get "/api/v1/app/jobs/#{member.id}/tabs/summary"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["current_intent"]).to include("id" => intent.id, "kind" => "job_bundle")
    expect(body["work_units"]).to include(include(
      "id" => unit.id,
      "kind" => "job_bundle",
      "member_role" => "member",
      "workflow_id" => workflow.id,
      "workflow_slug" => workflow.slug,
      "workflow" => nil
    ))
  end

  it "links cron job details back to their scheduled task" do
    task = ScheduledTasks::Task.create!(repository: repo,
      user: user,
      name: "Update architecture",
      prompt: "Update ARCHITECTURE.md.",
      kind: "cron",
      cron_expression: "0 12 * * *"
    )
    cron_job = Factories.job_record(user: user, repository: repo, kind: "cron", issue_number: nil,
      scheduled_task_id: task.id, origin: "scheduled_tasks", origin_id: task.id.to_s)

    get "/api/v1/app/jobs/#{cron_job.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("job", "origin")).to include(
      "key" => "scheduled_tasks",
      "id" => task.id.to_s,
      "label" => "Update architecture",
      "url" => "/scheduled_tasks/#{task.id}"
    )
  end

  it "exposes classified auto-retry state for failed jobs" do
    workflow = job.latest_workflow
    workflow.update!(
      state: "failed",
      failure_count: 2,
      artifacts: {
        "failure_classification" => "transient_provider_error",
        "failure_retryable" => true,
        "next_auto_retry_at" => "2026-06-02T12:30:00Z",
        "provider_circuit_open" => true,
        "retry_delayed_until" => "2026-06-02T12:45:00Z",
        "retry_delay_reason" => "Claude queue is saturated"
      }
    )
    job.current_run.update!(state: "failed", finished_at: Time.current)

    workflow.steps.first.update!(state: "failed", details: { "remediation" => "resume_step" })
    workflow.work_unit.mark_terminal!("failed")

    get "/api/v1/app/jobs/#{job.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("job", "retry_state")).to include(
      "classification" => "transient_provider_error",
      "classification_label" => "Transient provider error",
      "retryable" => true,
      "next_auto_retry_at" => "2026-06-02T12:30:00Z",
      "retry_attempt_count" => 2,
      "retry_budget_remaining" => AppSetting.max_job_failures - 2,
      "retry_budget" => AppSetting.max_job_failures,
      "auto_retry_exhausted" => false,
      "provider_circuit_open" => true,
      "retry_delayed_until" => "2026-06-02T12:45:00Z",
      "retry_delay_reason" => "Claude queue is saturated",
      "state_label" => "Provider circuit open"
    )
  end

  it "returns claim ownership in the job detail payload" do
    job.update!(claimed_by_user: user, claimed_at: Time.zone.parse("2026-06-03 05:40:00 UTC"))

    get "/api/v1/app/jobs/#{job.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["job"]).to include(
      "claimed_at" => "2026-06-03T05:40:00Z",
      "claimed_by_current_user" => true,
      "claimed_by_user" => include(
        "id" => user.id,
        "display_name" => user.display_name,
        "profile_path" => "/profiles/#{user.id}"
      )
    )
    expect(parse_body["actions"]).to include(
      "can_claim" => false,
      "can_unclaim" => true
    )
  end

  it "claims and releases a job for the current user" do
    post "/api/v1/app/jobs/#{job.id}/claim"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.job_claims.claimed"))
    expect(parse_body.dig("job", "claimed_by_user")).to include("id" => user.id, "profile_path" => "/profiles/#{user.id}")
    expect(parse_body.dig("job", "claimed_by_current_user")).to eq(true)
    expect(job.reload.claimed_by_user).to eq(user)
    expect(job.claimed_at).to be_present

    delete "/api/v1/app/jobs/#{job.id}/claim"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.job_claims.released"))
    expect(parse_body.dig("job", "claimed_by_user")).to be_nil
    expect(parse_body.dig("job", "claimed_by_current_user")).to eq(false)
    expect(job.reload.claimed_by_user).to be_nil
    expect(job.claimed_at).to be_nil
  end

  it "lets a repository writer claim but rejects owner-only configuration before takeover" do
    writer = Factories.user
    RepositoryMembership.create!(repository: repo, user: writer, role: "write")
    sign_in_as(writer)

    patch "/api/v1/app/jobs/#{job.id}/priority", params: { priority: "high" }, as: :json
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/app/jobs/#{job.id}/claim"
    expect(response).to have_http_status(:ok)
    expect(job.reload.claimed_by_user_id).to eq(writer.id)
  end

  it "does not release another user's claim" do
    teammate = Factories.user(email_address: "teammate@example.com")
    job.update!(claimed_by_user: teammate, claimed_at: Time.current)

    delete "/api/v1/app/jobs/#{job.id}/claim"

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_claims.release_forbidden"))
    expect(job.reload.claimed_by_user).to eq(teammate)
  end

  it "assigns the job owner separately from claim ownership" do
    user.update!(global_role: "admin")
    teammate = Factories.user(email_address: "teammate@example.com")
    RepositoryMembership.create!(repository: repo, user: teammate, role: "read")

    patch "/api/v1/app/jobs/#{job.id}/owner", params: { owner_user_id: teammate.id }, as: :json

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("message" => I18n.t("api.job_claims.owner_assigned"))
    expect(parse_body.dig("job", "execution_takeover")).to include(
      "rebound" => true,
      "workflow_id" => job.latest_workflow.id
    )
    expect(parse_body.dig("job", "owner_user_id")).to eq(teammate.id)
    expect(parse_body.dig("job", "owner_user")).to include("id" => teammate.id, "email_address" => "teammate@example.com")
    expect(parse_body.dig("job", "claimed_by_user")).to be_nil
    expect(job.reload.owner_user).to eq(teammate)
  end

  it "rejects assigning an owner without repository access" do
    user.update!(global_role: "admin")
    outsider = Factories.user(email_address: "outsider@example.com")

    patch "/api/v1/app/jobs/#{job.id}/owner", params: { owner_user_id: outsider.id }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_claims.owner_requires_repository_access"))
    expect(job.reload.owner_user).to eq(user)
  end

  it "paginates workflows on the workflow-only job detail payload" do
    job.workflows.destroy_all
    12.times do |index|
      Workflow.create!(
        job: job,
        trigger_kind: index.zero? ? "initial" : "retry",
        agent_provider: "codex",
        created_at: Time.current + index.minutes
      )
    end

    get "/api/v1/app/jobs/#{job.id}/workflows", params: { workflows_page: 2 }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.fetch("workflows").pluck("id")).to eq(job.workflows.reorder(created_at: :desc, id: :desc).offset(10).ids)
    expect(serialized_workflows(body).map { |workflow| workflow["id"] }).to eq(job.workflows.reorder(created_at: :desc, id: :desc).offset(10).pluck(:id))
    expect(body["workflows_pagination"]).to include(
      "page" => 2,
      "per_page" => 10,
      "total_workflows" => 12,
      "total_pages" => 2,
      "first_item" => 11,
      "last_item" => 12,
      "previous_path" => "/jobs/#{job.id}?tab=workflows&workflows_page=1",
      "next_path" => nil
    )
  end

  it "returns a transcript page without either diff blob" do
    run = job.initial_run
    run.update!(agent_diff: "diff --git a/app.rb b/app.rb\n+puts 'forum'\n", base_sha: "base-sha", head_sha: "head-sha", prompt: "Review and implement this request.")
    run.job_logs.create!(sequence: 1, kind: "stderr", chunk: "second line")
    run.job_logs.create!(sequence: 0, kind: "stdout", chunk: "first line")

    get "/api/v1/app/jobs/#{job.id}/runs/#{run.id}/artifacts"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body).to include(
      "job_id" => job.id,
      "workflow_id" => run.step.workflow_id,
      "run_id" => run.id,
      "base_ref" => "base-sha",
      "head_ref" => "head-sha",
      "artifact" => "transcript",
      "prompt" => "Review and implement this request.",
      "logs_count" => 2,
      "logs_page" => 1,
      "logs_per_page" => 100,
      "logs_has_older" => false
    )
    expect(body).not_to include("agent_diff", "step_agent_diff")
    expect(body["logs"].map { |log| log.slice("sequence", "kind", "chunk") }).to eq([
      { "sequence" => 0, "kind" => "stdout", "chunk" => "first line" },
      { "sequence" => 1, "kind" => "stderr", "chunk" => "second line" }
    ])
    expect(response.headers["ETag"]).to be_present
  end

  it "returns transcript deltas and resolves the latest run for CLI consumers" do
    run = job.initial_run
    run.job_logs.create!(sequence: 0, kind: "stdout", chunk: "already seen")
    run.job_logs.create!(sequence: 1, kind: "stdout", chunk: "new line")

    get "/api/v1/app/jobs/#{job.id}/runs/latest/artifacts", params: { after_sequence: 0 }

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("run_id" => run.id, "run_state" => run.state, "complete" => false, "logs_max_sequence" => 1)
    expect(parse_body.fetch("logs").map { |log| log.fetch("chunk") }).to eq([ "new line" ])
  end

  it "invalidates transcript ETags when run state changes without another log" do
    run = job.initial_run
    run.job_logs.create!(sequence: 0, kind: "stdout", chunk: "only line")

    get "/api/v1/app/jobs/#{job.id}/runs/#{run.id}/artifacts"
    etag = response.headers.fetch("ETag")
    run.update_columns(state: "succeeded", updated_at: 1.second.from_now)

    get "/api/v1/app/jobs/#{job.id}/runs/#{run.id}/artifacts", headers: { "If-None-Match" => etag }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("run_state")).to eq("succeeded")
  end

  it "returns redacted structured tool metadata and handles legacy rows" do
    run = job.initial_run
    JobLog.append!(
      run: run,
      chunk: "run_command api_token=top-secret-value deploy",
      kind: "tool_call",
      tool_name: "run_command",
      tool_input: { "command" => "deploy", "api_token" => "top-secret-value" },
      tool_use_id: "call_1"
    )
    JobLog.append!(run: run, chunk: "authorization=top-secret-value", kind: "tool_result",
                   tool_result_content: [
                     "authorization=top-secret-value",
                     "Authorization: Bearer abcdefghijklmnop",
                     "-----BEGIN PRIVATE KEY-----\nprivate-material\n-----END PRIVATE KEY-----",
                     "sk-abcdefghijklmnopqrstuvwxyz"
                   ], tool_result_error: false,
                   tool_use_id: "call_1")
    JobLog.create!(run: run, sequence: 2, kind: "system", chunk: "legacy row")

    get "/api/v1/app/jobs/#{job.id}/runs/#{run.id}/artifacts"

    expect(response).to have_http_status(:ok)
    tool_call, tool_result, legacy = parse_body.fetch("logs")
    expect(tool_call).to include(
      "chunk" => "run_command api_token=[redacted] deploy",
      "tool_name" => "run_command",
      "tool_input" => { "command" => "deploy", "api_token" => "[redacted]" },
      "tool_use_id" => "call_1"
    )
    expect(tool_result).to include(
      "chunk" => "authorization=[redacted]",
      "tool_result_content" => [
        "authorization=[redacted]",
        "Authorization: Bearer [redacted]",
        "[redacted]",
        "[redacted]"
      ],
      "tool_result_error" => false
    )
    expect(legacy).to include(
      "tool_name" => nil,
      "tool_input" => nil,
      "tool_use_id" => nil,
      "tool_result_content" => nil,
      "tool_result_error" => nil
    )
  end

  it "does not eager-load full JobLog rows for the artifact payload" do
    run = job.initial_run
    JobLog.append!(run: run, chunk: "artifact transcript row", kind: "system")

    sql = capture_sql do
      get "/api/v1/app/jobs/#{job.id}/runs/#{run.id}/artifacts"
    end

    job_log_selects = sql.select { |statement| statement.match?(/FROM [`"]?job_logs[`"]?/i) }
    expect(job_log_selects).not_to include(match(/SELECT [`"]?job_logs[`"]?\.\*/i))
    expect(job_log_selects.join("\n")).to include("chunk")
    expect(job_log_selects.join("\n")).to include("tool_metadata")
  end

  it "returns only the requested diff artifact" do
    run = job.initial_run
    run.update!(
      agent_diff: "diff --git a/a.rb b/a.rb\n+line1\n+line2\n",
      step_agent_diff: "diff --git a/a.rb b/a.rb\n+line2\n"
    )

    get "/api/v1/app/jobs/#{job.id}/runs/#{run.id}/artifacts", params: { artifact: "step_agent_diff" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["step_agent_diff"]).to eq("diff --git a/a.rb b/a.rb\n+line2\n")
    expect(body).not_to include("agent_diff", "logs")
  end

  it "returns workflows in descending creation order" do
    initial_workflow = job.latest_workflow
    initial_workflow.update!(created_at: 2.hours.ago)
    retry_workflow = Workflow.create!(job: job, trigger_kind: "retry", created_at: 1.hour.ago)

    get "/api/v1/app/jobs/#{job.id}/workflows"

    expect(response).to have_http_status(:ok)
    expect(serialized_workflows(parse_body).map { |workflow| workflow["id"] }).to eq([
      retry_workflow.id,
      initial_workflow.id
    ])
  end

  it "returns dependency panels and deduplicated dependency target options for React rendering" do
    older_issue_job = Factories.job_record(
      user: user,
      repository: repo,
      issue_number: 41,
      issue_title: "Old attempt"
    )
    newer_issue_job = Factories.job_record(
      user: user,
      repository: repo,
      issue_number: 41,
      issue_title: "Latest attempt"
    )
    direct_job = Factories.job_record(
      user: user,
      repository: repo,
      kind: "direct",
      issue_number: nil,
      issue_title: "One-off cleanup",
      issue_body: "Tidy the thing."
    )
    target = Factories.job_record(user: user, repository: repo, issue_number: 42)
    JobDependency.create!(job: target, depends_on_job: newer_issue_job, source: "manual")
    older_issue_job.touch

    get "/api/v1/app/jobs/#{target.id}"

    body = parse_body
    expect(body["dependencies"]).to contain_exactly(include(
      "source" => "manual",
      "depends_on_job" => include("id" => newer_issue_job.id, "issue_number" => 41)
    ))
    expect(body["dependents"]).to eq([])

    expect(body["dependency_target_options"]).to eq([])
    expect(body["epic_dependency_target_options"]).to eq([])

    get "/api/v1/app/jobs/#{target.id}/dependency_options"

    options_body = parse_body
    option_values = options_body["dependency_target_options"].map { |option| option.fetch("value") }
    option_labels = options_body["dependency_target_options"].map { |option| option.fetch("label") }.join("\n")
    expect(option_values).to include("issue:#{repo.id}:41", "job:#{direct_job.id}")
    expect(option_values).not_to include("job:#{older_issue_job.id}", "issue:#{repo.id}:42")
    expect(option_values.count("issue:#{repo.id}:41")).to eq(1)
    expect(option_labels).to include("#41")
    expect(option_labels).to include("#{newer_issue_job.slug}")
    expect(option_labels).to include("#{direct_job.slug} - One-off cleanup")
    expect(option_labels).not_to match(/Job\s+#(?:#{newer_issue_job.id}|#{direct_job.id})/)
    expect(option_labels).to include("Latest attempt")
    expect(option_labels).to include("One-off cleanup")

    get "/api/v1/app/jobs/#{newer_issue_job.id}"

    dependent = parse_body["dependents"].first
    expect(dependent).to include("source" => "manual")
    expect(dependent["job"]).to include("id" => target.id, "issue_number" => 42)
  end

  # Rebuilding a cold landing snapshot inline rewrote every one of the
  # user's Jobs from a GET (seconds, hundreds of queries, row-lock contention
  # with the processor). The page wakes the processor instead.
  it "wakes the landing queue processor instead of rebuilding a cold snapshot inline" do
    job.update!(state: "approved", approved_at: Time.current, approved_via: "operator")
    job.workflows.update_all(state: "succeeded")
    expect(job.reload.landing_queue_cached_at).to be_nil

    expect {
      get "/api/v1/app/jobs/#{job.id}"
    }.to have_enqueued_job(LandingQueueProcessorJob)

    expect(response).to have_http_status(:ok)
    expect(parse_body["landing_queue_entry"]).to be_nil
    expect(job.reload.landing_queue_cached_at).to be_nil
  end

  it "returns landing queue sibling blockers as clickable job targets" do
    repo.update!(auto_merge_enabled: true)
    epic = Factories.epic(user: user, repository: repo, state: "in_progress")
    job.update!(
      state: "approved",
      approved_at: Time.current,
      approved_via: "operator",
      epic: epic
    )
    job.workflows.update_all(state: "succeeded")
    sibling = Factories.job_record(
      user: user,
      repository: repo,
      epic: epic,
      issue_number: 43,
      issue_title: "Approve the sibling aqueduct",
      pr_number: 8,
      state: "implemented"
    )
    LandingQueueProcessor.refresh_snapshot!

    get "/api/v1/app/jobs/#{job.id}"

    entry = parse_body.fetch("landing_queue_entry")
    expect(entry).to include(
      "position" => nil,
      "blocked_reason" => { "key" => "waiting_epic_siblings" }
    )
    expect(entry.fetch("waiting_for_jobs")).to contain_exactly(
      include(
        "id" => sibling.id,
        "label" => "#43",
        "title" => "Approve the sibling aqueduct",
        "job_path" => "/jobs/#{sibling.id}"
      )
    )
  end

  it "lets admins force-fail an open job through the app-admin API" do
    user.update!(global_role: "admin")
    job.update!(state: "running")

    post "/api/v1/app/admin/jobs/#{job.id}/force_fail"

    expect(response).to have_http_status(:ok)
    expect(job.reload.state).to eq("failed")
    expect(parse_body).to eq("v" => 1, "ok" => true, "message" => I18n.t("api.job_lifecycle.force_failed"))
  end

  it "clears the admin stuck snapshot after app-admin force-fail" do
    user.update!(global_role: "admin")
    job.update!(state: "running")
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    Admin::StuckItemsCache.write(items: [ { "job_id" => job.id } ])
    expect(Admin::StuckItemsCache.read.items).to be_present

    post "/api/v1/app/admin/jobs/#{job.id}/force_fail"

    expect(response).to have_http_status(:ok)
    expect(Admin::StuckItemsCache.read.items).to be_empty
  end

  it "rejects app-admin force-fail for non-admin users" do
    user.update!(global_role: "user")
    job.update!(state: "running")

    post "/api/v1/app/admin/jobs/#{job.id}/force_fail"

    expect(response).to have_http_status(:forbidden)
    expect(job.reload.state).to eq("running")
  end

  it "does not route force-fail through the non-admin app namespace" do
    user.update!(global_role: "admin")
    job.update!(state: "running")

    post "/api/v1/app/jobs/#{job.id}/force_fail"

    expect(response).to have_http_status(:not_found)
    expect(job.reload.state).to eq("running")
  end

  it "returns admin-only diagnostic detail to admins" do
    user.update!(global_role: "admin")
    run = job.initial_run
    diagnostic = run.create_run_diagnostic!(
      error_class: "RuntimeError",
      error_message: "broken chisel",
      error_backtrace: "app/work.rb:1",
      repo_snapshot: { "slug" => repo.slug }
    )
    run.create_run_failure_classification!(
      classification: "application_error",
      confidence: 0.4,
      retryable: false,
      reason: "The run failed with an unclassified application error.",
      classifier_inputs: { "error_class" => "RuntimeError" },
      classified_at: Time.current
    )

    get "/api/v1/app/workflows/#{run.workflow.id}/detail"

    first_run = serialized_steps(parse_body).flat_map { |step| step["runs"] }.find { |payload| payload["id"] == run.id }
    expect(first_run["run_diagnostic"]).to include(
      "id" => diagnostic.id,
      "error_class" => "RuntimeError",
      "error_message" => "broken chisel",
      "error_backtrace" => "app/work.rb:1",
      "repo_snapshot" => { "slug" => "acme/widgets" }
    )
    expect(first_run["failure_classification"]).to include(
      "classification" => "application_error",
      "retryable" => false,
      "classifier_inputs" => { "error_class" => "RuntimeError" }
    )
  end

  it "returns a timeline payload separately from the detail payload" do
    user.update!(global_role: "admin")
    run = job.initial_run
    run.start!
    run.fail!
    run.save!

    get "/api/v1/app/jobs/#{job.id}/timeline"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["job_id"]).to eq(job.id)
    expect(body["events"]).to include(
      include("source" => "workflow", "title" => include("created")),
      include("source" => "run", "title" => "Run ##{run.id} failed")
    )
    workflow_event = body["events"].find { |event| event["source"] == "workflow" }
    expect(workflow_event).to include(
      "at",
      "kind",
      "source",
      "title",
      "ref" => { "workflow_id" => job.latest_workflow.id },
      "ref_label" => "WF-#{job.latest_workflow.id}",
      "workflow_path" => "/jobs/#{job.id}?tab=workflows#workflow-#{job.latest_workflow.id}"
    )
    expect(body.fetch("pagination")).to include("page" => 1, "per" => 50, "total" => body.fetch("events").length)
  end

  it "paginates timeline events with a bounded page size" do
    user.update!(global_role: "admin")
    job = Factories.job_record(user: user, repository: repo)
    workflows = 101.times.map do |index|
      job.workflows.create!(trigger_kind: "retry", state: "failed", created_at: job.created_at + (index + 1).minutes)
    end

    events = Jobs::Timeline.for(job.reload)
    get "/api/v1/app/jobs/#{job.id}/timeline", params: { per: 50 }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("events").map { |event| event.dig("ref", "workflow_id") }).to eq(workflows.last(50).map(&:id))
    expect(parse_body.fetch("pagination")).to include("page" => 1, "per" => 50, "total" => events.size, "total_pages" => 3)

    get "/api/v1/app/jobs/#{job.id}/timeline", params: { page: 2, per: 1_000 }

    expect(parse_body.fetch("events").pluck("ref")).to eq(events[0...-100].map { |event| event.ref.as_json })
    expect(parse_body.fetch("events").last.dig("ref", "workflow_id")).to eq(workflows.first.id)
    expect(parse_body.fetch("pagination")).to include("page" => 2, "per" => 100)
  end

  it "blocks timeline payloads for non-admin users" do
    user.update!(global_role: "user")

    get "/api/v1/app/jobs/#{job.id}/timeline"

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.jobs.errors.admin_required"))
  end

  context "grade logs" do
    before do
      stub_repository_content(repo, files: { ".syrus.yml" => "grade:\n  - name: tests\n    run: bin/rspec\n" })
    end

    it "returns grade logs as JSON for React rendering" do
      workflow = job.latest_workflow
      collect = workflow.steps.find_by!(kind: "grader_collect")
      collect.update!(position: collect.position + 1)
      grade_step = Step.create!(
        workflow: workflow,
        kind: "grader",
        position: collect.position - 1,
        loop_id: collect.loop_id,
        iteration: collect.iteration,
        details: { "name" => "tests", "command" => "bin/rspec" }
      )
      grade_run = Factories.run(job: job, step: grade_step, trigger_kind: "initial", iteration: 1, state: "failed")
      grade_step.update!(state: "failed")
      write_grade_log(grade_run, "tests", "rspec output\n")

      get "/api/v1/app/workflows/#{workflow.id}/detail"

      step_payload = serialized_steps(parse_body).find { |payload| payload["id"] == grade_step.id }
      expect(step_payload).to include("display_name" => "Tests", "display_status" => "failed")
      run_payload = step_payload["runs"].find { |payload| payload["id"] == grade_run.id }
      expect(run_payload["grade_log_available"]).to eq(true)
      expect(run_payload).not_to have_key("app_grade_log_path")
      expect(run_payload).not_to have_key("grade_log_path")

      get "/api/v1/app/jobs/#{job.id}/runs/#{grade_run.id}/grade_log", params: { name: "tests" }

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include(
        "job_id" => job.id,
        "run_id" => grade_run.id,
        "name" => "tests",
        "contents" => "rspec output\n"
      )
    end

    it "presents an accepted grader failure as a warning while preserving its failed state" do
      workflow = job.latest_workflow
      collect = workflow.steps.find_by!(kind: "grader_collect")
      collect.update!(position: collect.position + 1)
      grade_step = Step.create!(
        workflow: workflow,
        kind: "grader",
        position: collect.position - 1,
        loop_id: collect.loop_id,
        iteration: collect.iteration,
        state: "failed",
        details: {
          "name" => "tests",
          "required" => true,
          "accepted_failure" => { "adjudicator" => "KnownFlakyFailure" }
        }
      )
      collect.update!(depends_on_ids: [ grade_step.id ])

      get "/api/v1/app/workflows/#{workflow.id}/detail"

      steps = serialized_steps(parse_body)
      grader_payload = steps.find { |payload| payload["id"] == grade_step.id }
      collect_payload = steps.find { |payload| payload["id"] == collect.id }
      expect(grader_payload).to include("state" => "failed", "display_status" => "warning")
      expect(collect_payload.dig("dependencies", "barrier_progress")).to include(
        "failed" => 0,
        "warning" => 1
      )
    end

    it "presents a grader that completed with an accepted failure as a warning" do
      workflow = job.latest_workflow
      collect = workflow.steps.find_by!(kind: "grader_collect")
      collect.update!(position: collect.position + 1)
      grade_step = Step.create!(
        workflow: workflow,
        kind: "grader",
        position: collect.position - 1,
        loop_id: collect.loop_id,
        iteration: collect.iteration,
        state: "succeeded",
        details: {
          "name" => "tests",
          "required" => true,
          "conclusion" => "warning",
          "accepted_failure" => { "adjudicator" => "base_revision_retry" }
        }
      )
      collect.update!(depends_on_ids: [ grade_step.id ])

      get "/api/v1/app/workflows/#{workflow.id}/detail"

      steps = serialized_steps(parse_body)
      grader_payload = steps.find { |payload| payload["id"] == grade_step.id }
      collect_payload = steps.find { |payload| payload["id"] == collect.id }
      expect(grader_payload).to include("state" => "succeeded", "display_status" => "warning")
      expect(collect_payload.dig("dependencies", "barrier_progress")).to include(
        "failed" => 0,
        "warning" => 1
      )
    end

    it "presents historical artifact-only accepted grader failures as warnings" do
      workflow = job.latest_workflow
      grade_step = Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 100,
        state: "failed",
        details: { "name" => "tests", "required" => true }
      )
      workflow.set_artifact!("known_flaky_grader_failure", { "grader_names" => [ "tests" ] })

      get "/api/v1/app/workflows/#{workflow.id}/detail"

      grader_payload = serialized_steps(parse_body).find { |payload| payload["id"] == grade_step.id }
      expect(grader_payload).to include("state" => "failed", "display_status" => "warning")
    end

    it "returns grade logs from JobLog rows when the web process cannot see the worker workspace" do
      workflow = job.latest_workflow
      collect = workflow.steps.find_by!(kind: "grader_collect")
      collect.update!(position: collect.position + 1)
      grade_step = Step.create!(
        workflow: workflow,
        kind: "grader",
        position: collect.position - 1,
        loop_id: collect.loop_id,
        iteration: collect.iteration,
        details: { "name" => "tests", "command" => "bin/rspec" }
      )
      grade_run = Factories.run(job: job, step: grade_step, trigger_kind: "initial", iteration: 1, state: "running")
      JobLog.append!(run: grade_run, chunk: "first chunk\n", kind: "grade_log")
      JobLog.append!(run: grade_run, chunk: "second chunk\n", kind: "grade_log")

      get "/api/v1/app/jobs/#{job.id}/runs/#{grade_run.id}/grade_log", params: { name: "tests" }

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include(
        "job_id" => job.id,
        "run_id" => grade_run.id,
        "name" => "tests",
        "contents" => "first chunk\nsecond chunk\n"
      )
    end

    it "falls back to the stored grader output excerpt after the workspace log is gone" do
      workflow = job.latest_workflow
      collect = workflow.steps.find_by!(kind: "grader_collect")
      collect.update!(position: collect.position + 1)
      grade_step = Step.create!(
        workflow: workflow,
        kind: "grader",
        position: collect.position - 1,
        loop_id: collect.loop_id,
        iteration: collect.iteration,
        details: {
          "name" => "tests",
          "command" => "bin/rspec",
          "output" => "stored excerpt\n"
        }
      )
      grade_run = Factories.run(job: job, step: grade_step, trigger_kind: "initial", iteration: 1, state: "succeeded")

      get "/api/v1/app/jobs/#{job.id}/runs/#{grade_run.id}/grade_log", params: { name: "tests" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["contents"]).to eq("stored excerpt\n")
    end

    it "does not advertise a grade log link for the aggregate grader_collect step" do
      workflow = job.latest_workflow
      collect = workflow.steps.find_by!(kind: "grader_collect")
      collect_run = Factories.run(job: job, step: collect, trigger_kind: "initial", iteration: collect.iteration, state: "succeeded")

      get "/api/v1/app/workflows/#{workflow.id}/detail"

      step_payload = serialized_steps(parse_body).find { |payload| payload["id"] == collect.id }
      run_payload = step_payload["runs"].find { |payload| payload["id"] == collect_run.id }
      expect(run_payload["app_grade_log_path"]).to be_nil
    end

    it "returns a JSON error when a grade log was pruned" do
      workflow = job.latest_workflow
      collect = workflow.steps.find_by!(kind: "grader_collect")
      collect.update!(position: collect.position + 1)
      grade_step = Step.create!(
        workflow: workflow,
        kind: "grader",
        position: collect.position - 1,
        loop_id: collect.loop_id,
        iteration: collect.iteration,
        details: { "name" => "tests", "command" => "bin/rspec" }
      )
      grade_run = Factories.run(job: job, step: grade_step, trigger_kind: "initial", iteration: 1, state: "failed")

      get "/api/v1/app/jobs/#{job.id}/runs/#{grade_run.id}/grade_log", params: { name: "tests" }

      expect(response).to have_http_status(:not_found)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.jobs.errors.grade_log_pruned"))
    end
  end

  it "does not expose another user's job" do
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
    other_job = Factories.job_with_run(repository: other_repo, issue_number: 99)

    get "/api/v1/app/jobs/#{other_job.id}"

    expect(response).to have_http_status(:not_found)
  end

  it "resolves a job by its human-readable slug" do
    # `job` has issue_title "Repair aqueduct", so its slug is "repair-aqueduct"
    get "/api/v1/app/jobs/#{job[:slug]}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("job", "id")).to eq(job.id)
  end

  it "returns 404 for an unknown job slug" do
    get "/api/v1/app/jobs/does-not-exist"

    expect(response).to have_http_status(:not_found)
  end

  describe "GET /api/v1/app/jobs/graph" do
    let(:job_a) { Factories.job_record(repository: repo, issue_number: 10, issue_title: "Alpha", state: "open") }
    let(:job_b) { Factories.job_record(repository: repo, issue_number: 11, issue_title: "Beta", state: "implemented") }
    let(:other_repo) { Factories.repository(user: Factories.user, owner: "other", name: "repo") }

    before { sign_in_as(user) }

    it "returns nodes and edges for all user jobs" do
      job_a
      job_b
      JobDependency.create!(job: job_b, depends_on_job: job_a, source: "manual")

      get "/api/v1/app/jobs/graph"

      expect(response).to have_http_status(:ok)
      body = parse_body
      node_ids = body["nodes"].map { |n| n["id"] }
      expect(node_ids).to include("job_#{job_a.id}", "job_#{job_b.id}")
      expect(body["edges"]).to contain_exactly(
        { "from_id" => "job_#{job_a.id}", "to_id" => "job_#{job_b.id}" }
      )
    end

    it "returns only nodes and no edges when jobs have no dependencies between them" do
      job_a
      job_b

      get "/api/v1/app/jobs/graph"

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.fetch("nodes").pluck("id")).to contain_exactly("job_#{job_a.id}", "job_#{job_b.id}")
      expect(body["edges"]).to be_empty
    end

    it "filters nodes by repository_id param" do
      job_a
      Factories.job_record(
        repository: Factories.repository(user: user, owner: "other", name: "repo2"),
        issue_title: "Other repo job",
        state: "open"
      )

      get "/api/v1/app/jobs/graph", params: { repository_id: repo.id }

      expect(response).to have_http_status(:ok)
      body = parse_body
      node_ids = body["nodes"].map { |n| n["id"] }
      expect(node_ids).to contain_exactly("job_#{job_a.id}")
    end

    it "excludes edges that cross out of the filtered set" do
      job_a
      job_b
      JobDependency.create!(job: job_b, depends_on_job: job_a, source: "manual")
      q = Filters::QueryParam.encode({ "and" => [ { "field" => "state", "op" => "is", "value" => "implemented" } ] })

      get "/api/v1/app/jobs/graph", params: { q: q }

      expect(response).to have_http_status(:ok)
      body = parse_body
      node_ids = body["nodes"].map { |n| n["id"] }
      expect(node_ids).to contain_exactly("job_#{job_b.id}")
      expect(body["edges"]).to be_empty
    end

    it "excludes jobs belonging to other users" do
      job_a
      other_user = Factories.user
      Factories.job_record(repository: Factories.repository(user: other_user, owner: "acme", name: "private"), issue_title: "Private")

      get "/api/v1/app/jobs/graph"

      body = parse_body
      node_ids = body["nodes"].map { |n| n["id"] }
      expect(node_ids).to contain_exactly("job_#{job_a.id}")
    end

    it "distinguishes merged and unexplained closed graph nodes" do
      job_a.update_columns(state: "closed", closure_reason: "pr_merged")
      job_b.update_columns(state: "closed", closure_reason: nil)

      get "/api/v1/app/jobs/graph"

      statuses = parse_body.fetch("nodes").index_by { |node| node["id"] }
      expect(statuses.dig("job_#{job_a.id}", "work_status", "outcome")).to eq("merged")
      expect(statuses.dig("job_#{job_b.id}", "work_status", "outcome")).to eq("neutral")
    end

    it "includes derivable navigation fields without duplicating labels and URLs" do
      job_a

      get "/api/v1/app/jobs/graph"

      node = parse_body["nodes"].first
      expect(node).to include(
        "id" => "job_#{job_a.id}",
        "kind" => "job",
        "state" => "open",
        "slug" => job_a.slug,
        "title" => "Alpha",
        "epic_id" => nil,
        "is_focal" => false
      )
      expect(node).not_to include("label", "url")
    end

    it "filters graph nodes by smart_folder_id" do
      job_a
      job_b
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Only implemented jobs",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "implemented" } ] }
      )

      get "/api/v1/app/jobs/graph", params: { smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      body = parse_body
      node_ids = body["nodes"].map { |n| n["id"] }
      expect(node_ids).to contain_exactly("job_#{job_b.id}")
    end

    it "ignores a smart_folder_id belonging to another user" do
      job_a
      job_b
      other_user = Factories.user
      folder = SmartFolder.create!(
        user: other_user,
        subject_type: "job",
        name: "Private folder",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "open" } ] }
      )

      get "/api/v1/app/jobs/graph", params: { smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      node_ids = parse_body["nodes"].map { |n| n["id"] }
      expect(node_ids).to contain_exactly("job_#{job_a.id}", "job_#{job_b.id}")
    end

    it "applies a q param as a base64-encoded AST filter tree" do
      job_a
      job_b
      q = Filters::QueryParam.encode({ "and" => [ { "field" => "state", "op" => "is_not", "value" => "implemented" } ] })

      get "/api/v1/app/jobs/graph", params: { q: q }

      node_ids = parse_body["nodes"].map { |n| n["id"] }
      expect(node_ids).to contain_exactly("job_#{job_a.id}")
    end

    it "suppresses smart folder filter when q filter is active" do
      job_a
      job_b
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Implemented only",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "implemented" } ] }
      )
      q = Filters::QueryParam.encode({ "and" => [ { "field" => "state", "op" => "is_not", "value" => "implemented" } ] })

      get "/api/v1/app/jobs/graph", params: { smart_folder_id: folder.id, q: q }

      node_ids = parse_body["nodes"].map { |n| n["id"] }
      expect(node_ids).to contain_exactly("job_#{job_a.id}")
    end
  end
end
