require "rails_helper"

RSpec.describe "App API dashboard commands", :ci_only, type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  before { sign_in_as(user) }

  def parse_body = JSON.parse(response.body)

  def capture_sql
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      next if payload[:name] == "SCHEMA"

      queries << payload[:sql].to_s
    end
    yield
    queries
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  def lane_item_ids(body, key)
    body.fetch("lanes").find { |lane| lane.fetch("key") == key }.fetch("items").map { |item| item.fetch("id") }
  end

  def finish_initial_work(job, provider: "claude")
    job.initial_run.update!(
      state: "succeeded",
      started_at: 2.minutes.ago,
      finished_at: 1.minute.ago,
      agent_provider: provider
    )
    job.latest_workflow.update!(state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
  end

  describe "GET /api/v1/app/dashboard" do
    describe "SmartFolder/FilterBar conformance" do
      describe "Jobs" do
        let(:first_proposer) { Factories.user(email_address: "first-proposer@example.com") }
        let(:second_proposer) { Factories.user(email_address: "second-proposer@example.com") }
        let!(:first_record) { Factories.job_record(user: user, repository: repo, proposer: first_proposer) }
        let!(:second_record) { Factories.job_record(user: user, repository: repo, proposer: second_proposer) }
        let(:smart_folder_contract_subject) { "job" }
        let(:smart_folder_contract_seed_filter) do
          { "and" => [ { "field" => "proposer", "op" => "is", "value" => first_proposer.handle } ] }
        end
        let(:smart_folder_contract_replacement_filter) do
          { "and" => [ { "field" => "proposer", "op" => "is", "value" => second_proposer.handle } ] }
        end
        let(:smart_folder_contract_folder) do
          SmartFolder.create!(
            user: user,
            subject_type: smart_folder_contract_subject,
            name: "First proposer's work",
            kind: "user_defined",
            filter: smart_folder_contract_seed_filter
          )
        end
        let(:smart_folder_contract_seed_ids) { [ first_record.id ] }
        let(:smart_folder_contract_replacement_ids) { [ second_record.id ] }
        let(:smart_folder_contract_unfiltered_ids) { [ first_record.id, second_record.id ] }
        let(:smart_folder_contract_request) do
          ->(params) { get "/api/v1/app/dashboard", params: params.merge(subject: "job", view: "list") }
        end
        let(:smart_folder_contract_body) { parse_body }
        let(:smart_folder_contract_result_ids) { smart_folder_contract_body.fetch("items").map { |row| row.fetch("id") } }

        include_examples "a SmartFolder-backed FilterBar endpoint", contract_surface: :dashboard_jobs
      end

      describe "Epics" do
        let(:first_proposer) { Factories.user(email_address: "first-epic-proposer@example.com") }
        let(:second_proposer) { Factories.user(email_address: "second-epic-proposer@example.com") }
        let!(:first_record) { Factories.epic(user: user, repository: repo, proposer: first_proposer) }
        let!(:second_record) { Factories.epic(user: user, repository: repo, proposer: second_proposer) }
        let(:smart_folder_contract_subject) { "epic" }
        let(:smart_folder_contract_seed_filter) do
          { "and" => [ { "field" => "proposer", "op" => "is", "value" => first_proposer.handle } ] }
        end
        let(:smart_folder_contract_replacement_filter) do
          { "and" => [ { "field" => "proposer", "op" => "is", "value" => second_proposer.handle } ] }
        end
        let(:smart_folder_contract_folder) do
          SmartFolder.create!(
            user: user,
            subject_type: smart_folder_contract_subject,
            name: "First epic proposer's work",
            kind: "user_defined",
            filter: smart_folder_contract_seed_filter
          )
        end
        let(:smart_folder_contract_seed_ids) { [ first_record.id ] }
        let(:smart_folder_contract_replacement_ids) { [ second_record.id ] }
        let(:smart_folder_contract_unfiltered_ids) { [ first_record.id, second_record.id ] }
        let(:smart_folder_contract_request) do
          ->(params) { get "/api/v1/app/dashboard", params: params.merge(subject: "epic", view: "list") }
        end
        let(:smart_folder_contract_body) { parse_body }
        let(:smart_folder_contract_result_ids) { smart_folder_contract_body.fetch("items").map { |row| row.fetch("id") } }

        include_examples "a SmartFolder-backed FilterBar endpoint", contract_surface: :dashboard_epics
      end
    end

    it "returns a subject-aware dashboard read payload for the current user" do
      user.update_dashboard_sort!(subject: "job", column: "title", direction: "asc")
      tag = Factories.tag(user: user, name: "aqueduct", color: "blue")
      epic = Factories.epic(user: user, repository: repo, title: "Raise the forum")
      first = Factories.job_record(repository: repo, epic: epic, issue_number: 1, issue_title: "Build aqueduct", state: "queued", pr_number: 17, owner_user: user)
      second = Factories.job_record(repository: repo, issue_number: 2, issue_title: "Chart forum", state: "running", owner_user: user)
      second_workflow = Workflow.create!(job: second, trigger_kind: "rebase", state: "running")
      chat = ChatSession.create!(user: user, repository: repo, title: "Roadmap chat")
      proposal = chat.proposals.create!(
        slug: "build-aqueduct",
        title: "Build aqueduct",
        body: "Bring water across the valley.",
        job: first,
        state: "confirmed",
        filed_at: Time.current,
        confirmed_at: Time.current
      )
      proposal_message = chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })
      first.update!(claimed_by_user: user, claimed_at: Time.zone.parse("2026-06-03 05:45:00 UTC"))
      first.tags << tag
      archived_repo = Factories.repository(user: user, owner: "acme", name: "archived", archived_at: Time.current)
      archived_job = Factories.job_record(repository: archived_repo, issue_number: 3, issue_title: "Hide archive", state: "queued")
      other_repo = Factories.repository(user: Factories.user, owner: "globex", name: "private")
      other_job = Factories.job_record(repository: other_repo, issue_number: 4, issue_title: "Hide private", state: "queued")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "kanban", scope: "mine" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body).to include(
        "subject" => "job",
        "view" => "kanban",
        "page" => 1,
        "per_page" => 25,
        "total" => 2
      )
      expect(body.dig("counts", "jobs")).to eq(2)
      expect(body["items"]).to be_empty
      kanban_items = body.fetch("lanes").flat_map { |lane| lane.fetch("items") }
      expect(kanban_items.map { |item| item.fetch("id") }).to contain_exactly(first.id, second.id)
      expect(kanban_items.find { |item| item.fetch("id") == first.id }).to include(
        "type" => "job",
        "slug" => first.slug,
        "title" => "Build aqueduct",
        "state" => "queued",
        "latest_workflow_id" => nil,
        "latest_workflow_trigger_kind" => nil,
        "latest_workflow_state" => "queued",
        "total_cost_usd" => nil,
        "workflows_count" => 0,
        "approved_at" => nil,
        "claimed_at" => "2026-06-03T05:45:00Z",
        "claimed_by_current_user" => true,
        "claimed_by_user" => include("id" => user.id, "profile_path" => "/profiles/#{user.id}"),
        "dependencies_overridden_at" => nil,
        "issue_url" => "https://github.com/acme/widgets/issues/1",
        "pr_url" => "https://github.com/acme/widgets/pull/17",
        "active_workflow_trigger_kind" => nil,
        "manual_paused" => false,
        "manual_paused_at" => nil,
        "repository" => include("slug" => "acme/widgets", "repository_path" => repository_path(repo)),
        "source_chat" => include(
          "chat_id" => chat.id,
          "proposal_id" => proposal.id,
          "message_id" => proposal_message.id,
          "path" => "/chats/#{chat.id}#message-#{proposal_message.id}",
          "label" => "Job proposal in Roadmap chat"
        ),
        "epic" => {
          "id" => epic.id,
          "number" => epic.number,
          "display_number" => epic.slug,
          "path" => epic_path(epic),
          "jobs_count" => 1,
          "landed_jobs_count" => 0
        },
        "tags" => [ include("name" => "aqueduct", "color" => "blue") ],
        "paths" => { "job_path" => job_path(first) }
      )
      expect(kanban_items.find { |item| item.fetch("id") == first.id }.fetch("retry_state")).to include(
        "classification_label" => "Unclassified",
        "state_label" => "No failure"
      )
      expect(kanban_items.find { |item| item.fetch("id") == second.id }).to include(
        "active_workflow_trigger_kind" => nil,
        "latest_workflow_id" => second_workflow.id,
        "latest_workflow_trigger_kind" => "rebase",
        "latest_workflow_state" => "running"
      )
      expect(kanban_items.map { |item| item.fetch("id") }).not_to include(archived_job.id, other_job.id)
      expect(body.dig("preferences", "sort")).to include("column" => "title", "direction" => "asc")
      expect(body["controls"]).to include(
        "views" => %w[list kanban dependencies],
        "sort_directions" => %w[asc desc],
        "columns" => {
          "required" => [
            { "key" => "checkbox", "title" => "Checkbox" },
            { "key" => "issue", "title" => "Issue" }
          ],
          "optional" => include(
            { "key" => "state", "title" => "State" },
            { "key" => "repository", "title" => "Repository" },
            { "key" => "owner", "title" => "Owner" },
            { "key" => "workflows_count", "title" => "Workflows count" }
          )
        },
        "kanban_lanes" => [
          { "key" => "backlog", "title" => "Backlog" },
          { "key" => "blocked", "title" => "Blocked" },
          { "key" => "queued", "title" => "Queued" },
          { "key" => "running", "title" => "Running" },
          { "key" => "succeeded", "title" => "Succeeded" },
          { "key" => "landing", "title" => "Landing" },
          { "key" => "failed", "title" => "Failed" }
        ]
      )
      expect(body.dig("controls", "sort_columns")).to include(
        "title", "state", "repository", "landing_queue_position", "created_at", "started_at",
        "priority", "commits_behind_base", "kind", "agent_provider", "closure_reason",
        "pr_number", "issue_number", "branch_name", "claimed_by", "claimed_at",
        "manual_pause_state", "needs_attention_reason", "workflows_count"
      )
      expect(body.dig("controls", "filter_schema")).to include(
        include("field" => "state", "label" => "State", "values" => include(include("value" => "open", "label" => "Any open"), include("value" => "backlog", "label" => "Backlog"))),
        include("field" => "repository_id", "label" => "Repository", "bucket" => "fk", "typeahead" => true)
      )
      expect(body["landing_queue"]).to eq(
        "visible" => false,
        "paused" => false,
        "toggle_path" => "/api/v1/app/dashboard/landing_pause"
      )
      expect(body["kanban_limit"]).to eq(25)
      expect(body["lanes"]).to include(
        include("key" => "queued", "title" => "Queued", "items" => include(include("id" => first.id, "title" => "Build aqueduct"))),
        include("key" => "running", "title" => "Running", "items" => include(include("id" => second.id, "title" => "Chart forum")))
      )
      expect(body.dig("paths", "dashboard_jobs_path")).to eq(dashboard_jobs_path)
      expect(body.dig("paths", "new_epic_path")).to eq(new_epic_path)
      expect(body.dig("paths", "new_job_path")).to eq(new_job_path)
    end

    it "marks jobs awaiting a triage decision as bulk acceptable" do
      uncertain = Factories.job_record(repository: repo, issue_number: 71, issue_title: "Acceptable triage")
      proposed = Factories.job_record(repository: repo, issue_number: nil, kind: "direct", issue_title: "Proposed from investigation")
      pending = Factories.job_record(repository: repo, issue_number: 72, issue_title: "Pending classifier")
      uncertain.update_columns(state: "triaging", triaging_reason: "classifier_uncertain")
      proposed.update_columns(state: "triaging", triaging_reason: "proposed_job")
      pending.update_columns(state: "triaging", triaging_reason: "classifier_pending")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list", state: "triaging" }

      expect(response).to have_http_status(:ok)
      items = parse_body.fetch("items").index_by { |item| item.fetch("id") }
      expect(items.fetch(uncertain.id).dig("bulk_actions", "accept_triage")).to eq(true)
      expect(items.fetch(proposed.id).dig("bulk_actions", "accept_triage")).to eq(true)
      expect(items.fetch(pending.id).dig("bulk_actions", "accept_triage")).to eq(false)
    end

    it "supports direct backlog state URLs" do
      backlogged = Factories.job_record(user: user, repository: repo, kind: "direct", state: "backlog", issue_number: nil, issue_title: "Backlogged dashboard card")
      infrastructure = Factories.job_record(user: user, repository: repo, kind: "main_grader", state: "backlog", issue_number: nil, issue_title: "Main grader backlog")
      Factories.job_record(user: user, repository: repo, kind: "direct", state: "queued", issue_number: nil, issue_title: "Queued card")

      get "/api/v1/app/dashboard", params: { subject: "job", state: "backlog", scope: "mine" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.fetch("filter")).to eq("and" => [
        { "field" => "state", "op" => "is", "value" => "backlog" },
        { "field" => "job_type", "op" => "is", "value" => "user" }
      ])
      expect(body.fetch("items").map { |item| item.fetch("id") }).to contain_exactly(backlogged.id)
      expect(body.fetch("items").map { |item| item.fetch("id") }).not_to include(infrastructure.id)
    end

    it "can split dashboard chrome from row data" do
      Factories.job_record(repository: repo, issue_number: 1, issue_title: "Build aqueduct", state: "queued", owner_user: user)

      get "/api/v1/app/dashboard", params: { subject: "job", section: "chrome" }

      expect(response).to have_http_status(:ok)
      chrome = parse_body
      expect(chrome).to include(
        "subject" => "job",
        "counts" => include("jobs" => 1),
        "smart_folders" => be_an(Array)
      )
      expect(chrome).not_to have_key("controls")
      expect(chrome).not_to have_key("items")
      expect(chrome).not_to have_key("lanes")
      expect(chrome).not_to have_key("total")
      expect(chrome).not_to have_key("broken_repositories")
      expect(chrome.dig("preferences")).not_to have_key("raw")
      expect(chrome.fetch("smart_folders")).to all(satisfy { |folder| !folder.key?("filter") })

      get "/api/v1/app/dashboard/controls", params: { subject: "job" }

      expect(response).to have_http_status(:ok)
      expect(response.headers.fetch("Cache-Control")).to include("private", "max-age=3600")
      expect(response.headers.fetch("ETag")).to be_present
      etag = response.headers.fetch("ETag")
      expect(parse_body).to include(
        "subject" => "job",
        "controls" => include("views" => %w[list kanban dependencies])
      )
      get "/api/v1/app/dashboard/controls", params: { subject: "job" }, headers: { "If-None-Match" => etag }
      expect(response).to have_http_status(:not_modified)

      get "/api/v1/app/dashboard", params: { subject: "job", section: "rows" }

      expect(response).to have_http_status(:ok)
      rows = parse_body
      expect(rows).to include(
        "subject" => "job",
        "total" => 1,
        "items" => contain_exactly(include("title" => "Build aqueduct")),
        "lanes" => []
      )
      expect(rows).not_to have_key("counts")
      expect(rows).not_to include("active_smart_folder_id", "filter", "preferences", "controls", "landing_queue", "ui_panels", "smart_folders")
    end

    it "does not preload chat message bodies when building source chat anchors" do
      job = Factories.job_record(repository: repo, issue_number: 1, issue_title: "Build aqueduct", state: "queued", owner_user: user)
      chat = ChatSession.create!(user: user, repository: repo, title: "Roadmap chat")
      proposal = chat.proposals.create!(
        slug: "build-aqueduct",
        title: "Build aqueduct",
        body: "Bring water across the valley.",
        job: job,
        state: "confirmed",
        filed_at: Time.current,
        confirmed_at: Time.current
      )
      chat.messages.create!(
        role: "assistant",
        proposal: proposal,
        content: { "text" => "x" * 45_000 }
      )

      queries = capture_sql do
        get "/api/v1/app/dashboard", params: { subject: "job", section: "rows" }
      end

      expect(response).to have_http_status(:ok)
      chat_message_queries = queries.grep(/FROM ["`]?chat_messages["`]?/i)
      expect(chat_message_queries).to be_present
      expect(chat_message_queries).to all(match(/["`]?chat_messages["`]?\.["`]?id["`]?/i))
      expect(chat_message_queries).to all(match(/["`]?chat_messages["`]?\.["`]?proposal_id["`]?/i))
      expect(chat_message_queries.join("\n")).not_to match(/["`]?chat_messages["`]?\.["`]?content["`]?/i)
    end

    it "marks the PR shown for a Job as external when it was not opened by Syrus" do
      own_pr_job = Factories.job_record(repository: repo, issue_number: 1, issue_title: "Own PR", state: "implemented", pr_number: 17, owner_user: user)
      external_pr_job = Job.create!(
        user: user,
        owner_user: user,
        repository: repo,
        kind: "external_pr",
        state: "implemented",
        external_pr_number: 88
      )

      get "/api/v1/app/dashboard", params: { subject: "job" }

      expect(response).to have_http_status(:ok)
      items = parse_body.fetch("items").index_by { |item| item.fetch("id") }
      expect(items.fetch(own_pr_job.id)).to include("pr_number" => 17, "pr_is_external" => false)
      expect(items.fetch(external_pr_job.id)).to include("pr_number" => 88, "pr_is_external" => true)
    end

    it "includes each job's delivery_status" do
      allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).and_call_original
      allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).with(".syrus.yml").and_return(<<~YAML)
        delivery:
          upstream_export:
            enabled: true
      YAML
      landed_job = Factories.job_record(repository: repo, issue_number: 1, state: "closed", closure_reason: "pr_merged", owner_user: user)
      JobPrLink.create!(job: landed_job, role: JobPrLink::ROLE_UPSTREAM_EXPORT, pr_number: 5, metadata: { "pr_state" => "closed" })
      unstarted_job = Factories.job_record(repository: repo, issue_number: 2, state: "implemented", owner_user: user)

      get "/api/v1/app/dashboard", params: { subject: "job" }

      expect(response).to have_http_status(:ok)
      items = parse_body.fetch("items").index_by { |item| item.fetch("id") }
      expect(items.fetch(landed_job.id)).to include("delivery_status" => "upstream_closed_without_merge")
      expect(items.fetch(unstarted_job.id)).to include("delivery_status" => "waiting_for_local_approval")
    end

    it "presents deferred auto-merge workflows as postponed dashboard state" do
      job = Factories.job_record(repository: repo, owner_user: user, issue_number: 30, issue_title: "Land after GitHub settles")
      workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "cancelled")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list", smart_folder_id: "all", scope: "mine" }

      expect(response).to have_http_status(:ok)
      job_item = parse_body.fetch("items").find { |item| item.fetch("id") == job.id }
      expect(job_item).to include(
        "latest_workflow_id" => workflow.id,
        "latest_workflow_trigger_kind" => "auto_merge",
        "latest_workflow_state" => "postponed"
      )

      get "/api/v1/app/dashboard", params: { subject: "workflow", view: "list", scope: "mine" }

      expect(response).to have_http_status(:ok)
      workflow_item = parse_body.fetch("items").find { |item| item.fetch("id") == workflow.id }
      expect(workflow_item).to include(
        "trigger_kind" => "auto_merge",
        "state" => "postponed"
      )
    end

    it "combines merged-this-week attention with a title contains filter" do
      matching = Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 31,
        issue_title: "Polish CLI checkout",
        state: "closed",
        closure_reason: "pr_merged",
        finished_at: 1.day.ago
      )
      Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 32,
        issue_title: "Polish dashboard",
        state: "closed",
        closure_reason: "pr_merged",
        finished_at: 1.day.ago
      )
      Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 33,
        issue_title: "Old CLI cleanup",
        state: "closed",
        closure_reason: "pr_merged",
        finished_at: 8.days.ago
      )
      tree = {
        "and" => [
          { "field" => "attention", "op" => "is", "value" => "merged_this_week" },
          { "field" => "title", "op" => "contains", "value" => "cli" }
        ]
      }

      get "/api/v1/app/dashboard",
          params: { subject: "job", view: "list", scope: "team", q: Filters::QueryParam.encode(tree) }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("items").map { |item| item.fetch("id") }).to eq([ matching.id ])
    end

    it "does not persist dashboard navigation during a read" do
      original_preferences = user.dashboard_preferences

      get "/api/v1/app/dashboard", params: { subject: "workflow", view: "kanban", scope: "team" }

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("subject" => "workflow", "view" => "kanban")
      expect(user.reload.dashboard_preferences).to eq(original_preferences)
    end

    it "returns ranked suggestions from recorded filter usage" do
      state_tree = {
        "and" => [
          { "field" => "state", "op" => "is", "value" => "running" }
        ]
      }
      repository_tree = {
        "and" => [
          { "field" => "repository_id", "op" => "is", "value" => repo.id.to_s }
        ]
      }

      2.times do
        Filters::Suggestions.record!(user: user, surface: "dashboard", subject: "job", tree: state_tree)
      end
      Filters::Suggestions.record!(user: user, surface: "dashboard", subject: "job", tree: repository_tree)

      get "/api/v1/app/dashboard", params: { subject: "job" }

      expect(response).to have_http_status(:ok)
      suggestions = parse_body.dig("controls", "filter_suggestions")
      expect(suggestions.map { |suggestion| suggestion.fetch("label") }).to eq([
        "State is Running",
        "Repository is acme/widgets"
      ])
      expect(suggestions.first).to include(
        "filter" => { "field" => "state", "op" => "is", "value" => "running" },
        "use_count" => 2
      )

      get "/api/v1/app/dashboard", params: { subject: "job", q: Filters::QueryParam.encode(state_tree) }

      expect(response).to have_http_status(:ok)
      active_suggestions = parse_body.dig("controls", "filter_suggestions")
      expect(active_suggestions.map { |suggestion| suggestion.fetch("label") }).not_to include("State is Running")
      expect(active_suggestions.map { |suggestion| suggestion.fetch("label") }).to include("Repository is acme/widgets")
    end

    it "does not record filter usage while rendering the dashboard" do
      tree = {
        "and" => [
          { "field" => "state", "op" => "is", "value" => "running" }
        ]
      }
      expect {
        get "/api/v1/app/dashboard", params: { subject: "job", q: Filters::QueryParam.encode(tree) }
      }.not_to change { FilterUsage.where(user: user).sum(:use_count) }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("subject")).to eq("job")
    end

    it "keeps running jobs in the running Kanban lane even when blocked diagnostics are visible" do
      user.update_dashboard_kanban_lanes!(subject: :jobs, lanes: %w[blocked queued running])
      prerequisite = Factories.job_record(repository: repo, owner_user: user, issue_number: 5, issue_title: "Finish paving", state: "queued")
      running = Factories.job_with_run(
        repository: repo,
        owner_user: user,
        issue_number: 6,
        issue_title: "Raise aqueduct",
        state: "running",
        workflow_attrs: { state: "running" },
        run_attrs: { state: "running" }
      )
      JobDependency.create!(job: running, depends_on_job: prerequisite, source: "manual", created_by_user: user)

      get "/api/v1/app/dashboard", params: { subject: "job", view: "kanban" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(lane_item_ids(body, "running")).to include(running.id)
      expect(lane_item_ids(body, "blocked")).not_to include(running.id)
    end

    it "keeps queued jobs in the queued Kanban lane when the latest workflow snapshot is stale" do
      user.update_dashboard_kanban_lanes!(subject: :jobs, lanes: %w[blocked queued running])
      queued = Factories.job_record(repository: repo, owner_user: user, issue_number: 7, issue_title: "Catalog marble", state: "queued")
      Workflow.create!(job: queued, trigger_kind: "initial", state: "running")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "kanban" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(lane_item_ids(body, "queued")).to include(queued.id)
      expect(lane_item_ids(body, "running")).not_to include(queued.id)
    end

    it "still surfaces non-running jobs with unsatisfied dependencies in the blocked Kanban lane" do
      user.update_dashboard_kanban_lanes!(subject: :jobs, lanes: %w[blocked queued running])
      prerequisite = Factories.job_record(repository: repo, owner_user: user, issue_number: 8, issue_title: "Approve quarry", state: "queued")
      blocked = Factories.job_record(repository: repo, owner_user: user, issue_number: 9, issue_title: "Lay road", state: "queued")
      JobDependency.create!(job: blocked, depends_on_job: prerequisite, source: "manual", created_by_user: user)

      get "/api/v1/app/dashboard", params: { subject: "job", view: "kanban" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(lane_item_ids(body, "blocked")).to include(blocked.id)
      expect(lane_item_ids(body, "queued")).not_to include(blocked.id)
    end

    it "surfaces unsuccessful closed jobs in the failed Kanban lane when succeeded is hidden" do
      user.update_dashboard_kanban_lanes!(subject: :jobs, lanes: %w[failed])
      cancelled = Factories.job_record(repository: repo, owner_user: user, issue_number: 12, issue_title: "Cancel survey", state: "closed", closure_reason: "cancelled")
      merged = Factories.job_record(repository: repo, owner_user: user, issue_number: 13, issue_title: "Merge road", state: "closed", closure_reason: "pr_merged")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "kanban" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      failed_lane = body.fetch("lanes").find { |lane| lane.fetch("key") == "failed" }
      expect(failed_lane).to include("count" => 1, "total_count" => 1)
      expect(lane_item_ids(body, "failed")).to eq([ cancelled.id ])
      expect(lane_item_ids(body, "failed")).not_to include(merged.id)
    end

    it "surfaces backlogged jobs in the backlog Kanban lane by default" do
      backlogged = Factories.job_record(repository: repo, owner_user: user, issue_number: 10, issue_title: "Plan arcade", state: "backlog")
      queued = Factories.job_record(repository: repo, owner_user: user, issue_number: 11, issue_title: "Catalog marble", state: "queued")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "kanban" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(lane_item_ids(body, "backlog")).to include(backlogged.id)
      expect(lane_item_ids(body, "queued")).to include(queued.id)
      expect(lane_item_ids(body, "queued")).not_to include(backlogged.id)
    end

    it "returns per-lane Kanban counts and has_more metadata for jobs" do
      user.update_dashboard_kanban_lanes!(subject: :jobs, lanes: %w[queued running])
      12.times do |index|
        Factories.job_record(repository: repo, owner_user: user, issue_number: index + 10, issue_title: "Running #{index}", state: "running", created_at: (index + 1).minutes.ago)
      end
      queued = Factories.job_record(repository: repo, owner_user: user, issue_number: 30, issue_title: "Queued", state: "queued")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "kanban", kanban_limit: 10 }

      expect(response).to have_http_status(:ok)
      body = parse_body
      running_lane = body.fetch("lanes").find { |lane| lane.fetch("key") == "running" }
      queued_lane = body.fetch("lanes").find { |lane| lane.fetch("key") == "queued" }
      expect(running_lane).to include(
        "count" => 12,
        "total_count" => 12,
        "loaded_count" => 10,
        "has_more" => true,
        "next_offset" => 10
      )
      expect(running_lane.fetch("items").size).to eq(10)
      expect(queued_lane).to include(
        "count" => 1,
        "total_count" => 1,
        "loaded_count" => 1,
        "has_more" => false,
        "next_offset" => 1
      )
      expect(lane_item_ids(body, "queued")).to eq([ queued.id ])
    end

    it "loads another non-Done Kanban lane page without changing smart folder or ownership scope" do
      other_user = Factories.user
      oldest_owned = nil
      11.times do |index|
        job = Factories.job_record(repository: repo, owner_user: user, issue_number: index + 40, issue_title: "Owned running #{index}", state: "running", created_at: (index + 1).minutes.ago)
        oldest_owned = job if index == 10
      end
      Factories.job_record(repository: repo, owner_user: other_user, issue_number: 60, issue_title: "Other running", state: "running", created_at: 20.minutes.ago)
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Running work",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "running" } ] }
      )

      get "/api/v1/app/dashboard", params: {
        subject: "job",
        view: "kanban",
        scope: "mine",
        smart_folder_id: folder.id,
        kanban_limit: 10,
        kanban_lane: "running",
        kanban_offset: 10
      }

      expect(response).to have_http_status(:ok)
      body = parse_body
      running_lane = body.fetch("lanes").find { |lane| lane.fetch("key") == "running" }
      expect(body.fetch("active_smart_folder_id")).to eq(folder.id)
      expect(body.fetch("active_smart_folder_filter")).to eq(folder.filter)
      expect(body.dig("ownership_scope", "scope")).to eq("mine")
      expect(running_lane).to include("total_count" => 11, "loaded_count" => 11, "has_more" => false, "next_offset" => 11)
      expect(running_lane.fetch("items").map { |item| item.fetch("id") }).to eq([ oldest_owned.id ])
    end

    it "marks the landing queue pause control visible when the landing smart folder is active" do
      user.update!(landing_paused: true)
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Landing queue",
        kind: "user_defined",
        filter: SmartFolder.attention_preset_filter("landing_queue")
      )

      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body["landing_queue"]).to eq(
        "visible" => true,
        "paused" => true,
        "toggle_path" => "/api/v1/app/dashboard/landing_pause",
        "entries" => []
      )
    end

    it "includes landing_paused in the health banner panel entries" do
      repo.update!(
        main_branch_health_enabled: true,
        main_branch_repair_enabled: true,
        main_branch_repair_blocks_work: true,
        grader_health: "broken",
        landing_paused: true
      )
      other = Factories.repository(user: user, owner: "acme", name: "widgets2")
      other.update!(grader_health: "broken", landing_paused: false)

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list" }

      expect(response).to have_http_status(:ok)
      panel = parse_body.fetch("banner_panels").find { |entry| entry.fetch("id") == "main_branch_health.dashboard_banner" }
      entries = panel.dig("props", "repositories")
      expect(entries.find { |r| r["id"] == repo.id }).to include(
        "landing_paused" => true,
        "main_branch_repair_blocks_work" => true,
        "repair_path" => "/api/v1/app/repositories/#{repo.id}/repair_main_branch",
        "main_branch_repair" => include(
          "can_request" => true,
          "can_spawn" => false,
          "blocked_reason" => "waiting_for_health_signals",
          "failed_jobs" => []
        )
      )
      expect(entries.find { |r| r["id"] == other.id }).to be_nil
    end

    it "omits broken main branch health when it is not configured to block work" do
      repo.update!(grader_health: "broken", landing_paused: true, main_branch_repair_blocks_work: false)

      get "/api/v1/app/dashboard", params: { subject: "job" }

      expect(response).to have_http_status(:ok)
      panel = parse_body.fetch("banner_panels").find { |entry| entry.fetch("id") == "main_branch_health.dashboard_banner" }
      entry = panel&.dig("props", "repositories")&.find { |repository| repository.fetch("id") == repo.id }
      expect(entry).to be_nil
    end

    it "includes plugin UI panels for the default Inbox smart folder" do
      repo.update_columns(untagged_open_issue_count: 3)
      other = Factories.repository(user: user, owner: "acme", name: "widgets2", untagged_open_issue_count: 2)
      Factories.repository(user: user, owner: "acme", name: "widgets3", untagged_open_issue_count: 0)

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list" }

      expect(response).to have_http_status(:ok)
      panel = parse_body.fetch("ui_panels").find { |entry| entry.fetch("id") == "github_source.untagged_issues" }
      expect(panel).to include("component" => "github_source/UntaggedIssuesBanner")
      expect(panel.dig("props", "untagged_issues", "total")).to eq(5)
      expect(panel.dig("props", "untagged_issues", "repositories")).to contain_exactly(
        { "id" => repo.id, "slug" => repo.slug, "count" => 3, "issues_path" => "/repositories/#{repo.id}/plugin/issues" },
        { "id" => other.id, "slug" => other.slug, "count" => 2, "issues_path" => "/repositories/#{other.id}/plugin/issues" }
      )
    end

    it "omits the GitHub Source dashboard notice outside the Inbox smart folder" do
      repo.update_columns(untagged_open_issue_count: 3)
      SmartFolder.ensure_builtins_for_subject!("job")
      landing_queue_folder = SmartFolder.find_builtin_by_attention("landing_queue")

      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: landing_queue_folder.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("ui_panels")).to be_empty
    end

    it "omits the GitHub Source dashboard notice when the plugin is disabled" do
      PluginRecord.find_or_create_by!(name: "github_source").update!(enabled: false, disableable: true)
      repo.update_columns(untagged_open_issue_count: 3)

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list" }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("ui_panels")).to be_empty
    end

    it "adds landing queue positions when the landing smart folder is active" do
      repo.update!(auto_merge_enabled: true)
      first = Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 21,
        issue_title: "First in line",
        state: "approved",
        pr_number: 21,
        approved_at: 2.hours.ago
      )
      second = Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 22,
        issue_title: "Second in line",
        state: "approved",
        pr_number: 22,
        approved_at: 1.hour.ago
      )
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Landing queue",
        kind: "user_defined",
        filter: SmartFolder.attention_preset_filter("landing_queue")
      )
      LandingQueueProcessor.refresh_snapshot!(Job.where(id: [ first.id, second.id ]))

      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.dig("controls", "columns", "required")).to include(
        { "key" => "landing_queue_position", "title" => "Queue" }
      )
      expect(body.dig("controls", "sort_columns")).to include("landing_queue_position")
      positions = body.fetch("items").index_by { |item| item.fetch("id") }.transform_values { |item| item.fetch("landing_queue_position") }
      expect(positions).to include(first.id => 1, second.id => 2)
    end

    it "wakes the landing queue processor instead of refreshing a cold snapshot inline" do
      repo.update!(auto_merge_enabled: true)
      job = Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 21,
        issue_title: "Cold queue row",
        state: "approved",
        pr_number: 21,
        approved_at: 2.hours.ago
      )
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Landing queue",
        kind: "user_defined",
        filter: SmartFolder.attention_preset_filter("landing_queue")
      )

      expect {
        get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }
      }.to have_enqueued_job(LandingQueueProcessorJob)

      expect(response).to have_http_status(:ok)
      expect(job.reload.landing_queue_cached_at).to be_nil
    end

    it "keeps jobs with requested changes out of the landing smart folder" do
      repo.update!(auto_merge_enabled: true)
      requested_changes = Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 21,
        issue_title: "Needs review follow-up",
        state: "approved",
        pr_number: 21,
        approved_at: 2.hours.ago,
        needs_attention: true,
        needs_attention_reason: Job::REQUESTED_CHANGES_ATTENTION_REASON,
        needs_attention_since: Time.current
      )
      eligible = Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 22,
        issue_title: "Ready to land",
        state: "approved",
        pr_number: 22,
        approved_at: 1.hour.ago
      )
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Landing queue",
        kind: "user_defined",
        filter: SmartFolder.attention_preset_filter("landing_queue")
      )

      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      ids = parse_body.fetch("items").map { |item| item.fetch("id") }
      expect(ids).to include(eligible.id)
      expect(ids).not_to include(requested_changes.id)
    end

    it "sorts landing queue rows by queue entry, blocked rows in their place" do
      repo.update!(auto_merge_enabled: true)
      blocked = Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 21,
        issue_title: "Missing pull request",
        state: "approved",
        pr_number: nil,
        approved_at: 2.hours.ago
      )
      eligible = Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 22,
        issue_title: "Ready to land",
        state: "approved",
        pr_number: 22,
        approved_at: 1.hour.ago
      )
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Landing queue",
        kind: "user_defined",
        filter: SmartFolder.attention_preset_filter("landing_queue")
      )
      LandingQueueProcessor.refresh_snapshot!(Job.where(id: [ blocked.id, eligible.id ]))

      user.update_dashboard_sort!(subject: "job", column: "landing_queue_position", direction: "asc")
      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.fetch("items").map { |item| item.fetch("id") }).to eq([ blocked.id, eligible.id ])
      positions = body.fetch("items").index_by { |item| item.fetch("id") }.transform_values { |item| item.fetch("landing_queue_position") }
      expect(positions).to include(blocked.id => 1, eligible.id => 2)
      blocked_reasons = body.fetch("items").index_by { |item| item.fetch("id") }.transform_values { |item| item.fetch("landing_queue_blocked_reason") }
      expect(blocked_reasons).to include(eligible.id => nil, blocked.id => { "key" => "missing_pull_request" })
      wait_reasons = body.fetch("items").index_by { |item| item.fetch("id") }.transform_values { |item| item.fetch("landing_queue_wait_reason") }
      expect(wait_reasons).to include(eligible.id => nil, blocked.id => nil)
    end

    it "merges landing queue status into the Queue column" do
      repo.update!(auto_merge_enabled: true)
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Landing queue",
        kind: "user_defined",
        filter: SmartFolder.attention_preset_filter("landing_queue")
      )

      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      required = parse_body.dig("controls", "columns", "required")
      expect(required).to include({ "key" => "landing_queue_position", "title" => "Queue" })
      expect(required.map { |column| column.fetch("key") }).not_to include("landing_queue_wait_reason")
    end

    it "includes transitive landing queue blockers and dependency edges by group" do
      repo.update!(auto_merge_enabled: true)
      epic = Factories.epic(user: user, repository: repo, owner_user: user, state: "in_progress", title: "Forum release")
      other_epic = Factories.epic(user: user, repository: repo, owner_user: user, state: "in_progress", title: "Quarry release")
      approved = Factories.job_record(
        repository: repo,
        owner_user: user,
        epic: epic,
        issue_number: 21,
        issue_title: "Land forum paving",
        state: "approved",
        pr_number: 21,
        approved_at: 1.hour.ago
      )
      blocker = Factories.job_record(
        repository: repo,
        owner_user: user,
        epic: other_epic,
        issue_number: 22,
        issue_title: "Ship quarry stones",
        state: "implemented",
        pr_number: 22
      )
      root_blocker = Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 23,
        issue_title: "Survey road",
        state: "queued",
        pr_number: 23
      )
      JobDependency.create!(job: approved, depends_on_job: blocker, source: "manual", created_by_user: user)
      JobDependency.create!(job: blocker, depends_on_job: root_blocker, source: "manual", created_by_user: user)
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Landing queue",
        kind: "user_defined",
        filter: SmartFolder.attention_preset_filter("landing_queue")
      )
      LandingQueueProcessor.refresh_snapshot!(Job.where(id: [ approved.id ]))

      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.fetch("items").find { |item| item.fetch("id") == approved.id }).to include(
        "landing_queue_position" => 1,
        "landing_queue_entry_key" => "epic:#{epic.id}"
      )
      entry = body.fetch("landing_queue").fetch("entries").sole
      expect(entry).to include(
        "key" => "epic:#{epic.id}",
        "position" => 1,
        "job_ids" => [ approved.id ]
      )
      expect(entry.fetch("blocker_jobs")).to contain_exactly(
        include(
          "id" => root_blocker.id,
          "title" => "Survey road",
          "work_status" => include("effective_state" => "queued"),
          "job_path" => "/jobs/#{root_blocker.id}",
          "state" => "queued",
          "pr_number" => 23,
          "pr_path" => "https://github.com/#{repo.slug}/pull/23",
          "epic_id" => nil,
          "epic_title" => nil
        ),
        include(
          "id" => blocker.id,
          "title" => "Ship quarry stones",
          "job_path" => "/jobs/#{blocker.id}",
          "state" => "implemented",
          "pr_number" => 22,
          "pr_path" => "https://github.com/#{repo.slug}/pull/22",
          "epic_id" => other_epic.id,
          "epic_title" => "Quarry release"
        )
      )
      expect(entry.fetch("dependency_edges")).to contain_exactly(
        { "from_job_id" => root_blocker.id, "to_job_id" => blocker.id },
        { "from_job_id" => blocker.id, "to_job_id" => approved.id }
      )
    end

    it "includes unapproved Epic sibling blockers without cross-Epic attribution" do
      repo.update!(auto_merge_enabled: true)
      epic = Factories.epic(user: user, repository: repo, owner_user: user, state: "in_progress", title: "Forum release")
      approved = Factories.job_record(
        repository: repo,
        owner_user: user,
        epic: epic,
        issue_number: 21,
        issue_title: "Land forum paving",
        state: "approved",
        pr_number: 21,
        approved_at: 1.hour.ago
      )
      sibling = Factories.job_record(
        repository: repo,
        owner_user: user,
        epic: epic,
        issue_number: 22,
        issue_title: "Finish forum benches",
        state: "implemented",
        pr_number: 22
      )
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Landing queue",
        kind: "user_defined",
        filter: SmartFolder.attention_preset_filter("landing_queue")
      )
      LandingQueueProcessor.refresh_snapshot!(Job.where(id: [ approved.id ]))

      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      entry = parse_body.fetch("landing_queue").fetch("entries").sole
      expect(entry).to include(
        "key" => "epic:#{epic.id}",
        "position" => 1,
        "job_ids" => [ approved.id ]
      )
      expect(entry.fetch("blocker_jobs")).to contain_exactly(
        include(
          "id" => sibling.id,
          "title" => "Finish forum benches",
          "job_path" => "/jobs/#{sibling.id}",
          "state" => "implemented",
          "pr_number" => 22,
          "pr_path" => "https://github.com/#{repo.slug}/pull/22"
        )
      )
      expect(entry.fetch("blocker_jobs").sole).not_to include("epic_id", "epic_title")
    end

    it "reports a blocked job bundle as waiting behind the active Epic merge train" do
      repo.update!(auto_merge_enabled: true)
      epic = Factories.epic(user: user, repository: repo, owner_user: user, state: "in_progress", title: "Forum release")
      active_member = Factories.job_record(
        repository: repo,
        owner_user: user,
        epic: epic,
        issue_number: 21,
        issue_title: "Land forum paving",
        state: "landing",
        pr_number: 21,
        approved_at: 2.hours.ago
      )
      active_train = MergeTrain.create!(epic: epic, repository: repo, base_branch: repo.default_branch, state: "landing")
      MergeTrainMember.create!(merge_train: active_train, job: active_member, position: 0)
      active_workflow = WorkUnits::Launcher.instantiate(
        kind: "merge_train",
        job: active_member,
        artifacts: { "merge_train_id" => active_train.id }
      )
      active_unit = active_workflow.work_unit
      active_unit.update!(state: "running")

      bundled_jobs = 2.times.map do |index|
        Factories.job_record(
          repository: repo,
          owner_user: user,
          issue_number: 30 + index,
          issue_title: "Bundle member #{index + 1}",
          state: "landing",
          pr_number: 30 + index,
          approved_at: 1.hour.ago + index.minutes
        )
      end
      bundle_train = MergeTrain.create!(repository: repo, base_branch: repo.default_branch, priority: "medium", state: "building")
      bundled_jobs.each_with_index { |job, index| MergeTrainMember.create!(merge_train: bundle_train, job: job, position: index) }
      bundle_workflow = Workflow.create!(
        job: bundled_jobs.last,
        trigger_kind: "merge_train",
        state: "queued",
        artifacts: { "merge_train_id" => bundle_train.id }
      )
      bundle_intent = WorkIntent.create!(
        kind: "job_bundle",
        state: "requested",
        repository: repo,
        scope_type: "repository",
        scope_id: repo.id,
        actor: user,
        source_type: "spec",
        payload_artifacts: { "merge_train_id" => bundle_train.id }
      )
      bundle_unit = WorkUnit.create!(
        work_intent: bundle_intent,
        kind: "job_bundle",
        state: "blocked",
        repository: repo,
        scope_type: "repository",
        scope_id: repo.id,
        workflow: bundle_workflow,
        blocked_reason: "active_work_lock",
        blocked_details: {
          "lock_key" => "landing:repository:#{repo.id}",
          "work_unit_id" => active_unit.id,
          "workflow_id" => active_workflow.id
        }
      )
      bundled_jobs.each_with_index { |job, index| bundle_unit.work_unit_members.create!(job: job, role: index.zero? ? "primary" : "member") }
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Landing queue",
        kind: "user_defined",
        filter: SmartFolder.attention_preset_filter("landing_queue")
      )
      LandingQueueProcessor.refresh_snapshot!(Job.where(id: [ active_member.id, *bundled_jobs.map(&:id) ]))

      user.update_dashboard_sort!(subject: "job", column: "landing_queue_position", direction: "asc")
      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      body = parse_body
      by_id = body.fetch("items").index_by { |item| item.fetch("id") }
      expect(by_id.fetch(active_member.id)).to include(
        "state" => "landing",
        "landing_queue_wait_reason" => { "key" => "waiting_active_epic_merge_train" },
        "landing_queue_blocked_reason" => nil
      )
      bundled_jobs.each do |job|
        expect(by_id.fetch(job.id)).to include(
          "state" => "landing",
          "landing_queue_wait_reason" => { "key" => "waiting_active_merge_train" },
          "landing_queue_blocked_reason" => nil,
          "landing_queue_entry_key" => "job_bundle:#{bundle_train.id}"
        )
      end
      expect(body.fetch("landing_queue").fetch("entries").map { |entry| entry.fetch("key") }).to include(
        "epic:#{epic.id}",
        "job_bundle:#{bundle_train.id}"
      )
    end

    it "groups Epic jobs together when assigning landing queue positions" do
      repo.update!(auto_merge_enabled: true)
      epic = Factories.epic(user: user, repository: repo, owner_user: user, state: "in_progress")
      epic_child = Factories.job_record(
        repository: repo,
        owner_user: user,
        epic: epic,
        issue_number: 21,
        issue_title: "Epic child",
        state: "approved",
        pr_number: 21,
        approved_at: 3.hours.ago
      )
      loose = Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 22,
        issue_title: "Loose job",
        state: "approved",
        pr_number: 22,
        approved_at: 2.hours.ago
      )
      epic_parent = Factories.job_record(
        repository: repo,
        owner_user: user,
        epic: epic,
        issue_number: 23,
        issue_title: "Epic parent",
        state: "approved",
        pr_number: 23,
        approved_at: 1.hour.ago
      )
      epic_child.update!(parent_job: epic_parent)
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Landing queue",
        kind: "user_defined",
        filter: SmartFolder.attention_preset_filter("landing_queue")
      )
      LandingQueueProcessor.refresh_snapshot!(Job.where(id: [ epic_child.id, loose.id, epic_parent.id ]))

      user.update_dashboard_sort!(subject: "job", column: "landing_queue_position", direction: "asc")
      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.fetch("items").map { |item| item.fetch("id") }).to eq([ epic_parent.id, epic_child.id, loose.id ])
      positions = body.fetch("items").index_by { |item| item.fetch("id") }.transform_values { |item| item.fetch("landing_queue_position") }
      expect(positions).to include(epic_parent.id => 1, epic_child.id => 2, loose.id => 3)
    end

    it "sorts by landing queue position when the landing smart folder is active" do
      repo.update!(auto_merge_enabled: true)
      first = Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 21,
        issue_title: "First in line",
        state: "approved",
        pr_number: 21,
        approved_at: 2.hours.ago
      )
      second = Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 22,
        issue_title: "Second in line",
        state: "approved",
        pr_number: 22,
        approved_at: 1.hour.ago
      )
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Landing queue",
        kind: "user_defined",
        filter: SmartFolder.attention_preset_filter("landing_queue")
      )

      user.update_dashboard_sort!(subject: "job", column: "landing_queue_position", direction: "asc")
      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("items").map { |item| item.fetch("id") }).to eq([ first.id, second.id ])

      user.update_dashboard_sort!(subject: "job", column: "landing_queue_position", direction: "desc")
      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("items").map { |item| item.fetch("id") }).to eq([ second.id, first.id ])
    end

    it "filters dashboard records by ownership scope" do
      teammate = Factories.user(email_address: "teammate@example.com")
      RepositoryMembership.create!(repository: repo, user: teammate, role: "read")
      owned_epic = Factories.epic(user: user, repository: repo, title: "Owned epic", owner_user: user)
      unowned_epic = Factories.epic(user: user, repository: repo, title: "Unowned epic", owner_user: nil)
      unowned_done_epic = Factories.epic(user: user, repository: repo, title: "Unowned done epic", owner_user: nil, state: "done")
      mine = Factories.job_record(repository: repo, issue_number: 11, issue_title: "My aqueduct", owner_user: user)
      teammate_job = Factories.job_record(repository: repo, issue_number: 12, issue_title: "Their forum", owner_user: teammate)
      # Epicless jobs are never claimable (they own to their creator at
      # creation). A claimable job is an unowned Epic child — claimed by
      # claiming its Epic.
      claimable = Factories.job_record(repository: repo, issue_number: 13, issue_title: "Loose road", owner_user: nil, epic: unowned_epic)
      mine_workflow = Workflow.create!(job: mine, trigger_kind: "initial", state: "queued")
      unowned_workflow = Workflow.create!(job: claimable, trigger_kind: "initial", state: "queued")

      get "/api/v1/app/dashboard", params: { subject: "job", scope: "mine" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.dig("ownership_scope", "scope")).to eq("mine")
      expect(body.dig("ownership_scope", "owner_user_id")).to eq(user.id)
      expect(body["items"].map { |item| item.fetch("id") }).to eq([ mine.id ])
      expect(body.dig("counts", "jobs")).to eq(1)
      expect(body.dig("preferences", "ownership_scope")).to eq("mine")

      get "/api/v1/app/dashboard", params: { subject: "job", scope: "claimable" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["items"].map { |item| item.fetch("id") }).to eq([ claimable.id ])

      get "/api/v1/app/dashboard", params: { subject: "job", scope: "user", owner_user_id: teammate.id }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.dig("ownership_scope", "owner_user")).to include(
        "id" => teammate.id,
        "email_address" => "teammate@example.com"
      )
      expect(body["items"].map { |item| item.fetch("id") }).to eq([ teammate_job.id ])

      get "/api/v1/app/dashboard", params: { subject: "epic", view: "list", scope: "mine" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["items"].map { |item| item.fetch("id") }).to contain_exactly(owned_epic.id, unowned_epic.id)

      get "/api/v1/app/dashboard", params: { subject: "epic", view: "list", scope: "claimable" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["items"].map { |item| item.fetch("id") }).to eq([ unowned_epic.id ])
      expect(parse_body["items"].map { |item| item.fetch("id") }).not_to include(unowned_done_epic.id)

      get "/api/v1/app/dashboard", params: { subject: "workflow", scope: "mine" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["items"].map { |item| item.fetch("id") }).to eq([ mine_workflow.id ])

      get "/api/v1/app/dashboard", params: { subject: "workflow", scope: "claimable" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["items"].map { |item| item.fetch("id") }).to eq([ unowned_workflow.id ])
    end

    it "excludes epicless NULL-owner jobs from the claimable pool (legacy data)" do
      # A pre-backfill epicless job can still have a NULL owner. It must not
      # appear as claimable — epicless jobs belong to their creator.
      legacy = Factories.job_record(repository: repo, issue_number: 41, issue_title: "Orphan road", owner_user: user)
      legacy.update_column(:owner_user_id, nil)

      get "/api/v1/app/dashboard", params: { subject: "job", scope: "claimable" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["items"].map { |item| item.fetch("id") }).not_to include(legacy.id)
    end

    it "defaults job and workflow dashboards to team work" do
      user.update_dashboard_preferences!(subject: "job", ownership_scope: "team")
      user.update_dashboard_preferences!(subject: "workflow", ownership_scope: "team")
      mine = Factories.job_record(repository: repo, issue_number: 21, issue_title: "My road", owner_user: user)
      claimable = Factories.job_record(repository: repo, issue_number: 22, issue_title: "Unclaimed road", owner_user: nil)
      mine_workflow = Workflow.create!(job: mine, trigger_kind: "initial", state: "queued")
      claimable_workflow = Workflow.create!(job: claimable, trigger_kind: "initial", state: "queued")

      get "/api/v1/app/dashboard", params: { subject: "job" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.dig("ownership_scope", "scope")).to eq("team")
      expect(body.dig("ownership_scope", "owner_user_id")).to be_nil
      expect(body["items"].map { |item| item.fetch("id") }).to contain_exactly(mine.id, claimable.id)

      get "/api/v1/app/dashboard", params: { subject: "workflow" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.dig("ownership_scope", "scope")).to eq("team")
      expect(body["items"].map { |item| item.fetch("id") }).to contain_exactly(mine_workflow.id, claimable_workflow.id)
    end

    it "keeps explicit team and user scopes available for dashboard coordination" do
      teammate = Factories.user(email_address: "teammate@example.com")
      RepositoryMembership.create!(repository: repo, user: teammate, role: "read")
      mine = Factories.job_record(repository: repo, issue_number: 31, issue_title: "My basilica", owner_user: user)
      teammate_job = Factories.job_record(repository: repo, issue_number: 32, issue_title: "Their basilica", owner_user: teammate)
      claimable = Factories.job_record(repository: repo, issue_number: 33, issue_title: "Loose basilica", owner_user: nil)

      get "/api/v1/app/dashboard", params: { subject: "job", scope: "team" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["items"].map { |item| item.fetch("id") }).to contain_exactly(mine.id, teammate_job.id, claimable.id)

      get "/api/v1/app/dashboard", params: { subject: "job", scope: "user", owner_user_id: teammate.id }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.dig("ownership_scope", "owner_user")).to include(
        "id" => teammate.id,
        "email_address" => "teammate@example.com"
      )
      expect(body["items"].map { |item| item.fetch("id") }).to eq([ teammate_job.id ])
    end

    it "returns validation errors for invalid dashboard ownership params" do
      get "/api/v1/app/dashboard", params: { subject: "job", scope: "somebody_else" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body).to include("v" => 1, "error" => include("code" => "validation_failed", "message" => include("somebody_else")))

      get "/api/v1/app/dashboard", params: { subject: "job", scope: "user" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)

      get "/api/v1/app/dashboard", params: { subject: "job", scope: "user", owner_id: 99_999_999 }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => include("99999999"))
    end

    it "scopes team job rows and selected owners to repositories the viewer can access" do
      other_user = Factories.user(email_address: "other@example.com")
      other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
      visible = Factories.job_record(repository: repo, owner_user: user, issue_number: 51, issue_title: "Visible road")
      hidden = Factories.job_record(user: other_user, repository: other_repo, owner_user: other_user, issue_number: 52, issue_title: "Hidden forum")

      get "/api/v1/app/dashboard", params: { subject: "job", scope: "team" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.fetch("items").map { |item| item.fetch("id") }).to contain_exactly(visible.id)
      expect(body.fetch("items").map { |item| item.fetch("id") }).not_to include(hidden.id)
      expect(body.dig("controls", "owners").map { |owner| owner.fetch("id") }).to contain_exactly(user.id)

      get "/api/v1/app/dashboard", params: { subject: "job", scope: "user", owner_id: other_user.id }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => include(other_user.id.to_s))
    end

    it "scopes default epic work and claimable epics to repositories the viewer can access" do
      other_user = Factories.user(email_address: "other@example.com")
      other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
      visible_owned = Factories.epic(user: user, repository: repo, owner_user: user, state: "ready", title: "Visible owned epic")
      visible_claimable = Factories.epic(user: user, repository: repo, state: "ready", title: "Visible claimable epic")
      hidden_claimable = Factories.epic(user: other_user, repository: other_repo, state: "ready", title: "Hidden claimable epic")

      get "/api/v1/app/dashboard", params: { subject: "epic", view: "list", scope: "mine" }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("items").map { |item| item.fetch("id") }).to contain_exactly(visible_owned.id, visible_claimable.id)

      get "/api/v1/app/dashboard", params: { subject: "epic", view: "list", scope: "claimable" }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("items").map { |item| item.fetch("id") }).to contain_exactly(visible_claimable.id)
      expect(parse_body.fetch("items").map { |item| item.fetch("id") }).not_to include(hidden_claimable.id)
    end

    it "applies smart folder filters and returns active folder metadata" do
      ready = Factories.epic(user: user, repository: repo, title: "Ready aqueduct", description: "Build a calmer aqueduct.", state: "ready", owner_user: user)
      Factories.epic(user: user, repository: repo, title: "Backlog forum", state: "backlog")
      folder = SmartFolder.create!(
        user: user,
        subject_type: "epic",
        name: "Ready work",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "ready" } ] },
        position: 2
      )

      get "/api/v1/app/dashboard", params: { subject: "epic", view: "list", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["subject"]).to eq("epic")
      expect(body["total"]).to eq(1)
      expect(body["items"].sole).to include(
        "type" => "epic",
        "id" => ready.id,
        "display_number" => ready.slug,
        "title" => "Ready aqueduct",
        "description" => "Build a calmer aqueduct.",
        "owned_by_current_user" => true,
        "claimable" => true,
        "owner_user_id" => user.id,
        "owner_status" => "mine",
        "owner_user" => include("id" => user.id, "email_address" => user.email_address),
        "stuck" => false,
        "all_jobs_closed" => false,
        "jobs_count" => 0,
        "paths" => include(
          "epic_path" => epic_path(ready),
          "app_state_path" => "/api/v1/app/epics/#{ready.id}/state",
          "app_claim_path" => "/api/v1/app/epics/#{ready.id}/claim",
          "app_unclaim_path" => "/api/v1/app/epics/#{ready.id}/unclaim"
        )
      )
      expect(body.dig("controls", "columns", "required")).to eq([{ "key" => "epic", "title" => "Epic" }])
      expect(body["active_smart_folder_id"]).to eq(folder.id)
      expect(body["filter"]).to eq(
        "and" => [
          { "field" => "state", "op" => "is", "value" => "ready" }
        ]
      )
      expect(body["active_smart_folder_filter"]).to eq(folder.filter)
      expect(body["smart_folders"]).to include(include(
        "id" => folder.id,
        "name" => "Ready work",
        "position" => folder.position,
        "visibility" => "user_defined",
        "count" => 1,
        "active" => true
      ))
    end

    it "returns landed child job progress for Epics" do
      epic = Factories.epic(user: user, repository: repo, title: "Repair roads", state: "in_progress")
      Factories.job_record(repository: repo, epic: epic, issue_number: 31, issue_title: "Merge paving", state: "closed", closure_reason: "pr_merged")
      Factories.job_record(repository: repo, epic: epic, issue_number: 32, issue_title: "External bridge", state: "closed", closure_reason: "external_pr_merged")
      Factories.job_record(repository: repo, epic: epic, issue_number: 33, issue_title: "Cancelled canal", state: "closed", closure_reason: "cancelled")
      Factories.job_record(repository: repo, epic: epic, issue_number: 34, issue_title: "Open gate", state: "implemented")

      get "/api/v1/app/dashboard", params: { subject: "epic", view: "kanban" }

      expect(response).to have_http_status(:ok)
      item = parse_body.fetch("lanes").flat_map { |lane| lane.fetch("items") }.find { |row| row.fetch("id") == epic.id }
      expect(item).to include(
        "jobs_count" => 4,
        "landed_jobs_count" => 2,
        "all_jobs_closed" => false,
        "job_state_counts" => { "merged" => 2, "cancelled" => 1, "implemented" => 1 }
      )
    end

    it "explains unresolved execution dependencies for in-progress Epics" do
      blocker = Factories.epic(user: user, repository: repo, title: "Pave the road first", state: "in_progress")
      epic = Factories.epic(user: user, repository: repo, title: "Build the forum", state: "in_progress")
      Factories.job_record(repository: repo, epic: epic, issue_number: 35, issue_title: "Raise columns", state: "blocked_by_epic")
      epic.dependencies.create!(depends_on_epic: blocker)

      get "/api/v1/app/dashboard", params: { subject: "epic", view: "kanban" }

      expect(response).to have_http_status(:ok)
      item = parse_body.fetch("lanes").flat_map { |lane| lane.fetch("items") }.find { |row| row.fetch("id") == epic.id }
      expect(item.fetch("state")).to eq("in_progress")
      expect(item.fetch("execution_blocked_on")).to eq([ "Pave the road first" ])
    end

    it "excludes origin-restricted children from Epic aggregates" do
      user.update!(global_role: "user")
      epic = Factories.epic(user: user, repository: repo, title: "Private work", state: "in_progress")
      visible = Factories.job_record(repository: repo, epic: epic, issue_number: 41, state: "implemented", commits_behind_base: 2)
      Factories.job_record(
        repository: repo,
        epic: epic,
        issue_number: 42,
        state: "closed",
        closure_reason: "pr_merged",
        commits_behind_base: 9,
        origin: "private_tasks",
        origin_id: "7"
      )

      with_job_visibility_restriction(origin: "private_tasks", visible_origin_ids: []) do
        get "/api/v1/app/dashboard", params: { subject: "epic", view: "kanban" }

        item = parse_body.fetch("lanes").flat_map { |lane| lane.fetch("items") }.find { |row| row.fetch("id") == epic.id }
        expect(item).to include(
          "jobs_count" => 1,
          "landed_jobs_count" => 0,
          "job_state_counts" => { "implemented" => 1 },
          "max_commits_behind_base" => visible.commits_behind_base
        )
      end
    end

    it "serializes epic Kanban cards from preloaded child jobs" do
      3.times do |epic_index|
        epic = Factories.epic(user: user, repository: repo, title: "Epic #{epic_index}", state: "in_progress")
        Factories.job_record(repository: repo, epic: epic, issue_number: 200 + epic_index, issue_title: "Closed #{epic_index}", state: "closed", closure_reason: "pr_merged")
        Factories.job_record(repository: repo, epic: epic, issue_number: 210 + epic_index, issue_title: "Open #{epic_index}", state: "implemented")
      end

      queries = capture_sql { get "/api/v1/app/dashboard", params: { subject: "epic", view: "kanban" } }

      expect(response).to have_http_status(:ok)
      per_epic_child_loads = queries.grep(/FROM ["`]jobs["`] WHERE ["`]jobs["`]\.["`]epic_id["`] = /i)
      expect(per_epic_child_loads).to be_empty
    end

    it "returns per-lane Kanban counts and has_more metadata for Epics" do
      12.times do |index|
        Factories.epic(user: user, repository: repo, title: "Backlog #{index}", state: "backlog", updated_at: (index + 1).minutes.ago)
      end

      get "/api/v1/app/dashboard", params: { subject: "epic", view: "kanban", kanban_limit: 10 }

      expect(response).to have_http_status(:ok)
      backlog_lane = parse_body.fetch("lanes").find { |lane| lane.fetch("key") == "backlog" }
      expect(backlog_lane).to include(
        "count" => 12,
        "total_count" => 12,
        "loaded_count" => 10,
        "has_more" => true,
        "next_offset" => 10
      )
      expect(backlog_lane.fetch("items").size).to eq(10)
    end

    it "returns per-lane Kanban counts and has_more metadata for Workflows" do
      12.times do |index|
        job = Factories.job_record(repository: repo, owner_user: user, issue_number: index + 70, issue_title: "Workflow job #{index}", state: "running")
        Workflow.create!(job: job, trigger_kind: "manual", state: "running", created_at: (index + 1).minutes.ago)
      end

      get "/api/v1/app/dashboard", params: { subject: "workflow", view: "kanban", scope: "mine", kanban_limit: 10 }

      expect(response).to have_http_status(:ok)
      running_lane = parse_body.fetch("lanes").find { |lane| lane.fetch("key") == "running" }
      expect(running_lane).to include(
        "count" => 12,
        "total_count" => 12,
        "loaded_count" => 10,
        "has_more" => true,
        "next_offset" => 10
      )
      expect(running_lane.fetch("items").size).to eq(10)
    end

    it "returns smart folder counts and hides empty when-present built-ins" do
      pinned = Factories.job_record(repository: repo, issue_number: 1, issue_title: "Pinned aqueduct", state: "queued", owner_user: user)
      Factories.job_pin(user: user, job: pinned)
      Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 2,
        issue_title: "Failed landing",
        state: "implemented",
        landing_failure_reason: "auto_merge: required grader failed"
      )
      Factories.job_record(
        repository: repo,
        owner_user: user,
        issue_number: 3,
        issue_title: "Failed job",
        state: "failed"
      )
      SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Running jobs",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "running" } ] }
      )
      SmartFolder.ensure_builtins_for_subject!("job")
      queued_folder = SmartFolder.find_by!(user_id: nil, subject_type: "job", name: "Queued")

      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: queued_folder.id }

      expect(response).to have_http_status(:ok)
      folders_by_name = parse_body["smart_folders"].index_by { |folder| folder.fetch("name") }
      expect(folders_by_name.fetch("Pinned")).to include(
        "kind" => "builtin",
        "visibility" => "when_present",
        "count" => 1,
        "attention_preset" => "pinned"
      )
      expect(folders_by_name.fetch("Queued")).to include(
        "kind" => "builtin",
        "visibility" => "when_present",
        "count" => 1
      )
      expect(folders_by_name.fetch("Inbox")).to include("count" => 2, "attention_preset" => "inbox")
      expect(folders_by_name.fetch("Just failed")).to include(
        "kind" => "builtin",
        "visibility" => "when_present",
        "count" => 1
      )
      expect(folders_by_name).not_to have_key("Landing queue")
      expect(folders_by_name.fetch("Merged this week")).to include(
        "visibility" => "on_demand",
        "count" => nil
      )
      expect(folders_by_name.fetch("Stale")).to include(
        "visibility" => "on_demand",
        "count" => nil
      )
      expect(folders_by_name.fetch("Running jobs")).to include(
        "kind" => "user_defined",
        "visibility" => "user_defined",
        "count" => 0,
        "attention_preset" => nil
      )
    end

    it "includes attention_preset on smart folders for the landing queue sort race fix" do
      SmartFolder.ensure_builtins!
      lq_folder = SmartFolder.find_builtin_by_attention("landing_queue")
      Factories.job_record(repository: repo, owner_user: user, issue_number: 10, issue_title: "Land me", state: "approved")

      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: lq_folder.id }

      expect(response).to have_http_status(:ok)
      folders_by_name = parse_body["smart_folders"].index_by { |f| f.fetch("name") }
      expect(folders_by_name.fetch("Landing queue")).to include("attention_preset" => "landing_queue")
      expect(folders_by_name.fetch("Inbox")).to include("attention_preset" => "inbox")
    end

    it "defaults the plain jobs list dashboard to Inbox and keeps All jobs addressable" do
      teammate = Factories.user(email_address: "teammate@example.com")
      teammate_repo = Factories.repository(user: teammate, owner: "acme", name: "teammate-widgets")
      inbox_job = Factories.job_record(repository: repo, owner_user: user, issue_number: 41, issue_title: "Ready for review", state: "implemented")
      other_inbox_job = Factories.job_record(user: teammate, repository: teammate_repo, owner_user: teammate, issue_number: 43, issue_title: "Someone else's review", state: "implemented")
      closed_job = Factories.job_record(repository: repo, owner_user: user, issue_number: 42, issue_title: "Already merged", state: "closed", closure_reason: "pr_merged", finished_at: 1.day.ago)

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      inbox_folder = SmartFolder.find_builtin_by_attention("inbox")
      expect(body["active_smart_folder_id"]).to eq(inbox_folder.id)
      expect(body["filter"]).to eq(inbox_folder.filter)
      expect(body["items"].map { |item| item.fetch("id") }).to eq([ inbox_job.id ])
      expect(body["items"].map { |item| item.fetch("id") }).not_to include(other_inbox_job.id)

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list", smart_folder_id: "all" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["active_smart_folder_id"]).to be_nil
      expect(body["filter"]).to eq("and" => [])
      expect(body["items"].map { |item| item.fetch("id") }).to include(inbox_job.id, closed_job.id)
    end

    it "lets Inbox eligibility be removed while retaining its other visible constraints" do
      teammate = Factories.user(email_address: "inbox-teammate@example.com")
      mine = Factories.job_record(repository: repo, owner_user: user, issue_number: 51, issue_title: "My review", state: "implemented")
      theirs = Factories.job_record(user: teammate, repository: repo, owner_user: teammate, issue_number: 52, issue_title: "Their review", state: "implemented")
      SmartFolder.ensure_builtins_for_subject!("job")
      folder = SmartFolder.find_builtin_by_attention("inbox")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list", smart_folder_id: folder.id }

      body = parse_body
      expect(body["filter"]).to eq(folder.filter)
      expect(body["items"].map { |item| item.fetch("id") }).to include(mine.id)
      expect(body["items"].map { |item| item.fetch("id") }).not_to include(theirs.id)

      without_eligibility = { "and" => folder.filter.fetch("and").reject { |chip| chip.fetch("field") == "eligible_approver" } }
      get "/api/v1/app/dashboard", params: {
        subject: "job", view: "list", smart_folder_id: folder.id, q: Filters::QueryParam.encode(without_eligibility)
      }

      body = parse_body
      expect(body["filter"]).to eq(without_eligibility)
      expect(body["items"].map { |item| item.fetch("id") }).to include(mine.id, theirs.id)
    end

    it "lets an owner-scoped folder include system work when Job type is removed" do
      user_job = Factories.job_record(repository: repo, owner_user: user, issue_number: 61, issue_title: "Queued user work", state: "queued")
      system_job = Factories.job_record(repository: repo, owner_user: user, issue_number: nil, issue_title: "Queued system work", state: "queued", kind: "main_grader")
      SmartFolder.ensure_builtins_for_subject!("job")
      folder = SmartFolder.find_builtin_by_attention("queued")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list", smart_folder_id: folder.id }

      body = parse_body
      expect(body["filter"]).to eq(folder.filter)
      expect(body["items"].map { |item| item.fetch("id") }).to include(user_job.id)
      expect(body["items"].map { |item| item.fetch("id") }).not_to include(system_job.id)

      without_job_type = { "and" => folder.filter.fetch("and").reject { |chip| chip.fetch("field") == "job_type" } }
      get "/api/v1/app/dashboard", params: {
        subject: "job", view: "list", smart_folder_id: folder.id, q: Filters::QueryParam.encode(without_job_type)
      }

      body = parse_body
      expect(body["filter"]).to eq(without_job_type)
      expect(body["items"].map { |item| item.fetch("id") }).to include(user_job.id, system_job.id)
    end

    it "uses a saved jobs smart folder before the Inbox default" do
      SmartFolder.ensure_builtins!
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "My work",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "running" } ] }
      )
      user.update_dashboard_smart_folder!(subject: "job", smart_folder_id: folder.id)

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["active_smart_folder_id"]).to eq(folder.id)
      expect(body["filter"]).to eq(folder.filter)
    end

    it "returns only URL filters in the editable filter payload while querying with an active smart folder" do
      folder_tree = { "and" => [ { "field" => "state", "op" => "is", "value" => "open" } ] }
      q_tree = { "and" => [ { "field" => "kind", "op" => "is", "value" => "direct" } ] }
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Open work",
        kind: "user_defined",
        filter: folder_tree
      )
      direct_open = Factories.job_record(repository: repo, owner_user: user, issue_number: nil, issue_title: "Direct open", kind: "direct", state: "queued")
      Factories.job_record(repository: repo, owner_user: user, issue_number: 43, issue_title: "Issue open", kind: "issue", state: "queued")
      direct_closed = Factories.job_record(repository: repo, owner_user: user, issue_number: nil, issue_title: "Direct closed", kind: "direct", state: "closed")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list", smart_folder_id: folder.id, q: Filters::QueryParam.encode(q_tree) }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["filter"]).to eq(q_tree)
      expect(body["items"].map { |item| item.fetch("id") }).to contain_exactly(direct_open.id, direct_closed.id)
      expect(body["smart_folders"].find { |row| row.fetch("id") == folder.id }).to include("active" => true)
      expect(body.fetch("active_smart_folder_filter")).to eq(folder_tree)
    end

    it "treats a URL chip edit as a replacement instead of ANDing with the active smart folder" do
      folder_tree = { "and" => [ { "field" => "state", "op" => "is", "value" => "open" } ] }
      q_tree = { "and" => [ { "field" => "state", "op" => "is", "value" => "closed" } ] }
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Open work",
        kind: "user_defined",
        filter: folder_tree
      )
      Factories.job_record(repository: repo, owner_user: user, issue_number: 43, issue_title: "Open issue", kind: "issue", state: "queued")
      closed = Factories.job_record(repository: repo, owner_user: user, issue_number: 44, issue_title: "Closed issue", kind: "issue", state: "closed")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list", smart_folder_id: folder.id, q: Filters::QueryParam.encode(q_tree) }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["filter"]).to eq(q_tree)
      expect(body["items"].map { |item| item.fetch("id") }).to eq([ closed.id ])
    end

    it "includes system jobs in the all-jobs view when no smart folder filter is active" do
      user_job = Factories.job_record(repository: repo, owner_user: user, issue_number: 10, issue_title: "Build aqueduct", kind: "issue", state: "queued")
      system_job = Factories.job_record(repository: repo, owner_user: user, issue_number: nil, issue_title: "main_grader:abc123", kind: "main_grader", state: "queued")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list", smart_folder_id: "all" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["items"].map { |item| item.fetch("id") }).to contain_exactly(user_job.id, system_job.id)
    end

    it "excludes system jobs from predefined smart folder views via the job_type:user filter" do
      SmartFolder.ensure_builtins!
      queued_folder = SmartFolder.find_by!(user_id: nil, subject_type: "job", name: "Queued")
      user_job = Factories.job_record(repository: repo, owner_user: user, issue_number: 10, state: "queued")
      Factories.job_record(repository: repo, owner_user: user, issue_number: nil, kind: "main_grader", state: "queued")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list", smart_folder_id: queued_folder.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body["items"].map { |item| item.fetch("id") }).to contain_exactly(user_job.id)
    end

    it "shows system jobs in the All jobs builtin smart folder" do
      SmartFolder.ensure_builtins!
      all_folder = SmartFolder.find_by!(user_id: nil, subject_type: "job", name: "All jobs")
      user_job = Factories.job_record(repository: repo, owner_user: user, issue_number: 10, state: "queued")
      system_job = Factories.job_record(repository: repo, owner_user: user, issue_number: nil, kind: "main_grader", state: "queued")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list", smart_folder_id: all_folder.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body["items"].map { |item| item.fetch("id") }).to contain_exactly(user_job.id, system_job.id)
    end

    it "keeps an active empty when-present smart folder visible" do
      SmartFolder.ensure_builtins!
      folder = SmartFolder.find_by!(user_id: nil, subject_type: "job", name: "Landing queue")

      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body["smart_folders"]).to include(include(
        "id" => folder.id,
        "name" => "Landing queue",
        "visibility" => "when_present",
        "count" => 0,
        "active" => true
      ))
    end

    it "returns all workflows for the workflow subject without a hidden recency filter" do
      job = Factories.job_record(repository: repo, issue_number: 10, issue_title: "Old aqueduct", owner_user: user)
      old_workflow = Workflow.create!(
        job: job,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "succeeded",
        created_at: 30.days.ago,
        started_at: 30.days.ago,
        finished_at: 29.days.ago
      )
      10.times do |index|
        Workflow.create!(
          job: job,
          trigger_kind: "retry",
          agent_provider: "claude",
          state: "succeeded",
          created_at: index.days.ago
        )
      end

      get "/api/v1/app/dashboard", params: { subject: "workflow", view: "list" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["subject"]).to eq("workflow")
      expect(body["total"]).to eq(11)
      old_item = body["items"].find { |item| item["id"] == old_workflow.id }
      expect(old_item).to include(
        "type" => "workflow",
        "id" => old_workflow.id,
        "slug" => "WF-#{old_workflow.id}",
        "path" => "/jobs/#{job.id}?tab=workflows&workflows_page=2#workflow-#{old_workflow.id}",
        "state" => "succeeded",
        "job" => include("title" => "Old aqueduct")
      )
    end

    it "returns workflow dashboard items newest-first by default" do
      newer_job = Factories.job_record(repository: repo, issue_number: 12, issue_title: "Newer aqueduct", owner_user: user)
      older_job = Factories.job_record(repository: repo, issue_number: 11, issue_title: "Older aqueduct", owner_user: user)
      newer_workflow = Workflow.create!(
        job: newer_job,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "succeeded",
        started_at: 10.minutes.ago,
        finished_at: 5.minutes.ago
      )
      older_workflow = Workflow.create!(
        job: older_job,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "succeeded",
        started_at: 1.hour.ago,
        finished_at: 50.minutes.ago
      )

      get "/api/v1/app/dashboard", params: { subject: "workflow", view: "list" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.dig("preferences", "sort")).to include("column" => "started_at", "direction" => "desc")
      expect(body["items"].map { |item| item.fetch("id") }).to eq([ newer_workflow.id, older_workflow.id ])
    end

    it "returns a nullable cost until a job has a billed run" do
      unbilled = Factories.job_record(repository: repo, owner_user: user, issue_number: 1, issue_title: "Wait in queue")
      billed = Factories.job_record(repository: repo, owner_user: user, issue_number: 2, issue_title: "Spend carefully")
      Run.create!(job: billed, trigger_kind: "initial", cost_usd: 0.12)
      cost_queries = lambda do
        capture_sql do
          get "/api/v1/app/dashboard", params: { subject: "job", view: "list", smart_folder_id: "all" }
          expect(response).to have_http_status(:ok)
        end.grep(/FROM ["`]?runs["`]?/i).grep(/cost_usd/i)
      end
      baseline = cost_queries.call

      other_billed = Factories.job_record(repository: repo, owner_user: user, issue_number: 3, issue_title: "Spend again")
      Run.create!(job: other_billed, trigger_kind: "initial", cost_usd: 0.34)
      expanded = cost_queries.call

      body = parse_body
      expect(body["items"].find { |item| item.fetch("id") == unbilled.id }.fetch("total_cost_usd")).to be_nil
      expect(body["items"].find { |item| item.fetch("id") == billed.id }.fetch("total_cost_usd")).to eq(0.12)
      expect(body["items"].find { |item| item.fetch("id") == other_billed.id }.fetch("total_cost_usd")).to eq(0.34)

      expect(expanded.size).to be <= baseline.size
      expect(expanded).not_to be_empty
      expect(expanded).to all(match(/SUM\s*\(/i))
    end

    it "defaults jobs and workflows to team work" do
      mine = Factories.job_record(user: user, repository: repo, owner_user: user, issue_number: 20, issue_title: "My aqueduct")
      my_workflow = Workflow.create!(job: mine, trigger_kind: "initial", state: "queued")
      teammate = Factories.user(email_address: "teammate@example.com")
      teammate_repo = Factories.repository(user: teammate, owner: "acme", name: "api")
      RepositoryMembership.create!(repository: teammate_repo, user: user, role: "read")
      theirs = Factories.job_record(user: teammate, repository: teammate_repo, owner_user: teammate, issue_number: 21, issue_title: "Their forum")
      their_workflow = Workflow.create!(job: theirs, trigger_kind: "initial", state: "queued")

      get "/api/v1/app/dashboard", params: { subject: "job" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.dig("ownership", "scope")).to eq("team")
      expect(body["items"].map { |item| item.fetch("id") }).to contain_exactly(mine.id, theirs.id)
      expect(body["items"].find { |item| item.fetch("id") == mine.id }.fetch("owner_badge")).to be_nil
      expect(body.dig("controls", "ownership_scopes")).to include(
        { "value" => "mine", "label" => "Mine" },
        { "value" => "team", "label" => "Team" },
        { "value" => "user", "label" => "User" }
      )

      get "/api/v1/app/dashboard", params: { subject: "workflow" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.dig("ownership", "scope")).to eq("team")
      expect(body["items"].map { |item| item.fetch("id") }).to contain_exactly(my_workflow.id, their_workflow.id)
    end

    it "defaults epics to team scope across accessible active epics" do
      teammate = Factories.user(email_address: "teammate@example.com")
      teammate_repo = Factories.repository(user: teammate, owner: "globex", name: "api")
      RepositoryMembership.create!(repository: teammate_repo, user: user, role: "read")
      mine = Factories.epic(user: teammate, repository: teammate_repo, owner: user, state: "in_progress", title: "My claimed epic")
      mine_owner_user = Factories.epic(user: teammate, repository: teammate_repo, owner_user: user, state: "ready", title: "My owner-user epic")
      claimable_backlog = Factories.epic(user: teammate, repository: teammate_repo, state: "backlog", title: "Claimable backlog epic")
      claimable = Factories.epic(user: teammate, repository: teammate_repo, state: "ready", title: "Claimable epic")
      teammate_claimed = Factories.epic(user: teammate, repository: teammate_repo, owner: teammate, state: "ready", title: "Teammate epic")
      teammate_owner_user = Factories.epic(user: teammate, repository: teammate_repo, owner_user: teammate, state: "ready", title: "Teammate owner-user epic")
      done_unclaimed = Factories.epic(user: teammate, repository: teammate_repo, state: "done", title: "Unclaimed done")

      get "/api/v1/app/dashboard", params: { subject: "epic", view: "list" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.dig("ownership", "scope")).to eq("team")
      expect(body["items"].map { |item| item.fetch("id") }).to include(
        mine.id, mine_owner_user.id, claimable_backlog.id, claimable.id,
        teammate_claimed.id, teammate_owner_user.id, done_unclaimed.id
      )
    end

    it "still supports explicit ownership_scope=claimable param for backward compat" do
      teammate = Factories.user(email_address: "teammate@example.com")
      teammate_repo = Factories.repository(user: teammate, owner: "globex", name: "api")
      RepositoryMembership.create!(repository: teammate_repo, user: user, role: "read")
      claimable_backlog = Factories.epic(user: teammate, repository: teammate_repo, state: "backlog", title: "Claimable backlog epic")
      claimable = Factories.epic(user: teammate, repository: teammate_repo, state: "ready", title: "Claimable epic")
      not_claimable = Factories.epic(user: teammate, repository: teammate_repo, owner: teammate, state: "ready", title: "Teammate epic")

      get "/api/v1/app/dashboard", params: { subject: "epic", view: "list", ownership_scope: "claimable" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["items"].map { |item| item.fetch("id") }).to contain_exactly(claimable_backlog.id, claimable.id)
      expect(body["items"].find { |item| item.fetch("id") == claimable.id }.fetch("owner_badge")).to eq(
        "label" => "Claimable",
        "kind" => "claimable"
      )
      expect(body["items"].map { |item| item.fetch("id") }).not_to include(not_claimable.id)
    end

    it "supports team and per-user ownership scopes with useful badges" do
      teammate = Factories.user(email_address: "teammate@example.com", first_name: "Team", last_name: "Mate")
      teammate_repo = Factories.repository(user: teammate, owner: "globex", name: "api")
      RepositoryMembership.create!(repository: teammate_repo, user: user, role: "read")
      mine = Factories.job_record(user: user, repository: repo, owner_user: user, issue_number: 30, issue_title: "Mine")
      theirs = Factories.job_record(user: teammate, repository: teammate_repo, owner_user: teammate, issue_number: 31, issue_title: "Theirs")

      get "/api/v1/app/dashboard", params: { subject: "job", ownership_scope: "team" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.dig("ownership", "scope")).to eq("team")
      expect(body["items"].map { |item| item.fetch("id") }).to contain_exactly(mine.id, theirs.id)
      expect(body["items"].find { |item| item.fetch("id") == mine.id }.fetch("owner_badge")).to be_nil
      expect(body["items"].find { |item| item.fetch("id") == theirs.id }.fetch("owner_badge")).to eq(
        "label" => "Team Mate",
        "kind" => "other_user"
      )

      get "/api/v1/app/dashboard", params: { subject: "job", ownership_scope: "user", owner_id: teammate.id }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.dig("ownership", "scope")).to eq("user")
      expect(body.dig("ownership", "owner_id")).to eq(teammate.id)
      expect(body["items"].map { |item| item.fetch("id") }).to eq([ theirs.id ])
    end

    it "suppresses ownership badges for single-user dashboards" do
      Factories.epic(user: user, repository: repo, state: "ready", title: "Solo claimable")

      get "/api/v1/app/dashboard", params: { subject: "epic" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.dig("ownership", "team_user_count")).to eq(1)
      expect(body.dig("ownership", "badges_visible")).to eq(false)
      expect(body.dig("items", 0, "owner_badge")).to be_nil
    end

    it "falls back to the saved per-subject dashboard view" do
      user.update_dashboard_view!(subject: "job", view: "kanban")
      Factories.job_record(repository: repo, owner_user: user, issue_number: 91, issue_title: "Board item", state: "queued")

      get "/api/v1/app/dashboard", params: { subject: "job" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["view"]).to eq("kanban")
    end

    it "uses the built-in null-folder Epic view default" do
      get "/api/v1/app/dashboard", params: { subject: "epic" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["view"]).to eq("kanban")
    end

    it "uses the built-in landing queue sort default" do
      SmartFolder.ensure_builtins!
      folder = SmartFolder.find_by!(user_id: nil, subject_type: "job", name: "Landing queue")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("preferences", "sort")).to include("column" => "landing_queue_position", "direction" => "asc")
    end

    it "lets saved folder preferences override built-in defaults" do
      SmartFolder.ensure_builtins!
      folder = SmartFolder.find_by!(user_id: nil, subject_type: "job", name: "Landing queue")
      user.update_dashboard_folder_preferences!(
        subject: "job",
        smart_folder_id: folder.id,
        sort_column: "created_at",
        sort_direction: "desc"
      )

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("preferences", "sort")).to include("column" => "created_at", "direction" => "desc")
    end

    it "uses a saved folder view preference when the URL omits view" do
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Board jobs",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "queued" } ] }
      )
      user.update_dashboard_folder_preferences!(
        subject: "job",
        smart_folder_id: folder.id,
        view: "kanban"
      )

      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body["view"]).to eq("kanban")
    end

    it "restores a saved dependencies view preference for a folder when the URL omits view" do
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Graph jobs",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "open" } ] }
      )
      user.update_dashboard_folder_preferences!(
        subject: "job",
        smart_folder_id: folder.id,
        view: "dependencies"
      )

      get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body["view"]).to eq("dependencies")
    end

    it "falls back to subject-level sort when a folder has no saved or built-in preference" do
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        name: "Running jobs",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "running" } ] }
      )
      user.update_dashboard_sort!(subject: "job", column: "started_at", direction: "asc")

      get "/api/v1/app/dashboard", params: { subject: "job", view: "list", smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("preferences", "sort")).to include("column" => "started_at", "direction" => "asc")
    end

    it "falls back to the saved smart folder when the URL omits smart_folder_id" do
      folder = SmartFolder.create!(
        user: user,
        subject_type: "epic",
        name: "Ready work",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "ready" } ] }
      )
      user.update_dashboard_smart_folder!(subject: "epic", smart_folder_id: folder.id)

      get "/api/v1/app/dashboard", params: { subject: "epic" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["active_smart_folder_id"]).to eq(folder.id)
    end

    it "lets the URL smart folder override the saved preference" do
      saved = SmartFolder.create!(
        user: user,
        subject_type: "epic",
        name: "Saved ready",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "ready" } ] }
      )
      requested = SmartFolder.create!(
        user: user,
        subject_type: "epic",
        name: "Requested backlog",
        kind: "user_defined",
        filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "backlog" } ] }
      )
      user.update_dashboard_smart_folder!(subject: "epic", smart_folder_id: saved.id)

      get "/api/v1/app/dashboard", params: { subject: "epic", smart_folder_id: requested.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body["active_smart_folder_id"]).to eq(requested.id)
    end
  end

  describe "PATCH /api/v1/app/dashboard/preferences" do
    it "updates dashboard sort, visible columns, Kanban lanes, view, and smart folder" do
      patch "/api/v1/app/dashboard/preferences",
            params: {
              subject: "jobs",
              sort_column: "started_at",
              sort_direction: "asc",
              visible_columns: %w[state repository],
              kanban_lanes: %w[queued running],
              view: "kanban",
              smart_folder_id: 7
            },
            as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body).to eq("v" => 1, "message" => I18n.t("api.dashboard.preferences_updated"))
      preferences = user.reload.dashboard_preferences.fetch("jobs")
      expect(preferences).to include(
        "sort_column" => "started_at",
        "sort_direction" => "asc",
        "visible_columns" => %w[title state repository],
        "kanban_lanes" => %w[queued running],
        "last_view" => "kanban",
        "last_smart_folder_id" => "7"
      )
    end

    it "persists a reordered visible_columns list in the requested order, not just membership" do
      patch "/api/v1/app/dashboard/preferences",
            params: { subject: "jobs", visible_columns: %w[owner state] },
            as: :json

      expect(response).to have_http_status(:ok)
      expect(user.reload.dashboard_preferences.dig("jobs", "visible_columns")).to eq(%w[checkbox issue owner state])

      patch "/api/v1/app/dashboard/preferences",
            params: { subject: "jobs", visible_columns: %w[state owner] },
            as: :json

      expect(response).to have_http_status(:ok)
      expect(user.reload.dashboard_preferences.dig("jobs", "visible_columns")).to eq(%w[checkbox issue state owner])
    end

    it "returns structured validation errors" do
      patch "/api/v1/app/dashboard/preferences",
            params: { subject: "jobs", sort_column: "vapor", sort_direction: "asc" },
            as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body).to match(
        "v" => 1,
        "error" => {
          "code" => "validation_failed",
          "message" => include("vapor")
        }
      )
    end

    it "saves sort with an active smart folder to folder preferences" do
      patch "/api/v1/app/dashboard/preferences",
            params: {
              subject: "jobs",
              active_smart_folder_id: 42,
              sort_column: "started_at",
              sort_direction: "asc"
            },
            as: :json

      expect(response).to have_http_status(:ok)
      preferences = user.reload.dashboard_preferences.fetch("jobs")
      expect(preferences).to include("sort_column" => "created_at", "sort_direction" => "desc")
      expect(preferences.dig("folder_prefs", "42")).to eq(
        "sort_column" => "started_at",
        "sort_direction" => "asc"
      )
    end

    it "saves view without an active smart folder to subject preferences" do
      patch "/api/v1/app/dashboard/preferences",
            params: { subject: "jobs", view: "kanban" },
            as: :json

      expect(response).to have_http_status(:ok)
      preferences = user.reload.dashboard_preferences.fetch("jobs")
      expect(preferences.fetch("last_view")).to eq("kanban")
      expect(preferences.fetch("folder_prefs")).to eq({})
    end
  end

  describe "POST /api/v1/app/dashboard/landing_pause" do
    it "requires confirmation before pausing landing" do
      expect {
        post "/api/v1/app/dashboard/landing_pause", as: :json
      }.not_to have_enqueued_job(LandingQueueProcessorJob)

      expect(response).to have_http_status(:unprocessable_content)
      expect(user.reload.landing_paused).to eq(false)
      expect(parse_body.fetch("error")).to include("code" => "confirmation_required", "message" => I18n.t("api.dashboard.confirm_landing_pause"))
    end

    it "pauses landing when confirmed" do
      expect {
        post "/api/v1/app/dashboard/landing_pause", params: { confirmed: true }, as: :json
      }.not_to have_enqueued_job(LandingQueueProcessorJob)

      expect(response).to have_http_status(:ok)
      expect(user.reload.landing_paused).to eq(true)
      expect(parse_body).to include("message" => I18n.t("api.dashboard.landing_paused"), "landing_paused" => true)
    end

    it "resumes landing and kicks the processor" do
      user.update!(landing_paused: true)

      expect {
        post "/api/v1/app/dashboard/landing_pause", as: :json
      }.to have_enqueued_job(LandingQueueProcessorJob)

      expect(response).to have_http_status(:ok)
      expect(user.reload.landing_paused).to eq(false)
      expect(parse_body).to include("message" => I18n.t("api.dashboard.landing_resumed"), "landing_paused" => false)
    end
  end

  describe "POST /api/v1/app/dashboard/jobs/bulk" do
    it "requires selected jobs" do
      post "/api/v1/app/dashboard/jobs/bulk", params: { bulk_action: "close" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.dashboard.select_job"))
    end

    it "returns a stable retryable conflict when a bulk persistence write hits a lock wait" do
      job = Factories.job_record(repository: repo, issue_number: 1)
      allow(ActiveRecord::Base.connection).to receive(:update).and_call_original
      allow(ActiveRecord::Base.connection).to receive(:update).with(anything, "Job Update", any_args)
        .and_raise(ActiveRecord::LockWaitTimeout, "lock wait timeout")

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ job.id ], bulk_action: "close" },
           as: :json

      expect(response).to have_http_status(:conflict)
      expect(parse_body).to include(
        "error" => include(
          "code" => "bulk_jobs_lock_conflict",
          "message" => I18n.t("api.dashboard.bulk_lock_conflict")
        )
      )
    end

    it "retries eligible jobs", :app_events do
      allow(AppUserChannel).to receive(:broadcast_to).and_call_original
      first = Factories.job(repository: repo, issue_number: 1, agent_provider: "claude")
      second = Factories.job(repository: repo, issue_number: 2, agent_provider: "codex")
      finish_initial_work(first, provider: "claude")
      finish_initial_work(second, provider: "codex")
      source_workflows = { first.id => first.latest_workflow, second.id => second.latest_workflow }

      expect {
        post "/api/v1/app/dashboard/jobs/bulk",
             params: { job_ids: [ first.id, second.id ], bulk_action: "retry" },
             as: :json
      }.to change { Workflow.where(trigger_kind: "retry").count }.by(2)

      expect(AppUserChannel).to have_received(:broadcast_to).with(user, hash_including(
        "type" => "updated",
        "resource" => "job",
        "id" => nil,
        "changed" => [ "bulk" ],
        "payload" => hash_including("action" => "retry", "affected_job_ids" => contain_exactly(first.id, second.id))
      )).at_least(:once)
      expect(response).to have_http_status(:ok)
      expect(parse_body["message"]).to eq(I18n.t("api.dashboard.retry_enqueued", count: 2))
      expect(parse_body["affected_job_ids"]).to contain_exactly(first.id, second.id)
      interventions = RecoveryIntervention.where(
        job_id: [ first.id, second.id ], origin: "dashboard", recovery_mode: "bulk"
      ).index_by(&:job_id)
      expect(interventions.keys).to contain_exactly(first.id, second.id)
      source_workflows.each do |job_id, source_workflow|
        intervention = interventions.fetch(job_id)
        expect(intervention.source_workflow).to eq(source_workflow)
        expect(intervention.resulting_workflow).to eq(intervention.job.latest_workflow)
        expect(intervention.resulting_workflow).not_to eq(source_workflow)
      end
    end

    it "does not let an open provider circuit skip an operator bulk retry" do
      job = Factories.job(repository: repo, issue_number: 3, agent_provider: "codex")
      finish_initial_work(job, provider: "codex")
      [ ProviderCircuitBreaker::MIN_FAILURES, ProviderCircuitBreaker::MIN_UNRELATED_JOBS ].max.times do |index|
        Factories.job_with_run(
          repository: repo, issue_number: 100 + index, agent_provider: "codex",
          workflow_attrs: { state: "failed" }, step_attrs: { state: "failed" },
          run_attrs: { state: "failed", agent_provider: "codex", agent_outcome: "provider_transient", finished_at: 1.minute.ago }
        )
      end
      expect(ProviderCircuitBreaker.call("codex", user: user)).to be_open

      expect {
        post "/api/v1/app/dashboard/jobs/bulk",
             params: { job_ids: [ job.id ], bulk_action: "retry" }, as: :json
      }.to change { job.reload.workflows.where(trigger_kind: "retry").count }.by(1)
        .and change { RecoveryIntervention.where(job: job, origin: "dashboard").count }.by(1)

      expect(response).to have_http_status(:ok)
      expect(parse_body["affected_job_ids"]).to eq([ job.id ])
      expect(parse_body.dig("retry_summary", "skipped", "provider circuit")).to be_nil
    end

    it "retries approved jobs with landing failures through the landing path" do
      job = Factories.job_record(
        user: user,
        repository: repo,
        state: "approved",
        pr_number: 10,
        landing_failure_reason: "auto_merge: required grader failed"
      )

      expect {
        post "/api/v1/app/dashboard/jobs/bulk",
             params: { job_ids: [ job.id ], bulk_action: "retry" },
             as: :json
      }.to have_enqueued_job(LandingQueueProcessorJob)

      expect(response).to have_http_status(:ok)
      expect(parse_body["message"]).to eq(I18n.t("api.dashboard.retry_enqueued", count: 1))
      expect(parse_body["affected_job_ids"]).to contain_exactly(job.id)
    end

    it "closes selected open jobs without mutating another user's job" do
      mine = Factories.job_record(repository: repo, issue_number: 1)
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
      theirs = Factories.job_record(repository: other_repo, issue_number: 2)

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ mine.id, theirs.id ], bulk_action: "close" },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(mine.reload).to be_closed
      expect(theirs.reload).to be_open
      expect(parse_body["affected_job_ids"]).to eq([ mine.id ])
    end

    it "approves selected implemented jobs and reports auto-merge skips" do
      repo.update!(auto_merge_enabled: true)
      disabled_repo = Factories.repository(user: user, owner: "acme", name: "lib", auto_merge_enabled: false)
      enabled = Factories.job_record(repository: repo, issue_number: 10)
      disabled = Factories.job_record(repository: disabled_repo, issue_number: 11)
      enabled.update!(state: "implemented")
      disabled.update!(state: "implemented")

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ enabled.id, disabled.id ], bulk_action: "approve" },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(enabled.reload).to be_approved
      expect(disabled.reload).to be_implemented
      expect(parse_body["message"]).to include(I18n.t("api.dashboard.jobs_approved", count: 1, batch_id: parse_body.fetch("batch_id")))
      expect(parse_body["message"]).to include(I18n.t("api.dashboard.auto_merge_disabled", count: 1, repositories: "acme/lib"))
      expect(parse_body["skipped_job_ids"]).to eq([ disabled.id ])
      expect(parse_body["batch_id"]).to be_present
    end

    it "bulk approves for a read-tier two-person reviewer without execution ownership" do
      reviewer = Factories.user
      RepositoryMembership.create!(repository: repo, user: reviewer, role: "read")
      repo.update!(auto_merge_enabled: true, review_policy: "two_person")
      reviewed_job = Factories.job_record(repository: repo, issue_number: 15, state: "implemented")
      sign_in_as(reviewer)

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ reviewed_job.id ], bulk_action: "approve" },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(reviewed_job.reload).to be_approved
      expect(parse_body["affected_job_ids"]).to eq([ reviewed_job.id ])
      expect(JobPolicy.new(reviewer, reviewed_job)).not_to be_manage_execution
    end

    it "accepts selected jobs awaiting triage decisions", :app_events do
      allow(AppUserChannel).to receive(:broadcast_to).and_call_original
      accepted = Factories.job_record(repository: repo, issue_number: 12)
      proposed = Factories.job_record(repository: repo, issue_number: nil, kind: "direct", issue_title: "Proposed from investigation")
      skipped = Factories.job_record(repository: repo, issue_number: 13)
      placement = Factories.job_record(repository: repo, issue_number: 14)
      accepted.update_columns(
        state: "triaging",
        triaging_reason: "classifier_uncertain",
        triaging_uncertainty_reason: "invalid JSON: expected an object"
      )
      proposed.update_columns(state: "triaging", triaging_reason: "proposed_job")
      skipped.update_columns(state: "triaging", triaging_reason: "classifier_pending")
      placement.update_columns(state: "triaging", triaging_reason: "placement_confirmation", placement_recommendation_status: "pending")

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ accepted.id, proposed.id, skipped.id, placement.id ], bulk_action: "accept_triage" },
           as: :json

      expect(AppUserChannel).to have_received(:broadcast_to).with(user, hash_including(
        "type" => "updated",
        "resource" => "job",
        "id" => nil,
        "changed" => [ "bulk" ],
        "payload" => hash_including("action" => "accept_triage", "affected_job_ids" => [ accepted.id, proposed.id ])
      )).at_least(:once)
      expect(response).to have_http_status(:ok)
      expect(accepted.reload).to be_queued
      expect(accepted.triaging_uncertainty_reason).to be_nil
      expect(proposed.reload).to be_queued
      expect(proposed.triaging_reason).to eq("proposed_job")
      expect(skipped.reload).to be_triaging
      expect(placement.reload).to be_triaging
      expect(parse_body["message"]).to include(I18n.t("api.dashboard.jobs_accepted", count: 2), I18n.t("api.dashboard.jobs_skipped", count: 2))
      expect(parse_body["affected_job_ids"]).to eq([ accepted.id, proposed.id ])
      expect(parse_body["skipped_job_ids"]).to contain_exactly(skipped.id, placement.id)
    end

    it "falls back to a bot-authenticated review for app-authored jobs when the approver has no connected PAT" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "operator-syrus")
      installation = Factories.installation(user: user, account_login: "acme", cached_token: "bot-token", cached_token_expires_at: 1.hour.from_now)
      repo.update!(auto_merge_enabled: true, installation: installation)
      job = Factories.job_record(repository: repo, issue_number: 10, pr_number: 660)
      job.update!(state: "implemented")
      pull_url = "https://api.github.com/repos/acme/widgets/pulls/660"
      json = { "Content-Type" => "application/json" }
      stub_request(:get, pull_url).to_return(headers: json, body: { user: { login: "operator-syrus[bot]" } }.to_json)
      review = stub_request(:post, "#{pull_url}/reviews")
        .with(headers: { "Authorization" => "token bot-token" },
              body: hash_including("event" => "APPROVE", "body" => "Approved by @#{user.email_address} via Syrus."))
        .to_return(status: 201, headers: json, body: { id: 789 }.to_json)

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ job.id ], bulk_action: "approve" },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(job.reload).to be_approved
      expect(parse_body["message"]).to include(I18n.t("api.dashboard.jobs_approved", count: 1, batch_id: parse_body.fetch("batch_id")))
      expect(review).to have_been_requested
      expect(parse_body["message"]).to include(I18n.t("api.dashboard.github_reviews_left", count: 1))
    end

    it "returns review payloads for selected implemented jobs" do
      first = Factories.job_with_run(repository: repo, issue_number: 1, issue_title: "Review the aqueduct")
      second = Factories.job_with_run(repository: repo, issue_number: 2, issue_title: "Review the forum")
      first.update!(state: "implemented")
      second.update!(state: "implemented")
      first.initial_run.update!(agent_diff: "diff --git a/a.txt b/a.txt\n+first")
      second.initial_run.update!(agent_diff: "diff --git a/b.txt b/b.txt\n+second")

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ first.id, second.id ], bulk_action: "review_approve" },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body["review_jobs"].map { |job| job["id"] }).to contain_exactly(first.id, second.id)
      expect(parse_body["review_jobs"].map { |job| job["diff"] }.join("\n")).to include("+first", "+second")
    end

    it "commits reviewed approvals and skips rejected choices" do
      approved = Factories.job_record(repository: repo, issue_number: 1)
      skipped = Factories.job_record(repository: repo, issue_number: 2)
      approved.update!(state: "implemented")
      skipped.update!(state: "implemented")

      post "/api/v1/app/dashboard/jobs/bulk",
           params: {
             job_ids: [ approved.id, skipped.id ],
             bulk_action: "commit_review_approval",
             approval_choices: {
               approved.id.to_s => "approve",
               skipped.id.to_s => "skip"
             }
           },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(approved.reload).to be_approved
      expect(skipped.reload).to be_implemented
      expect(parse_body["affected_job_ids"]).to eq([ approved.id ])
    end

    it "applies an existing tag to selected jobs" do
      first = Factories.job_record(repository: repo, issue_number: 1)
      second = Factories.job_record(repository: repo, issue_number: 2)
      tag = Factories.tag(user: user, name: "epic:tags", color: "indigo")

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ first.id, second.id ], bulk_action: "apply_tag", tag_id: tag.id },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(first.reload.tags).to contain_exactly(tag)
      expect(second.reload.tags).to contain_exactly(tag)
      expect(parse_body["message"]).to eq(I18n.t("api.dashboard.tag_applied", count: 2, tag: "epic:tags"))
      expect(parse_body.dig("tag", "name")).to eq("epic:tags")
    end

    it "claims selected jobs for the current user" do
      first = Factories.job_record(repository: repo, issue_number: 1)
      second = Factories.job_record(repository: repo, issue_number: 2)

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ first.id, second.id ], bulk_action: "claim" },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(first.reload.claimed_by_user).to eq(user)
      expect(second.reload.claimed_by_user).to eq(user)
      expect([ first, second ]).to all(have_attributes(claimed_at: be_present))
      expect(parse_body["message"]).to eq(I18n.t("api.dashboard.jobs_claimed", count: 2))
      expect(parse_body["affected_job_ids"]).to contain_exactly(first.id, second.id)
    end

    it "reports partial success when claiming skips jobs already claimed by another user" do
      teammate = Factories.user(email_address: "teammate@example.com")
      available = Factories.job_record(repository: repo, issue_number: 31)
      claimed = Factories.job_record(repository: repo, issue_number: 32, claimed_by_user: teammate, claimed_at: Time.current)

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ available.id, claimed.id ], bulk_action: "claim" },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(available.reload.claimed_by_user).to eq(user)
      expect(claimed.reload.claimed_by_user).to eq(teammate)
      expect(parse_body["message"]).to include(I18n.t("api.dashboard.jobs_claimed", count: 1), I18n.t("api.dashboard.jobs_skipped", count: 1))
      expect(parse_body["affected_job_ids"]).to eq([ available.id ])
      expect(parse_body["skipped_job_ids"]).to eq([ claimed.id ])
    end

    it "releases selected backlogged jobs through dependency admission and reports skipped jobs" do
      backlogged = Job.create!(user: user, repository: repo, kind: "direct", state: "backlog", issue_number: nil, issue_title: "Start me", issue_body: "Start me later.")
      prerequisite = Factories.job_record(repository: repo, issue_number: 33, state: "queued")
      blocked = Job.create!(user: user, repository: repo, kind: "direct", state: "backlog", issue_number: nil, issue_title: "Blocked", issue_body: "Wait.")
      JobDependency.create!(job: blocked, depends_on_job: prerequisite, source: "manual")
      not_backlogged = Factories.job_record(repository: repo, issue_number: 34, state: "queued")

      expect {
        post "/api/v1/app/dashboard/jobs/bulk",
             params: { job_ids: [ backlogged.id, blocked.id, not_backlogged.id ], bulk_action: "release_from_backlog" },
             as: :json
      }.to change { Workflow.count }.by(2)

      expect(response).to have_http_status(:ok)
      expect(backlogged.reload).to be_queued
      expect(backlogged.runs.count).to eq(1)
      expect(blocked.reload).to be_queued
      expect(blocked.runs.count).to eq(0)
      expect(WorkUnits::StartBlock.for(blocked.workflows.last).reason).to eq(StepDispatcher::STACK_BLOCK_REASON)
      expect(not_backlogged.reload).to be_queued
      expect(parse_body["message"]).to include(I18n.t("api.dashboard.jobs_released_from_backlog", count: 2), I18n.t("api.dashboard.jobs_skipped", count: 1))
      expect(parse_body["affected_job_ids"]).to contain_exactly(backlogged.id, blocked.id)
      expect(parse_body["skipped_job_ids"]).to eq([ not_backlogged.id ])
    end

    it "moves only early pre-PR jobs to backlog in bulk" do
      early = Factories.job_record(repository: repo, issue_number: 35, state: "triaging")
      post_pr = Factories.job_record(repository: repo, issue_number: 36, state: "implemented", pr_number: 88)
      active = Factories.job_record(repository: repo, issue_number: 37, state: "queued")
      Workflow.create!(job: active, trigger_kind: "initial", state: "queued")

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ early.id, post_pr.id, active.id ], bulk_action: "move_to_backlog" },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(early.reload).to be_backlog
      expect(post_pr.reload).to be_implemented
      expect(active.reload).to be_queued
      expect(parse_body["message"]).to include(I18n.t("api.dashboard.jobs_moved_to_backlog", count: 1), I18n.t("api.dashboard.jobs_skipped", count: 2))
      expect(parse_body["affected_job_ids"]).to eq([ early.id ])
      expect(parse_body["skipped_job_ids"]).to contain_exactly(post_pr.id, active.id)
    end

    it "assigns owners and priority to selected jobs in bulk" do
      user.update!(global_role: "admin")
      teammate = Factories.user(email_address: "teammate@example.com")
      RepositoryMembership.create!(repository: repo, user: teammate, role: "read")
      first = Factories.job_record(repository: repo, issue_number: 38, priority: "medium")
      second = Factories.job_record(repository: repo, issue_number: 39, priority: "medium")

      patch_params = { job_ids: [ first.id, second.id ], bulk_action: "assign_owner", owner_user_id: teammate.id }
      post "/api/v1/app/dashboard/jobs/bulk", params: patch_params, as: :json

      expect(response).to have_http_status(:ok)
      expect(first.reload.owner_user).to eq(teammate)
      expect(second.reload.owner_user).to eq(teammate)
      expect(parse_body["message"]).to eq(I18n.t("api.dashboard.jobs_assigned", count: 2, owner: "teammate@example.com"))

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ first.id, second.id ], bulk_action: "set_priority", priority: "urgent" },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(first.reload.priority).to eq("urgent")
      expect(second.reload.priority).to eq("urgent")
      expect(parse_body["message"]).to eq(I18n.t("api.dashboard.jobs_priority_set", count: 2, priority: "urgent"))
    end

    it "does not preload historical workflow or run rows for lightweight bulk actions" do
      first = Factories.job_record(repository: repo, issue_number: 1)
      second = Factories.job_record(repository: repo, issue_number: 2)
      [ first, second ].each do |job|
        3.times do
          workflow = Workflow.create!(job: job, trigger_kind: "retry", state: "failed")
          step = workflow.steps.create!(kind: "implement", position: 1, state: "failed")
          step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider, state: "failed")
        end
      end

      queries = capture_sql do
        post "/api/v1/app/dashboard/jobs/bulk",
             params: { job_ids: [ first.id, second.id ], bulk_action: "claim" },
             as: :json
      end

      normalized_queries = queries.map(&:squish)
      broad_workflow_preload = /SELECT\s+["`]?workflows["`]?\.\*\s+FROM\s+["`]?workflows["`]?\s+WHERE\s+["`]?workflows["`]?\.[ "`]?job_id["`]?\s+IN/i
      broad_run_preload = /SELECT\s+["`]?runs["`]?\.\*\s+FROM\s+["`]?runs["`]?\s+WHERE\s+["`]?runs["`]?\.[ "`]?job_id["`]?\s+IN/i

      expect(response).to have_http_status(:ok)
      expect(normalized_queries).not_to include(match(broad_workflow_preload))
      expect(normalized_queries).not_to include(match(broad_run_preload))
    end

    it "manually pauses selected open jobs" do
      first = Factories.job_record(repository: repo, issue_number: 51, state: "queued")
      second = Factories.job_record(repository: repo, issue_number: 52, state: "running")
      closed = Factories.job_record(repository: repo, issue_number: 53, state: "closed")

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ first.id, second.id, closed.id ], bulk_action: "pause" },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(first.reload.manual_paused?).to be(true)
      expect(second.reload.manual_paused?).to be(true)
      expect(first.manual_paused_by_user).to eq(user)
      expect(closed.reload.manual_paused?).to be(false)
      expect(parse_body["message"]).to include(I18n.t("api.dashboard.jobs_paused", count: 2))
      expect(parse_body["affected_job_ids"]).to contain_exactly(first.id, second.id)
    end

    it "manually unpauses selected jobs and wakes queued workflow phases" do
      job = Factories.job_record(repository: repo, issue_number: 54, state: "queued", manual_paused: true, manual_paused_at: Time.current, manual_paused_by_user: user)
      workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
      step = workflow.first_step
      WorkUnits::Launcher.start!(workflow)

      expect {
        post "/api/v1/app/dashboard/jobs/bulk",
             params: { job_ids: [ job.id ], bulk_action: "unpause" },
             as: :json
      }.to change { step.runs.count }.by(1)

      expect(response).to have_http_status(:ok)
      expect(job.reload.manual_paused?).to be(false)
      expect(workflow.reload.artifact("pause_reason")).to be_nil
      expect(parse_body["message"]).to include(I18n.t("api.dashboard.jobs_unpaused", count: 1))
      expect(parse_body["affected_job_ids"]).to eq([ job.id ])
    end

    it "releases only the current user's selected claims" do
      teammate = Factories.user(email_address: "teammate@example.com")
      mine = Factories.job_record(repository: repo, issue_number: 1, claimed_by_user: user, claimed_at: Time.current)
      theirs = Factories.job_record(repository: repo, issue_number: 2, claimed_by_user: teammate, claimed_at: Time.current)

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ mine.id, theirs.id ], bulk_action: "release_claim" },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(mine.reload.claimed_by_user).to be_nil
      expect(theirs.reload.claimed_by_user).to eq(teammate)
      expect(parse_body["message"]).to include(I18n.t("api.dashboard.claims_released", count: 1), I18n.t("api.dashboard.jobs_skipped", count: 1))
      expect(parse_body["affected_job_ids"]).to eq([ mine.id ])
      expect(parse_body["skipped_job_ids"]).to eq([ theirs.id ])
    end
  end

  describe "POST /api/v1/app/dashboard/epics/bulk" do
    it "requires selected Epics" do
      post "/api/v1/app/dashboard/epics/bulk", params: { bulk_action: "start" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.dashboard.select_epic"))
    end

    it "moves selected ready Epics to In Progress and reports skipped Epics", :app_events do
      allow(AppUserChannel).to receive(:broadcast_to).and_call_original
      # The first user created is the bootstrap admin, who may act on any Epic.
      user.update!(global_role: "user")
      ready = Factories.epic(user: user, repository: repo, title: "Ready aqueduct", state: "ready")
      Factories.job_record(user: user, repository: repo, epic: ready, state: "blocked_by_epic")
      done = Factories.epic(user: user, repository: repo, title: "Done forum", state: "done")
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
      theirs = Factories.epic(user: other_user, repository: other_repo, title: "Private road", state: "ready")


      post "/api/v1/app/dashboard/epics/bulk",
           params: { epic_ids: [ ready.id, done.id, theirs.id ], bulk_action: "start" },
           as: :json

      expect(AppUserChannel).to have_received(:broadcast_to).with(user, hash_including(
        "type" => "updated",
        "resource" => "epic",
        "id" => nil,
        "changed" => [ "bulk" ],
        "payload" => hash_including("action" => "start", "affected_epic_ids" => [ ready.id ])
      )).at_least(:once)
      expect(response).to have_http_status(:ok)
      expect(ready.reload).to be_in_progress
      expect(done.reload).to be_done
      expect(theirs.reload).to be_ready
      expect(parse_body).to include(
        "message" => I18n.t("api.dashboard.epics_started", count: 1),
        "action" => "start",
        "affected_epic_ids" => [ ready.id ],
        "skipped_epic_ids" => [ done.id ]
      )
    end

    it "starts a teammate's Epic for a write-tier repository member" do
      writer = Factories.user
      repo.repository_memberships.create!(user: writer, role: "write")
      ready = Factories.epic(user: user, repository: repo, title: "Shared aqueduct", state: "ready")
      Factories.job_record(user: user, repository: repo, epic: ready, state: "blocked_by_epic")
      sign_in_as(writer)

      post "/api/v1/app/dashboard/epics/bulk",
           params: { epic_ids: [ ready.id ], bulk_action: "start" },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(ready.reload).to be_in_progress
    end

    it "records implementation intent for a confirmed backlog Epic with unresolved dependencies" do
      blocker = Factories.epic(user: user, repository: repo, title: "Pave first", state: "in_progress")
      epic = Factories.epic(user: user, repository: repo, title: "Build forum", state: "backlog")
      child = Factories.job_record(user: user, repository: repo, epic: epic, state: "blocked_by_epic")
      epic.dependencies.create!(depends_on_epic: blocker)

      post "/api/v1/app/dashboard/epics/bulk",
           params: { epic_ids: [ epic.id ], bulk_action: "start" },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(epic.reload).to be_in_progress
      expect(child.reload).to be_blocked_by_epic
    end

    it "does not let a global-admin run token start an Epic outside its invocation repository", :skip_sign_in do
      admin = Factories.user(admin: true)
      scoped_repo = Factories.repository(user: admin, owner: "admin", name: "scoped")
      current_job = Factories.job_with_run(repository: scoped_repo, issue_number: 100, run_attrs: { state: "running" })
      other_repo = Factories.repository(user: Factories.user, owner: "other", name: "private")
      other_epic = Factories.epic(repository: other_repo, state: "ready", title: "Outside scope")
      token = McpInvocationContext.issue_for_app_run(current_job.runs.first, expires_in: 5.minutes)
      allow_any_instance_of(AppApi::InternalCliInvocation).to receive(:allowed?).and_return(true)

      post "/api/v1/app/dashboard/epics/bulk",
           params: { epic_ids: [ other_epic.id ], bulk_action: "start" },
           headers: { "Authorization" => "Bearer #{token}" },
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(other_epic.reload).to be_ready
    end

    it "rejects product-owner bulk starts" do
      user.update!(role: "product_owner")
      ready = Factories.epic(user: user, repository: repo, title: "Ready aqueduct", state: "ready")

      post "/api/v1/app/dashboard/epics/bulk",
           params: { epic_ids: [ ready.id ], bulk_action: "start" },
           as: :json

      expect(response).to have_http_status(:forbidden)
      expect(ready.reload).to be_ready
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.dashboard.product_owner_epic_start_forbidden"))
    end

    it "rejects selections with no ready Epics" do
      done = Factories.epic(user: user, repository: repo, title: "Done forum", state: "done")

      post "/api/v1/app/dashboard/epics/bulk",
           params: { epic_ids: [ done.id ], bulk_action: "start" },
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(done.reload).to be_done
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.dashboard.none_epics_startable"))
    end
  end

  describe "PATCH /api/v1/app/dashboard/epics/:id/auto_approval" do
    it "updates one of the current user's Epics" do
      epic = Factories.epic(user: user, repository: repo, state: "ready", title: "Polish aqueduct")

      patch "/api/v1/app/dashboard/epics/#{epic.id}/auto_approval",
            params: { epic: { auto_approve_mode: "if_graders_pass" } },
            as: :json

      expect(response).to have_http_status(:ok)
      expect(epic.reload.auto_approve_mode).to eq("if_graders_pass")
      expect(parse_body).to include(
        "message" => I18n.t("api.dashboard.epic_auto_approval_updated"),
        "epic" => include("id" => epic.id, "auto_approve_mode" => "if_graders_pass")
      )
    end

    it "updates a teammate's Epic for a write-tier repository member" do
      writer = Factories.user
      repo.repository_memberships.create!(user: writer, role: "write")
      epic = Factories.epic(user: user, repository: repo, state: "ready", title: "Shared aqueduct")
      sign_in_as(writer)

      patch "/api/v1/app/dashboard/epics/#{epic.id}/auto_approval",
            params: { epic: { auto_approve_mode: "if_graders_pass" } },
            as: :json

      expect(response).to have_http_status(:ok)
      expect(epic.reload.auto_approve_mode).to eq("if_graders_pass")
    end

    it "forbids a read-tier repository member from updating auto-approval" do
      reader = Factories.user
      repo.repository_memberships.create!(user: reader, role: "read")
      epic = Factories.epic(user: user, repository: repo, state: "ready", title: "Shared aqueduct")
      sign_in_as(reader)

      patch "/api/v1/app/dashboard/epics/#{epic.id}/auto_approval",
            params: { epic: { auto_approve_mode: "if_graders_pass" } },
            as: :json

      expect(response).to have_http_status(:forbidden)
      expect(epic.reload.auto_approve_mode).to eq("never")
    end

    it "does not expose another user's Epic" do
      # The first user created is the bootstrap admin, who may act on any Epic.
      user.update!(global_role: "user")
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
      other_epic = Factories.epic(user: other_user, repository: other_repo)

      patch "/api/v1/app/dashboard/epics/#{other_epic.id}/auto_approval",
            params: { epic: { auto_approve_mode: "if_graders_pass" } },
            as: :json

      expect(response).to have_http_status(:not_found)
      expect(other_epic.reload.auto_approve_mode).to eq("never")
    end
  end

  describe "localized responses" do
    it "returns German dashboard errors while preserving the machine contract" do
      user.update!(locale: "de")

      post "/api/v1/app/dashboard/jobs/bulk", params: { job_ids: [], bulk_action: "close" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.fetch("error")).to eq(
        "code" => "validation_failed",
        "message" => "Wähle mindestens einen Job aus."
      )
    end

    it "returns Latin dashboard errors while preserving the machine contract" do
      user.update!(locale: "la")

      post "/api/v1/app/dashboard/epics/bulk", params: { epic_ids: [], bulk_action: "start" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.fetch("error")).to eq(
        "code" => "validation_failed",
        "message" => "Elige saltem unum Epic."
      )
    end

    it "returns pluralized German success messages while preserving response fields" do
      user.update!(locale: "de")
      first = Factories.job_record(repository: repo, issue_number: 901, state: "queued")
      second = Factories.job_record(repository: repo, issue_number: 902, state: "queued")

      post "/api/v1/app/dashboard/jobs/bulk",
           params: { job_ids: [ first.id, second.id ], bulk_action: "close" },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include(
        "message" => "2 Jobs geschlossen.",
        "action" => "close",
        "affected_job_ids" => contain_exactly(first.id, second.id),
        "skipped_job_ids" => []
      )
    end
  end
end
