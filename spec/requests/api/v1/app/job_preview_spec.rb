require "rails_helper"

RSpec.describe "App API job preview", type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:job) { Factories.job_record(repository: repo, issue_number: 42) }

  before { sign_in_as(user) }

  def parse_body = JSON.parse(response.body)
  def preview_path(job_record) = "/api/v1/app/jobs/#{job_record.id}/preview"
  def preview_logs_path(job_record) = "/api/v1/app/jobs/#{job_record.id}/preview/logs"

  def stub_root_preview
    stub_repository_content(repo, files: { ".syrus.yml" => "project:\n  id: repo\n  label: Repository\npreview:\n  start: bin/server\n" })
  end

  def stub_preview_projects(paths)
    job.update!(branch_name: "feature")
    stub_repository_content(repo, files: {
      "apps/web/.syrus.yml" => "project:\n  id: web\n  label: Web\npreview:\n  start: npm run dev\n",
      "apps/admin/.syrus.yml" => "project:\n  id: admin\n  label: Admin\npreview:\n  start: npm run dev\n"
    })
    stub_repository_changes(repo, head: job.branch_name, paths: paths)
  end

  def create_preview_env(job_record, **attrs)
    PreviewEnvironment.create!({ job: job_record, state: "starting" }.merge(attrs))
  end

  describe "GET /api/v1/app/jobs/:job_id/preview" do
    it "returns null preview when none exists" do
      get preview_path(job), as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("preview" => nil)
      expect(parse_body).to have_key("preview_projects")
    end

    it "omits the static project list with projects=0 and answers an unchanged poll with 304" do
      create_preview_env(job, state: "running", expires_at: 10.minutes.from_now)

      get preview_path(job), params: { projects: "0" }, as: :json
      expect(response).to have_http_status(:ok)
      expect(parse_body).not_to have_key("preview_projects")
      expect(parse_body).not_to have_key("unavailable_reason")

      etag = response.headers["ETag"]
      get preview_path(job), params: { projects: "0" }, headers: { "If-None-Match" => etag }, as: :json
      expect(response).to have_http_status(:not_modified)
    end

    it "returns the most recent preview environment" do
      env = create_preview_env(job, state: "running",
                                expires_at: 10.minutes.from_now,
                                last_activity_at: Time.current)

      get preview_path(job), as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body["preview"]).to include(
        "id" => env.id,
        "state" => "running",
        "error_message" => nil,
        "project_id" => nil,
        "project_label" => nil
      )
    end

    it "includes the preview URL when running" do
      env = create_preview_env(job, state: "running", expires_at: 10.minutes.from_now)

      get preview_path(job), as: :json

      uri = URI.parse(parse_body.dig("preview", "url"))
      expect("#{uri.scheme}://#{uri.host}").to match(/http:\/\/preview-#{env.id}\./)
      expect(PreviewEnvironment::AccessToken.preview_environment_id_for(Rack::Utils.parse_query(uri.query).fetch("token"))).to eq(env.id)
    end

    it "omits the URL when not running" do
      create_preview_env(job, state: "starting")

      get preview_path(job), as: :json

      expect(parse_body.dig("preview", "url")).to be_nil
    end

    it "returns the error_message for failed environments" do
      create_preview_env(job, state: "failed", error_message: "No preview provider found.")

      get preview_path(job), as: :json

      expect(parse_body.dig("preview", "error_message")).to eq("No preview provider found.")
      expect(parse_body.dig("preview", "error_reason")).to be_nil
    end

    it "returns the error_reason for failures diagnosed as not reachable" do
      create_preview_env(job, state: "failed",
                          error_message: "preview process is healthy on 127.0.0.1:28009 but is not reachable at preview:28009; configure the preview start command to bind to 0.0.0.0",
                          error_reason: "not_reachable")

      get preview_path(job), as: :json

      expect(parse_body.dig("preview", "error_reason")).to eq("not_reachable")
    end

    it "does not expose another user's job" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user)
      other_job = Factories.job_record(repository: other_repo)

      get preview_path(other_job), as: :json

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "POST /api/v1/app/jobs/:job_id/preview" do
    it "creates a preview environment in starting state for an implemented job" do
      job.update_columns(state: "implemented")
      stub_root_preview

      expect {
        post preview_path(job), as: :json
      }.to change { job.preview_environments.count }.by(1)

      expect(response).to have_http_status(:created)
      expect(parse_body["preview"]).to include("state" => "starting")
      expect(parse_body["preview"]).to include("project_id" => "repo", "project_label" => "Repository")
      expect(parse_body["message"]).to eq(I18n.t("api.preview.starting"))
    end

    it "requires a project choice when multiple affected preview projects exist" do
      job.update_columns(state: "implemented")
      stub_preview_projects(%w[apps/web/index.tsx apps/admin/index.tsx])

      expect {
        post preview_path(job), as: :json
      }.not_to change { job.preview_environments.count }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("preview_project_required")
    end

    it "creates a preview environment for the selected affected preview project" do
      job.update_columns(state: "implemented")
      stub_preview_projects(%w[apps/web/index.tsx apps/admin/index.tsx])

      expect {
        post preview_path(job), params: { project_id: "admin" }, as: :json
      }.to change { job.preview_environments.count }.by(1)

      expect(response).to have_http_status(:created)
      expect(job.preview_environments.last.project_id).to eq("admin")
      expect(parse_body["preview"]).to include("project_id" => "admin", "project_label" => "Admin")
    end

    it "explains when no affected project has a preview" do
      job.update_columns(state: "implemented")
      stub_preview_projects([ "docs/readme.md" ])

      post preview_path(job), as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("preview_unavailable")
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_preview.no_affected_preview_project"))
    end

    it "creates a preview environment for an approved job" do
      job.update_columns(state: "approved")
      stub_root_preview

      expect {
        post preview_path(job), as: :json
      }.to change { job.preview_environments.count }.by(1)

      expect(response).to have_http_status(:created)
    end

    it "creates a preview environment for a landing job" do
      job.update_columns(state: "landing")
      stub_root_preview

      expect {
        post preview_path(job), as: :json
      }.to change { job.preview_environments.count }.by(1)

      expect(response).to have_http_status(:created)
    end

    it "rejects jobs that are not implemented, approved, or landing" do
      job.update_columns(state: "open")

      expect {
        post preview_path(job), as: :json
      }.not_to change { job.preview_environments.count }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_preview.not_previewable"))
    end

    it "creates a preview environment for a closed job that landed with a merged commit sha" do
      job.update_columns(state: "closed", landed_sha: "abc123")
      stub_root_preview

      expect {
        post preview_path(job), as: :json
      }.to change { job.preview_environments.count }.by(1)

      expect(response).to have_http_status(:created)
    end

    it "rejects a closed job with no merged commit sha" do
      job.update_columns(state: "closed", landed_sha: nil)

      expect {
        post preview_path(job), as: :json
      }.not_to change { job.preview_environments.count }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
    end

    it "rejects creation when an active preview already exists" do
      create_preview_env(job, state: "running", expires_at: 10.minutes.from_now)
      job.update_columns(state: "implemented")

      expect {
        post preview_path(job), as: :json
      }.not_to change { job.preview_environments.count }

      expect(response).to have_http_status(:conflict)
      expect(parse_body.dig("error", "code")).to eq("conflict")
    end

    it "returns conflict when a concurrent preview insert wins the active-owner race" do
      job.update_columns(state: "implemented")
      stub_root_preview
      allow(PreviewEnvironment.connection).to receive(:exec_insert).and_wrap_original do |insert, sql, *args, **kwargs|
        raise ActiveRecord::RecordNotUnique if sql.to_s.include?("preview_environments")

        insert.call(sql, *args, **kwargs)
      end

      expect {
        post preview_path(job), as: :json
      }.not_to change { job.preview_environments.count }

      expect(response).to have_http_status(:conflict)
      expect(parse_body.dig("error", "code")).to eq("conflict")
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_preview.already_active"))
    end

    it "allows creation after the previous preview has stopped" do
      create_preview_env(job, state: "stopped")
      job.update_columns(state: "implemented")
      stub_root_preview

      expect {
        post preview_path(job), as: :json
      }.to change { job.preview_environments.count }.by(1)

      expect(response).to have_http_status(:created)
    end

    it "does not expose another user's job" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user)
      other_job = Factories.job_record(repository: other_repo)

      post preview_path(other_job), as: :json

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "GET /api/v1/app/jobs/:job_id/preview/logs" do
    def stub_control_endpoint(env, lines:, status: 200, body: nil)
      stub_request(:get, "http://10.0.0.5:#{PreviewControlServer::PORT}/environments/#{env.id}/logs?lines=#{lines}")
        .to_return(status: status, headers: { "Content-Type" => "application/json" }, body: body || "{}")
    end

    it "returns tailed preview logs fetched through the preview control endpoint" do
      env = create_preview_env(job, state: "running", internal_host: "10.0.0.5", expires_at: 10.minutes.from_now)
      stub = stub_control_endpoint(env, lines: "2", body: {
        logs: [ { path: "log/development.log", content: "second\nthird", missing: false } ]
      }.to_json)

      get "#{preview_logs_path(job)}?lines=2", as: :json

      expect(stub).to have_been_requested
      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("preview", "state")).to eq("running")
      expect(parse_body["logs"]).to include(
        a_hash_including("path" => "log/development.log", "content" => "second\nthird", "missing" => false)
      )
    end

    it "forwards the since cursor and answers an unchanged logs poll with 304" do
      env = create_preview_env(job, state: "running", internal_host: "10.0.0.5", expires_at: 10.minutes.from_now)
      since = { "log/development.log" => 12 }.to_json
      stub = stub_request(:get, "http://10.0.0.5:#{PreviewControlServer::PORT}/environments/#{env.id}/logs")
        .with(query: { lines: PreviewLogReader::DEFAULT_LINES, since: since })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: {
          logs: [ { path: "log/development.log", content: "", missing: false, size: 12, incremental: true } ]
        }.to_json)

      get preview_logs_path(job), params: { since: since }, as: :json
      expect(stub).to have_been_requested
      expect(parse_body["logs"]).to include(a_hash_including("size" => 12, "incremental" => true))

      get preview_logs_path(job), params: { since: since }, headers: { "If-None-Match" => response.headers["ETag"] }, as: :json
      expect(response).to have_http_status(:not_modified)
    end

    it "clamps requested log lines before calling the preview control endpoint" do
      env = create_preview_env(job, state: "running", internal_host: "10.0.0.5", expires_at: 10.minutes.from_now)
      stub = stub_control_endpoint(env, lines: PreviewLogReader::MAX_LINES, body: { logs: [] }.to_json)

      get "#{preview_logs_path(job)}?lines=#{PreviewLogReader::MAX_LINES + 1}", as: :json

      expect(stub).to have_been_requested
      expect(response).to have_http_status(:ok)
    end

    it "returns service_unavailable when the preview control endpoint is unreachable" do
      env = create_preview_env(job, state: "running", internal_host: "10.0.0.5", expires_at: 10.minutes.from_now)
      stub_request(:get, "http://10.0.0.5:#{PreviewControlServer::PORT}/environments/#{env.id}/logs?lines=120")
        .to_timeout

      get preview_logs_path(job), as: :json

      expect(response).to have_http_status(:service_unavailable)
      expect(parse_body.dig("error", "code")).to eq("preview_logs_unavailable")
    end

    it "returns service_unavailable when the environment has no internal host recorded yet" do
      create_preview_env(job, state: "starting")

      get preview_logs_path(job), as: :json

      expect(response).to have_http_status(:service_unavailable)
      expect(parse_body.dig("error", "code")).to eq("preview_logs_unavailable")
    end

    it "returns not_found when no preview environment exists" do
      get preview_logs_path(job), as: :json

      expect(response).to have_http_status(:not_found)
      expect(parse_body.dig("error", "code")).to eq("not_found")
    end

    it "does not expose another user's preview logs" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user)
      other_job = Factories.job_record(repository: other_repo)
      create_preview_env(other_job, state: "running", internal_host: "10.0.0.5")

      get preview_logs_path(other_job), as: :json

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "DELETE /api/v1/app/jobs/:job_id/preview" do
    it "transitions a running preview to stopping" do
      env = create_preview_env(job, state: "running", expires_at: 10.minutes.from_now)

      delete preview_path(job), as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body["preview"]).to include("state" => "stopping")
      expect(parse_body["message"]).to eq(I18n.t("api.preview.stopping"))
      expect(env.reload.state).to eq("stopping")
    end

    it "transitions a starting preview to stopping" do
      env = create_preview_env(job, state: "starting")

      delete preview_path(job), as: :json

      expect(response).to have_http_status(:ok)
      expect(env.reload.state).to eq("stopping")
    end

    it "returns not_found when no active preview exists" do
      create_preview_env(job, state: "stopped")

      delete preview_path(job), as: :json

      expect(response).to have_http_status(:not_found)
      expect(parse_body.dig("error", "code")).to eq("not_found")
    end

    it "returns not_found when no preview exists at all" do
      delete preview_path(job), as: :json

      expect(response).to have_http_status(:not_found)
    end

    it "does not expose another user's job" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user)
      other_job = Factories.job_record(repository: other_repo)

      delete preview_path(other_job), as: :json

      expect(response).to have_http_status(:not_found)
    end
  end
end
