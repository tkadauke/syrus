require "rails_helper"

RSpec.describe "API: /api/v1/app/agent_activity", type: :request do
  let_it_be(:operator) { Factories.user(admin: false) }
  let_it_be(:repository) { Factories.repository(user: operator) }

  def parse_body = JSON.parse(response.body)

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
      let(:smart_folder_contract_request) { ->(params) { get "/api/v1/app/agent_activity/sessions", params: params } }
      let(:smart_folder_contract_body) { parse_body }
      let(:smart_folder_contract_result_ids) { smart_folder_contract_body.fetch("sessions").map { |row| row.dig("job", "id") } }

      before { sign_in_as(operator) }

      include_examples "a SmartFolder-backed FilterBar endpoint", contract_surface: :operator
    end

    it "requires authentication" do
      get "/api/v1/app/agent_activity/sessions"

      expect(response).to have_http_status(:unauthorized)
    end

    it "returns sessions scoped to the operator's own repositories" do
      sign_in_as(operator)
      job = agent_activity_job_with_run(
        repository: repository,
        issue_title: "Fix the aqueducts",
        step_attrs: { kind: "implement" },
        run_attrs: { state: "running", agent_provider: "claude", started_at: 2.minutes.ago }
      )
      other_job = agent_activity_job_with_run(
        repository: Factories.repository,
        run_attrs: { state: "running", started_at: 2.minutes.ago }
      )

      get "/api/v1/app/agent_activity/sessions"

      expect(response).to have_http_status(:ok)
      job_ids = parse_body.fetch("sessions").map { |row| row.dig("job", "id") }
      expect(job_ids).to include(job.id)
      expect(job_ids).not_to include(other_job.id)
      expect(parse_body.fetch("running_count")).to eq(1)
    end

    it "separates static chrome from the polling rows payload and supports conditional rows" do
      # A running row's duration_seconds follows the clock, so freeze it to keep
      # the two ETag requests from straddling a second boundary.
      freeze_time
      sign_in_as(operator)
      agent_activity_job_with_run(repository: repository, run_attrs: { state: "running", started_at: 2.minutes.ago })

      get "/api/v1/app/agent_activity/sessions", params: { section: "chrome" }
      expect(parse_body).to include("filter", "filter_schema", "smart_folders")
      expect(parse_body).not_to include("sessions", "running_count")

      get "/api/v1/app/agent_activity/sessions", params: { section: "rows" }
      expect(parse_body).to include("sessions", "running_count")
      expect(parse_body).not_to include("filter", "filter_schema", "smart_folders")
      etag = response.headers.fetch("ETag")

      get "/api/v1/app/agent_activity/sessions", params: { section: "rows" }, headers: { "If-None-Match" => etag }
      expect(response).to have_http_status(:not_modified)
    end

    it "paginates all matching sessions when the SmartFolder parameter is explicitly blank" do
      sign_in_as(operator)
      21.times do |n|
        agent_activity_job_with_run(
          repository: repository,
          issue_number: n + 1,
          step_attrs: { kind: "implement" },
          run_attrs: { state: "succeeded", started_at: (n + 1).minutes.ago, finished_at: n.minutes.ago }
        )
      end

      get "/api/v1/app/agent_activity/sessions", params: { smart_folder_id: "" }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("sessions").size).to eq(20)
      expect(parse_body.fetch("total")).to eq(21)
      expect(parse_body.fetch("per")).to eq(20)
    end

    it "excludes Runs whose step is not agentic" do
      sign_in_as(operator)
      agent_activity_job_with_run(
        repository: repository,
        step_attrs: { kind: "prepare" },
        run_attrs: { state: "running", started_at: 1.minute.ago }
      )

      get "/api/v1/app/agent_activity/sessions"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("sessions")).to be_empty
    end

    it "filters by step_kind via the shared FilterBar query tree" do
      sign_in_as(operator)
      implement_job = agent_activity_job_with_run(
        repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "running", started_at: 2.minutes.ago }
      )
      agent_activity_job_with_run(
        repository: repository, step_attrs: { kind: "summarize" }, run_attrs: { state: "succeeded", started_at: 5.minutes.ago, finished_at: 4.minutes.ago }
      )

      q = Filters::QueryParam.encode("and" => [ { "field" => "step_kind", "op" => "is_one_of", "value" => [ "implement" ] } ])
      get "/api/v1/app/agent_activity/sessions", params: { q: q }

      expect(response).to have_http_status(:ok)
      job_ids = parse_body.fetch("sessions").map { |row| row.dig("job", "id") }
      expect(job_ids).to eq([ implement_job.id ])
    end

    it "returns SmartFolder navigation for the operator-scoped feed" do
      sign_in_as(operator)
      running_job = agent_activity_job_with_run(repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "running", started_at: 2.minutes.ago })
      agent_activity_job_with_run(repository: repository, step_attrs: { kind: "respond" }, run_attrs: { state: "failed", started_at: 5.minutes.ago, finished_at: 4.minutes.ago })

      get "/api/v1/app/agent_activity/sessions"

      expect(response).to have_http_status(:ok)
      running_folder = SmartFolder.builtins(AgentActivity::SmartFolders::SUBJECT).find_by!(name: "Running")
      expect(parse_body.fetch("active_smart_folder_id")).to eq(running_folder.id)
      expect(parse_body.fetch("filter")).to eq(
        Filters::SmartFolderResolution.preset_tree("agent_activity_running")
      )
      expect(parse_body.fetch("sessions").map { |row| row.dig("job", "id") }).to eq([ running_job.id ])
      folders = parse_body.fetch("smart_folders")
      expect(folders.map { |folder| folder.fetch("name") }).to include("All", "Running", "Failed")
      expect(folders.find { |folder| folder.fetch("name") == "Running" }).to include(
        "subject_type" => "agent_session",
        "count" => 1,
        "path" => a_string_matching(%r{\A/agent_activity\?smart_folder_id=\d+\z})
      )
    end

    it "marks the All SmartFolder's count as capped once the true count meets the configured cap" do
      stub_const("SmartFolder::COUNT_CAP", 1)
      sign_in_as(operator)
      agent_activity_job_with_run(repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "running", started_at: 2.minutes.ago })
      agent_activity_job_with_run(repository: repository, step_attrs: { kind: "respond" }, run_attrs: { state: "failed", started_at: 5.minutes.ago, finished_at: 4.minutes.ago })

      get "/api/v1/app/agent_activity/sessions"

      expect(response).to have_http_status(:ok)
      folders = parse_body.fetch("smart_folders")
      all_folder = folders.find { |folder| folder.fetch("name") == "All" }
      expect(all_folder).to include("count" => 1, "count_capped" => true)
    end

    it "returns all sessions when the SmartFolder parameter is explicitly blank" do
      sign_in_as(operator)
      running_job = agent_activity_job_with_run(repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "running", started_at: 2.minutes.ago })
      failed_job = agent_activity_job_with_run(repository: repository, step_attrs: { kind: "respond" }, run_attrs: { state: "failed", started_at: 5.minutes.ago, finished_at: 4.minutes.ago })

      get "/api/v1/app/agent_activity/sessions", params: { smart_folder_id: "" }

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
      sign_in_as(operator)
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

      get "/api/v1/app/agent_activity/sessions", params: { smart_folder_id: running_folder.id, q: q }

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
      sign_in_as(operator)
      failed_implement = agent_activity_job_with_run(
        repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "failed", started_at: 4.minutes.ago, finished_at: 3.minutes.ago }
      )
      agent_activity_job_with_run(repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "running", started_at: 2.minutes.ago })
      SmartFolder.ensure_builtins_for_subject!(AgentActivity::SmartFolders::SUBJECT)
      running_folder = SmartFolder.builtins(AgentActivity::SmartFolders::SUBJECT).find_by!(name: "Running")
      q = Filters::QueryParam.encode("and" => [ { "field" => "status", "op" => "is", "value" => "failed" } ])

      get "/api/v1/app/agent_activity/sessions", params: { smart_folder_id: running_folder.id, q: q }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("filter")).to eq(
        "and" => [ { "field" => "status", "op" => "is", "value" => "failed" } ]
      )
      job_ids = parse_body.fetch("sessions").map { |row| row.dig("job", "id") }
      expect(job_ids).to eq([ failed_implement.id ])
    end

    it "removes the SmartFolder's last chip via the FilterBar without the removed chip reappearing" do
      sign_in_as(operator)
      running_job = agent_activity_job_with_run(repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "running", started_at: 2.minutes.ago })
      failed_job = agent_activity_job_with_run(repository: repository, step_attrs: { kind: "implement" }, run_attrs: { state: "failed", started_at: 4.minutes.ago, finished_at: 3.minutes.ago })
      SmartFolder.ensure_builtins_for_subject!(AgentActivity::SmartFolders::SUBJECT)
      running_folder = SmartFolder.builtins(AgentActivity::SmartFolders::SUBJECT).find_by!(name: "Running")
      # Clearing the chip bar's only chip while a SmartFolder is selected
      # sends an explicit empty q= (rather than omitting it), so the backend
      # can tell "the chip bar was just emptied" apart from "the chip bar was
      # never touched".
      q = Filters::QueryParam.encode("and" => [])

      get "/api/v1/app/agent_activity/sessions", params: { smart_folder_id: running_folder.id, q: q }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("active_smart_folder_id")).to eq(running_folder.id)
      expect(parse_body.fetch("filter")).to eq("and" => [])
      job_ids = parse_body.fetch("sessions").map { |row| row.dig("job", "id") }
      expect(job_ids).to contain_exactly(running_job.id, failed_job.id)
    end

    it "includes the filter_schema the shared FilterBar renders against" do
      sign_in_as(operator)

      get "/api/v1/app/agent_activity/sessions"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("filter_schema").map { |field| field.fetch("field") }).to eq(
        %w[ smart_folder_preset repository_id job_id step_kind agent_provider status window ]
      )
      status_field = parse_body.fetch("filter_schema").find { |field| field.fetch("field") == "status" }
      expect(status_field.fetch("operators")).to include("is", "is_one_of")
    end

    it "gives each session a transcript_path scoped under the operator's own jobs route" do
      sign_in_as(operator)
      job = agent_activity_job_with_run(
        repository: repository, run_attrs: { state: "running", started_at: 1.minute.ago }
      )
      run = job.runs.last

      get "/api/v1/app/agent_activity/sessions"

      row = parse_body.fetch("sessions").first
      expect(row.fetch("transcript_path")).to eq("/api/v1/app/jobs/#{job.id}/runs/#{run.id}/artifacts")
    end

    it "deep-links chat-backed sessions to the live chat instead of run artifacts" do
      sign_in_as(operator)
      chat = ChatSession.create!(user: operator, repository: repository, mode: "coding")
      record_chat_process(chat)

      get "/api/v1/app/agent_activity/sessions"

      row = parse_body.fetch("sessions").first
      expect(row.fetch("transcript_path")).to be_nil
      expect(row.fetch("chat_path")).to eq("/chats/#{chat.id}")
    end
  end
end
