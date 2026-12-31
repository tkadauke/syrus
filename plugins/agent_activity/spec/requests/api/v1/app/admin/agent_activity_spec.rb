require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/agent_activity", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:member) { Factories.user(admin: false) }
  let_it_be(:repository) { Factories.repository(user: Factories.user) }

  def parse_body = JSON.parse(response.body)

  def capture_sql
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      queries << payload[:sql] unless payload[:name].to_s.match?(/\ASCHEMA|TRANSACTION\z/)
    end
    yield
    queries
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  def agent_activity_job_with_run(**attrs)
    job = Factories.job_with_run(**attrs)
    record_agent_process(job.runs.last)
    job
  end

  def record_agent_process(run)
    agent = Agent.find_or_create_for!(run)
    SpawnedProcess.create!(
      agent: agent,
      run: run,
      workflow: run.workflow,
      kind: "agent",
      command: "codex exec",
      hostname: "spec-host",
      started_at: run.started_at || run.created_at,
      finished_at: run.state == "running" ? nil : (run.finished_at || run.updated_at),
      outcome: run.state == "running" ? nil : run.state
    )
  end

  def record_chat_process(chat)
    agent = Agent.find_or_create_for!(chat)
    SpawnedProcess.create!(
      agent: agent,
      chat_session: chat,
      kind: "agent",
      command: "codex exec",
      hostname: "spec-host",
      started_at: 1.minute.ago,
      finished_at: nil,
      outcome: nil
    )
  end

  describe "GET /sessions" do
    describe "SmartFolder/FilterBar conformance" do
      let!(:contract_running) do
        agent_activity_job_with_run(repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "running", started_at: 2.minutes.ago })
      end
      let!(:contract_failed) do
        agent_activity_job_with_run(repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "failed", started_at: 4.minutes.ago, finished_at: 3.minutes.ago })
      end
      let(:smart_folder_contract_subject) { AgentActivity::SmartFolders::SUBJECT }
      let(:smart_folder_contract_folder) do
        SmartFolder.ensure_builtins_for_subject!(smart_folder_contract_subject)
        SmartFolder.builtins(smart_folder_contract_subject).find_by!(name: "Running")
      end
      let(:smart_folder_contract_seed_filter) { Filters::SmartFolderResolution.preset_tree("agent_activity_running") }
      let(:smart_folder_contract_seed_ids) { [ contract_running.id ] }
      let(:smart_folder_contract_replacement_filter) { { "and" => [ { "field" => "status", "op" => "is", "value" => "failed" } ] } }
      let(:smart_folder_contract_replacement_ids) { [ contract_failed.id ] }
      let(:smart_folder_contract_unfiltered_ids) { [ contract_running.id, contract_failed.id ] }
      let(:smart_folder_contract_request) { ->(params) { get "/api/v1/app/admin/agent_activity/sessions", params: params } }
      let(:smart_folder_contract_body) { parse_body }
      let(:smart_folder_contract_result_ids) { smart_folder_contract_body.fetch("sessions").map { |row| row.dig("job", "id") } }

      before { sign_in_as(admin) }

      include_examples "a SmartFolder-backed FilterBar endpoint", contract_surface: :admin
    end

    it "rejects non-admins" do
      sign_in_as(member)

      get "/api/v1/app/admin/agent_activity/sessions"

      expect(response).to have_http_status(:forbidden)
    end

    it "returns sessions across every repository, not just ones the admin belongs to" do
      sign_in_as(admin)
      job = agent_activity_job_with_run(
        repository: repository,
        run_attrs: { state: "running", started_at: 2.minutes.ago }
      )

      get "/api/v1/app/admin/agent_activity/sessions"

      expect(response).to have_http_status(:ok)
      job_ids = parse_body.fetch("sessions").map { |row| row.dig("job", "id") }
      expect(job_ids).to include(job.id)
    end

    it "does not count the full admin-wide run relation for the default feed" do
      sign_in_as(admin)
      agent_activity_job_with_run(repository: repository, run_attrs: { state: "running", started_at: 2.minutes.ago })

      queries = capture_sql do
        get "/api/v1/app/admin/agent_activity/sessions"
      end

      expect(response).to have_http_status(:ok)
      broad_run_counts = queries.select do |sql|
        normalized = sql.squish.downcase
        normalized.include?("count(") &&
          normalized.include?("from \"runs\"") &&
          !normalized.match?(/"runs"\."state"\s*=\s*(?:\?|'.*?')/)
      end
      expect(broad_run_counts).to be_empty
    end

    it "gives each session an admin-scoped transcript_path" do
      sign_in_as(admin)
      job = agent_activity_job_with_run(repository: repository, run_attrs: { state: "running", started_at: 1.minute.ago })
      run = job.runs.last

      get "/api/v1/app/admin/agent_activity/sessions"

      row = parse_body.fetch("sessions").first
      expect(row.fetch("transcript_path")).to eq("/api/v1/app/admin/agent_activity/sessions/#{run.id}/artifacts")
    end

    it "deep-links the admin's chat-backed sessions to the live chat instead of run artifacts" do
      sign_in_as(admin)
      chat = ChatSession.create!(user: admin, repository: Factories.repository(user: admin), mode: "coding")
      record_chat_process(chat)

      get "/api/v1/app/admin/agent_activity/sessions"

      row = parse_body.fetch("sessions").first
      expect(row.fetch("transcript_path")).to be_nil
      expect(row.fetch("chat_path")).to eq("/chats/#{chat.id}")
    end

    it "returns SmartFolder navigation for the admin-wide feed" do
      sign_in_as(admin)
      running_job = agent_activity_job_with_run(repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "running", started_at: 2.minutes.ago })
      agent_activity_job_with_run(repository: repository, step_attrs: { kind: "respond" }, run_attrs: { state: "failed", started_at: 5.minutes.ago, finished_at: 4.minutes.ago })

      get "/api/v1/app/admin/agent_activity/sessions"

      expect(response).to have_http_status(:ok)
      running_folder = SmartFolder.builtins(AgentActivity::SmartFolders::SUBJECT).find_by!(name: "Running")
      expect(parse_body.fetch("active_smart_folder_id")).to eq(running_folder.id)
      expect(parse_body.fetch("sessions").map { |row| row.dig("job", "id") }).to eq([ running_job.id ])
      folders = parse_body.fetch("smart_folders")
      expect(folders.map { |folder| folder.fetch("name") }).to include("All", "Running", "Failed")
      expect(folders.find { |folder| folder.fetch("name") == "Running" }).to include(
        "subject_type" => "agent_session",
        "count" => 1,
        "path" => a_string_matching(%r{\A/admin/agent_activity\?smart_folder_id=\d+\z})
      )
    end

    it "returns all sessions when the SmartFolder parameter is explicitly blank" do
      sign_in_as(admin)
      running_job = agent_activity_job_with_run(repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "running", started_at: 2.minutes.ago })
      failed_job = agent_activity_job_with_run(repository: repository, step_attrs: { kind: "respond" }, run_attrs: { state: "failed", started_at: 5.minutes.ago, finished_at: 4.minutes.ago })

      get "/api/v1/app/admin/agent_activity/sessions", params: { smart_folder_id: "" }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("active_smart_folder_id")).to be_nil
      expect(parse_body.fetch("sessions").map { |row| row.dig("job", "id") }).to eq([ running_job.id, failed_job.id ])
    end

    # FilterBar seeds its editable draft chip list from the server's
    # already-merged `filter`, so a chip-bar Add/Edit resends whatever the
    # SmartFolder already contributed alongside the user's own change. If the
    # backend re-ANDs the SmartFolder's saved filter back in on top of that,
    # each action reproduces a distinct symptom: Add duplicates the folder's
    # chip, Edit leaves the pre-edit value alongside the new one, and Remove
    # (below) resurrects the "removed" chip. See AgentActivity::Filter and
    # Filters::BaseFilter.smart_folder_floor.
    it "adds a chip via the FilterBar without duplicating the active SmartFolder's own chip" do
      sign_in_as(admin)
      running_implement = agent_activity_job_with_run(
        repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "running", started_at: 2.minutes.ago }
      )
      agent_activity_job_with_run(repository: repository, step_attrs: { kind: "summarize" }, run_attrs: { state: "running", started_at: 3.minutes.ago })
      agent_activity_job_with_run(repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "failed", started_at: 4.minutes.ago, finished_at: 3.minutes.ago })
      SmartFolder.ensure_builtins_for_subject!(AgentActivity::SmartFolders::SUBJECT)
      running_folder = SmartFolder.builtins(AgentActivity::SmartFolders::SUBJECT).find_by!(name: "Running")
      q = Filters::QueryParam.encode(
        "and" => [
          { "field" => "status", "op" => "is", "value" => "running" },
          { "field" => "step_kind", "op" => "is_one_of", "value" => [ "implement" ] }
        ]
      )

      get "/api/v1/app/admin/agent_activity/sessions", params: { smart_folder_id: running_folder.id, q: q }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("active_smart_folder_id")).to eq(running_folder.id)
      job_ids = parse_body.fetch("sessions").map { |row| row.dig("job", "id") }
      expect(job_ids).to eq([ running_implement.id ])
      expect(parse_body.fetch("filter")).to eq(
        "and" => [
          { "field" => "status", "op" => "is", "value" => "running" },
          { "field" => "step_kind", "op" => "is_one_of", "value" => [ "implement" ] }
        ]
      )
    end

    it "edits the active SmartFolder's own chip via the FilterBar without leaving the old value behind" do
      sign_in_as(admin)
      failed_implement = agent_activity_job_with_run(
        repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "failed", started_at: 4.minutes.ago, finished_at: 3.minutes.ago }
      )
      agent_activity_job_with_run(repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "running", started_at: 2.minutes.ago })
      SmartFolder.ensure_builtins_for_subject!(AgentActivity::SmartFolders::SUBJECT)
      running_folder = SmartFolder.builtins(AgentActivity::SmartFolders::SUBJECT).find_by!(name: "Running")
      q = Filters::QueryParam.encode("and" => [ { "field" => "status", "op" => "is", "value" => "failed" } ])

      get "/api/v1/app/admin/agent_activity/sessions", params: { smart_folder_id: running_folder.id, q: q }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("filter")).to eq(
        "and" => [ { "field" => "status", "op" => "is", "value" => "failed" } ]
      )
      job_ids = parse_body.fetch("sessions").map { |row| row.dig("job", "id") }
      expect(job_ids).to eq([ failed_implement.id ])
    end

    it "removes the SmartFolder's last chip via the FilterBar without the removed chip reappearing" do
      sign_in_as(admin)
      running_job = agent_activity_job_with_run(repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "running", started_at: 2.minutes.ago })
      failed_job = agent_activity_job_with_run(repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "failed", started_at: 4.minutes.ago, finished_at: 3.minutes.ago })
      SmartFolder.ensure_builtins_for_subject!(AgentActivity::SmartFolders::SUBJECT)
      running_folder = SmartFolder.builtins(AgentActivity::SmartFolders::SUBJECT).find_by!(name: "Running")
      # Clearing the chip bar's only chip while a SmartFolder is selected
      # sends an explicit empty q= (rather than omitting it), so the backend
      # can tell "the chip bar was just emptied" apart from "the chip bar was
      # never touched".
      q = Filters::QueryParam.encode("and" => [])

      get "/api/v1/app/admin/agent_activity/sessions", params: { smart_folder_id: running_folder.id, q: q }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("active_smart_folder_id")).to eq(running_folder.id)
      expect(parse_body.fetch("filter")).to eq("and" => [])
      job_ids = parse_body.fetch("sessions").map { |row| row.dig("job", "id") }
      expect(job_ids).to contain_exactly(running_job.id, failed_job.id)
    end
  end

  describe "GET /sessions/:run_id/artifacts" do
    it "rejects non-admins" do
      sign_in_as(member)

      get "/api/v1/app/admin/agent_activity/sessions/1/artifacts"

      expect(response).to have_http_status(:forbidden)
    end

    it "returns the transcript logs for a Run on a repository the admin doesn't otherwise belong to" do
      sign_in_as(admin)
      job = agent_activity_job_with_run(repository: repository, run_attrs: { state: "succeeded" })
      run = job.runs.last
      run.job_logs.create!(sequence: 1, kind: "assistant_text", chunk: "Looked at the aqueducts.")

      get "/api/v1/app/admin/agent_activity/sessions/#{run.id}/artifacts"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("job_id")).to eq(job.id)
      expect(parse_body).not_to include("agent_diff", "step_agent_diff")
      expect(parse_body.fetch("logs").map { |l| l["chunk"] }).to eq([ "Looked at the aqueducts." ])
    end

    it "invalidates the transcript ETag for state-only changes" do
      sign_in_as(admin)
      run = agent_activity_job_with_run(repository: repository, run_attrs: { state: "running" }).runs.last
      run.job_logs.create!(sequence: 0, kind: "assistant_text", chunk: "Still working.")

      get "/api/v1/app/admin/agent_activity/sessions/#{run.id}/artifacts"
      etag = response.headers.fetch("ETag")
      run.update_columns(state: "succeeded", updated_at: 1.second.from_now)

      get "/api/v1/app/admin/agent_activity/sessions/#{run.id}/artifacts", headers: { "If-None-Match" => etag }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("run_state")).to eq("succeeded")
    end

    it "404s for an unknown run" do
      sign_in_as(admin)

      get "/api/v1/app/admin/agent_activity/sessions/-1/artifacts"

      expect(response).to have_http_status(:not_found)
    end
  end
end
