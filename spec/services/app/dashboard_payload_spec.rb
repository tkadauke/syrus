require "rails_helper"

RSpec.describe App::DashboardPayload, :ci_only do
  let(:user) { Factories.user(admin: true) }
  let(:repo) { Factories.repository(user: user) }

  def call(params = {})
    described_class.call(user: user, params: ActionController::Parameters.new(params))
  end

  def backfill_work_unit(workflow, state: workflow.state, blocked_reason: nil, blocked_details: nil, blocked_until: nil)
    attach_work_unit(
      workflow,
      state: state,
      blocked_reason: blocked_reason,
      blocked_details: blocked_details,
      blocked_until: blocked_until
    )
  end

  describe "provider availability" do
    it "exposes user-level provider availability with Codex usage windows" do
      user.update!(
        codex_usage_status: "ok",
        codex_usage_observed_at: Time.zone.parse("2026-07-31T14:00:00Z"),
        codex_usage_snapshot: {
          "remaining_percent" => 24.0,
          "primary" => { "label" => "5h", "remaining_percent" => 61.5, "used_percent" => 38.5, "reset_at" => "2026-07-31T18:00:00Z" },
          "secondary" => { "label" => "weekly", "remaining_percent" => 24.0, "used_percent" => 76.0, "reset_at" => "2026-08-07T12:00:00Z" }
        }
      )

      result = call(subject: "job", section: "chrome")

      expect(result.dig(:provider_availability, "codex")).to include(state: "available", open: false)
      expect(result.dig(:provider_availability, "codex", :usage, :windows, "five_hour")).to include(
        label: "5h",
        remaining_percent: 61.5
      )
      expect(result.dig(:provider_availability, "codex", :usage, :windows, "weekly")).to include(
        label: "weekly",
        remaining_percent: 24.0
      )
    end

    it "mirrors user-level provider availability onto job rows" do
      job = Factories.job_record(user: user, repository: repo, agent_provider: "claude")
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
      step = Step.create!(workflow: workflow, kind: "implement", position: 0, state: "failed")
      failed_run = Run.create!(
        job: job,
        user: user,
        step: step,
        trigger_kind: "initial",
        state: "failed",
        agent_provider: "claude",
        agent_outcome: "rate_limited",
        finished_at: Time.zone.parse("2026-07-31T14:00:00Z")
      )
      RunFailureClassification.create!(
        run: failed_run,
        classification: "rate_limited",
        retryable: true,
        confidence: 0.9,
        reason: "rate limit",
        classified_at: Time.current
      )

      result = call(subject: "job", section: "rows")
      item = result[:items].find { |row| row[:id] == job.id }

      expect(item[:provider_availability]).to include(
        provider: "claude",
        state: "rate_limited",
        open: true,
        usage_exhausted: false
      )
    end

    it "exposes automatic provider failover details on job rows" do
      job = Factories.job_record(user: user, repository: repo, agent_provider: "claude")
      workflow = Workflow.create!(
        job: job,
        trigger_kind: "retry",
        state: "running",
        agent_provider: "codex",
        artifacts: {
          "provider_failover_decision" => {
            "original_provider" => "claude",
            "selected_provider" => "codex",
            "reason" => "provider_unavailable",
            "decided_at" => "2026-08-01T12:01:00Z",
            "automatic_failover" => true,
            "unavailable" => {
              "provider" => "claude",
              "label" => "Claude Code",
              "state" => "open",
              "reason" => "Provider appears temporarily unavailable.",
              "retry_after" => "2026-08-01T12:10:00Z",
              "evidence" => {
                "status" => "failed",
                "source" => "provider_circuit",
                "observed_at" => "2026-08-01T12:00:00Z"
              }
            }
          }
        }
      )
      Step.create!(workflow: workflow, kind: "implement", position: 0, state: "running")

      result = call(subject: "job", section: "rows")
      item = result[:items].find { |row| row[:id] == job.id }

      expect(item).not_to have_key(:provider_failover)
    end
  end

  describe "provider mismatch" do
    it "flags a job pinned to a provider different from the repository's effective provider" do
      job = Factories.job_record(user: user, repository: repo, job_provider_setting: "codex")

      result = call(subject: "job", section: "rows")
      item = result[:items].find { |row| row[:id] == job.id }

      expect(item[:provider_mismatch]).to include(
        job_provider: "codex",
        job_provider_label: "Codex",
        repository_provider: "claude",
        repository_provider_label: "Claude Code"
      )
    end

    it "is nil when the job provider matches the repository's effective provider" do
      job = Factories.job_record(user: user, repository: repo, job_provider_setting: "default")

      result = call(subject: "job", section: "rows")
      item = result[:items].find { |row| row[:id] == job.id }

      expect(item[:provider_mismatch]).to be_nil
    end

    it "batches repository membership lookups instead of querying once per job row" do
      other_repo = Factories.repository(user: user)
      repo.membership_for(user).update!(role: "write")
      other_repo.membership_for(user).update!(role: "write")
      jobs = [
        Factories.job_record(user: user, repository: repo, job_provider_setting: "codex"),
        Factories.job_record(user: user, repository: other_repo, job_provider_setting: "claude"),
        Factories.job_record(user: user, repository: repo, job_provider_setting: "codex")
      ]

      query_count = 0
      example_thread = Thread.current
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
        # Count only queries that load membership rows. Other parts of the
        # payload -- accessible-repository scoping, the team user count --
        # name repository_memberships inside subqueries, and counting those
        # measures unrelated work rather than whether this lookup batches.
        query_count += 1 if Thread.current == example_thread && payload[:sql].match?(/SELECT\s+["`]?repository_memberships["`]?\.\*/i)
      end

      result = begin
        call(subject: "job", section: "rows")
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      expect(query_count).to eq(1)
      mismatches = jobs.index_with { |job| result[:items].find { |row| row[:id] == job.id }[:provider_mismatch] }
      # Provider mismatch compares the job pin to the owner's default provider.
      expect(user.agent_provider).to eq("claude")
      expect(mismatches[jobs[0]]).to be_present
      expect(mismatches[jobs[1]]).to be_nil
      expect(mismatches[jobs[2]]).to be_present
    end
  end

  describe "approval actions" do
    it "keeps can_approve true while visual diff is the only active runtime work" do
      repo.update!(auto_merge_enabled: true)
      job = Factories.job_record(user: user, owner_user: user, repository: repo, state: "implemented")
      workflow = Workflow.create!(job: job, trigger_kind: "visual_diff", state: "queued")
      attach_work_unit(workflow, state: "queued", kind: "visual_diff", member_jobs: [ job ])

      result = call(subject: "job", section: "rows", state: "implemented")
      item = result.fetch(:items).find { |row| row.fetch(:id) == job.id }

      expect(item.fetch(:bulk_actions)).to include(approve: true)
    end

    it "keeps can_approve true while normal runtime work is active" do
      repo.update!(auto_merge_enabled: true)
      job = Factories.job_record(user: user, owner_user: user, repository: repo, state: "implemented")
      workflow = Workflow.create!(job: job, trigger_kind: "retry", state: "queued")
      attach_work_unit(workflow, state: "queued", kind: "retry", member_jobs: [ job ])

      result = call(subject: "job", section: "rows", state: "implemented")
      item = result.fetch(:items).find { |row| row.fetch(:id) == job.id }

      expect(item.fetch(:bulk_actions)).to include(approve: true)
    end

    it "keeps can_approve true for a queued Run without WorkUnit ownership" do
      repo.update!(auto_merge_enabled: true)
      job = Factories.job_record(user: user, owner_user: user, repository: repo, state: "implemented")
      Run.create!(job: job, trigger_kind: "retry", state: "queued", agent_provider: job.agent_provider)

      result = call(subject: "job", section: "rows", state: "implemented")
      item = result.fetch(:items).find { |row| row.fetch(:id) == job.id }

      expect(item.fetch(:bulk_actions)).to include(approve: true)
    end
  end

  describe "delivery status" do
    it "preloads PR links used by delivery status for job rows" do
      policy = instance_double(
        DeliveryPolicy,
        promotion_enabled?: false,
        hotfix_sync_enabled?: false,
        upstream_export_enabled?: true
      )
      allow(DeliveryPolicy).to receive(:for).with(repository: repo).and_return(policy)
      jobs = Array.new(3) do |index|
        Factories.job_record(user: user, repository: repo, issue_number: index + 1, state: "closed", closure_reason: "pr_merged")
      end
      jobs.each_with_index do |job, index|
        JobPrLink.create!(job: job, role: JobPrLink::ROLE_UPSTREAM_EXPORT, pr_number: index + 10, metadata: { "pr_state" => "open" })
      end

      queries = []
      callback = lambda do |_name, _started, _finished, _id, payload|
        next if payload[:name] == "SCHEMA"
        next if payload[:cached]

        queries << payload[:sql].to_s.squish
      end

      result = nil
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        result = call(subject: "job", section: "rows")
      end

      items = result[:items].index_by { |item| item[:id] }
      expect(jobs).to all(satisfy { |job| items.fetch(job.id).fetch(:delivery_status) == :waiting_for_upstream_approval })
      pr_link_queries = queries.grep(/FROM ["`]?job_pr_links["`]?/i)
      expect(pr_link_queries.size).to eq(1)
    end

    it "uses preloaded latest workflow state for infrastructure delivery status" do
      PluginRecord.find_or_create_by!(name: "agent_insights").update!(enabled: true, disableable: true)
      policy = instance_double(
        DeliveryPolicy,
        promotion_enabled?: false,
        hotfix_sync_enabled?: false,
        upstream_export_enabled?: false,
        job_delivery_track: "default"
      )
      allow(DeliveryPolicy).to receive(:for).with(repository: repo).and_return(policy)
      jobs = Array.new(3) do |index|
        job = Factories.job_record(
          user: user,
          repository: repo,
          kind: "agent_insight",
          issue_number: nil,
          state: "queued",
          priority: "low",
          created_at: index.minutes.ago
        )
        Workflow.create!(job: job, user: user, trigger_kind: "agent_insight", state: "succeeded")
        job.update_columns(state: "closed", closure_reason: "agent_insight", finished_at: Time.current)
        job
      end

      queries = []
      callback = lambda do |_name, _started, _finished, _id, payload|
        next if payload[:name] == "SCHEMA"
        next if payload[:cached]

        queries << payload[:sql].to_s.squish
      end

      result = nil
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        result = call(subject: "job", section: "rows")
      end

      items = result[:items].index_by { |item| item[:id] }
      expect(jobs).to all(satisfy { |job| items.fetch(job.id).fetch(:delivery_status) == :approved_for_local_landing })
      per_row_latest_workflow_queries = queries.grep(
        /FROM ["`]?workflows["`]? WHERE ["`]?workflows["`]?\.(?:["`]?job_id["`]?) = .*ORDER BY .*LIMIT/i
      )
      expect(per_row_latest_workflow_queries).to be_empty
    end

    it "does not query latest Workflow identity once per retry-state row" do
      3.times do
        job = Factories.job_record(user: user, repository: repo, state: "failed", failure_count: 1)
        workflow = Workflow.create!(job: job, user: user, trigger_kind: "initial", state: "failed", finished_at: 1.minute.ago)
        workflow.steps.create!(kind: "implement", position: 0, state: "failed", finished_at: 1.minute.ago)
      end

      queries = []
      callback = lambda do |_name, _started, _finished, _id, payload|
        next if payload[:name] == "SCHEMA" || payload[:cached]

        queries << payload[:sql].to_s.squish
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        call(subject: "job", section: "rows")
      end

      per_row_latest_id_queries = queries.grep(
        /SELECT MAX\(["`]?workflows["`]?\.["`]?id["`]?\).*WHERE ["`]?workflows["`]?\.["`]?job_id["`]? =/i
      )
      expect(per_row_latest_id_queries).to be_empty
    end

    it "preloads lightweight Kanban job row associations" do
      policy = instance_double(
        DeliveryPolicy,
        promotion_enabled?: false,
        hotfix_sync_enabled?: false,
        upstream_export_enabled?: true
      )
      allow(DeliveryPolicy).to receive(:for).with(repository: repo).and_return(policy)

      chat = ChatSession.create!(user: user, chat_provider: "claude")
      jobs = Array.new(3) do |index|
        job = Factories.job_record(user: user, repository: repo, issue_number: index + 11, state: "approved")
        JobPrLink.create!(job: job, role: JobPrLink::ROLE_UPSTREAM_EXPORT, pr_number: index + 20, metadata: { "pr_state" => "open" })
        proposal = ChatProposal.create!(
          chat_session: chat,
          repository: repo,
          job: job,
          slug: "proposal-#{index}",
          title: "Proposal #{index}",
          body: "x" * 20_000
        )
        ChatMessage.create!(
          chat_session: chat,
          proposal: proposal,
          role: "user",
          content: { "text" => "message body #{index}" }
        )
        job
      end

      queries = []
      callback = lambda do |_name, _started, _finished, _id, payload|
        next if payload[:name] == "SCHEMA"
        next if payload[:cached]

        queries << payload[:sql].to_s.squish
      end

      result = nil
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        payload = described_class.new(
          user: user,
          params: ActionController::Parameters.new(subject: "job", view: "kanban", kanban_limit: 5)
        )
        result = payload.send(:job_lanes_json)
      end

      items = result.flat_map { |lane| lane.fetch(:items) }.index_by { |item| item.fetch(:id) }
      expect(jobs).to all(satisfy { |job| items.fetch(job.id).fetch(:delivery_status) == :waiting_for_upstream_approval })
      expect(jobs).to all(satisfy { |job| items.fetch(job.id).dig(:source_chat, :message_id).present? })

      pr_link_queries = queries.grep(/FROM ["`]?job_pr_links["`]?/i)
      expect(pr_link_queries.size).to eq(1)
      message_queries = queries.grep(/FROM ["`]?chat_messages["`]?/i)
      expect(message_queries).not_to include(match(/SELECT ["`]?chat_messages["`]?\.\*/i))
      expect(message_queries).not_to include(match(/["`]?chat_messages["`]?\.[ "`]?content/i))
    end
  end

  describe "latest workflow progress" do
    it "reads one narrow batch for the page and refreshes on step-only changes" do
      workflows = 3.times.map do |i|
        job = Factories.job_record(user:, repository: repo, issue_number: i + 1, state: "running")
        workflow = Workflow.create!(job:, trigger_kind: "initial", state: "running")
        workflow.steps.create!(kind: "prepare", state: "running", position: 1)
        workflow.steps.create!(kind: "implement", state: "queued", position: 2)
        workflow
      end
      queries = []
      capture = lambda do |*args|
        sql = args.last[:sql]
        queries << sql if sql.match?(/SELECT .*FROM ["`]?steps["`]? .*ORDER BY .*position/i)
      end
      rows = ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
        call(subject: "job", section: "rows")[:items]
      end
      expect(queries.size).to eq(1)
      expect(rows.pluck(:latest_workflow_progress)).to eq([ { step: "prepare", completed: 0, total: 2 } ] * 3)

      workflow = workflows.first
      workflow.steps.find_by!(kind: "prepare").update_columns(state: "skipped")
      workflow.steps.find_by!(kind: "implement").update_columns(state: "running")
      item = -> { call(subject: "job", section: "rows")[:items].find { |row| row[:id] == workflow.job_id } }
      expect(item.call[:latest_workflow_progress]).to eq(step: "implement", completed: 1, total: 2)
      workflow.update_columns(state: "succeeded", finished_at: Time.current)
      expect(item.call[:latest_workflow_progress]).to be_nil
      replacement = Workflow.create!(job: workflow.job, trigger_kind: "initial", state: "running")
      expect(item.call).to include(latest_workflow_id: replacement.id, latest_workflow_progress: nil)
    end
  end

  describe "latest_workflow_started_at on job items" do
    it "exposes the started_at of the job's latest workflow, not the job's own started_at" do
      job = Factories.job_record(user: user, repository: repo, started_at: Time.zone.parse("2026-07-31T10:00:00Z"))
      Workflow.create!(job: job, trigger_kind: "initial", state: "running", started_at: Time.zone.parse("2026-07-31T11:30:00Z"))

      result = call(subject: "job", section: "rows")
      item = result[:items].find { |row| row[:id] == job.id }

      expect(item[:latest_workflow_started_at]).to eq("2026-07-31T11:30:00Z")
    end

    it "is nil when the latest workflow has not started yet" do
      job = Factories.job_record(user: user, repository: repo)
      Workflow.create!(job: job, trigger_kind: "initial", state: "queued")

      result = call(subject: "job", section: "rows")
      item = result[:items].find { |row| row[:id] == job.id }

      expect(item[:latest_workflow_started_at]).to be_nil
    end
  end

  describe "repository multiple_members on job items" do
    it "is false when the repository has a single member" do
      job = Factories.job_record(user: user, repository: repo)

      result = call(subject: "job", section: "rows")
      item = result[:items].find { |row| row[:id] == job.id }

      expect(item[:repository][:multiple_members]).to be(false)
    end

    it "is true when the repository has more than one member" do
      repo.repository_memberships.create!(user: Factories.user, role: "read")
      job = Factories.job_record(user: user, repository: repo)

      result = call(subject: "job", section: "rows")
      item = result[:items].find { |row| row[:id] == job.id }

      expect(item[:repository][:multiple_members]).to be(true)
    end
  end

  describe "backlogged job dashboard surfaces" do
    before { SmartFolder.ensure_builtins_for_subject!("job") }

    it "paginates each kanban lane with the default limit and next offset" do
      stub_const("App::DashboardPayload::KANBAN_PER_PAGE", 2)
      user.update_dashboard_kanban_lanes!(subject: :jobs, lanes: %w[backlog])
      jobs = 3.times.map do |index|
        Factories.job_record(
          user: user,
          repository: repo,
          kind: "direct",
          state: "backlog",
          issue_number: nil,
          issue_title: "Backlog #{index}",
          owner_user: user
        )
      end

      first_page = call(subject: "job", view: "kanban", scope: "mine")
      first_lane = first_page.fetch(:lanes).sole
      second_page = call(subject: "job", view: "kanban", scope: "mine", kanban_lane: "backlog", kanban_offset: first_lane.fetch(:next_offset))
      second_lane = second_page.fetch(:lanes).sole

      expect(first_lane).to include(total_count: 3, loaded_count: 2, has_more: true, next_offset: 2)
      expect(first_lane.fetch(:items).map { |item| item.fetch(:id) }).to eq(jobs.reverse.first(2).map(&:id))
      expect(second_lane).to include(total_count: 3, loaded_count: 3, has_more: false, next_offset: 3)
      expect(second_lane.fetch(:items).map { |item| item.fetch(:id) }).to eq([ jobs.first.id ])
    end

    it "places user-facing backlogged jobs in the backlog lane with dependencies and actions" do
      blocker = Factories.job_record(user: user, repository: repo, kind: "direct", state: "queued", issue_number: nil, issue_title: "Prepare schema")
      backlogged = Factories.job_record(user: user, repository: repo, kind: "direct", state: "backlog", issue_number: nil, issue_title: "Build dashboard lane", priority: "high", owner_user: user)
      infrastructure = Factories.job_record(user: user, repository: repo, kind: "main_grader", state: "backlog", issue_number: nil, issue_title: "Main grader backlog")
      dependency = JobDependency.create!(job: backlogged, depends_on_job: blocker, source: "manual", created_by_user: user)

      result = call(subject: "job", view: "kanban", scope: "mine")
      lane = result.fetch(:lanes).find { |candidate| candidate.fetch(:key) == "backlog" }
      item = lane.fetch(:items).find { |candidate| candidate.fetch(:id) == backlogged.id }

      expect(result.fetch(:items)).to be_empty
      expect(lane.fetch(:count)).to eq(1)
      expect(lane.fetch(:items).map { |candidate| candidate.fetch(:id) }).not_to include(infrastructure.id)
      expect(item).to include(
        kind: "direct",
        title: "Build dashboard lane",
        state: "backlog",
        priority: "high",
        owner_user: include(id: user.id),
        repository: include(slug: repo.slug),
        bulk_actions: include(
          retry: false,
          release_from_backlog: true,
          move_to_backlog: false,
          pause: true,
          unpause: false,
          claim: true,
          release_claim: false,
          assign_owner: true,
          set_priority: true,
          approve: false,
          close: true
        )
      )
      expect(item.fetch(:dependencies)).to contain_exactly(include(id: dependency.id, slug: blocker.slug, pending: false, succeeded: false))
      expect(item.fetch(:unsatisfied_dependency_count)).to eq(1)
      expect(item).not_to have_key(:unsatisfied_dependencies)
      expect(item.fetch(:paths)).to eq(job_path: "/jobs/#{backlogged.id}")
    end

    it "keeps the backlogged jobs SmartFolder user-facing and owner scoped" do
      mine = Factories.job_record(user: user, repository: repo, kind: "direct", state: "backlog", issue_number: nil, owner_user: user)
      Factories.job_record(user: user, repository: repo, kind: "main_grader", state: "backlog", issue_number: nil, owner_user: user)
      Factories.job_record(user: user, repository: repo, kind: "direct", state: "backlog", issue_number: nil, owner_user: Factories.user)
      folder = SmartFolder.for_subject(:job).find_by!(name: "Backlog")

      result = call(subject: "job", smart_folder_id: folder.id, scope: "team")

      expect(folder.visibility).to eq(:when_present)
      expect(folder.filter).to eq(SmartFolder.user_job_attention_preset_filter("backlog"))
      expect(result.fetch(:items).map { |item| item.fetch(:id) }).to contain_exactly(mine.id)
      expect(result.fetch(:smart_folders).find { |candidate| candidate.fetch(:id) == folder.id }).to include(
        key: "backlogged_jobs",
        visibility: "when_present",
        count: 1,
        count_capped: false,
        active: true
      )
    end

    it "surfaces the Backlog SmartFolder automatically once the current user has a matching backlog Job" do
      Factories.job_record(user: user, repository: repo, kind: "direct", state: "backlog", issue_number: nil, owner_user: user)

      result = call(subject: "job")

      folder = result.fetch(:smart_folders).find { |candidate| candidate.fetch(:key) == "backlogged_jobs" }
      expect(folder).to include(count: 1, count_capped: false, subject_type: "job")
    end

    it "marks a job SmartFolder's count as capped once the true count meets the configured cap" do
      stub_const("SmartFolder::COUNT_CAP", 2)
      2.times { |n| Factories.job_record(user: user, repository: repo, kind: "direct", state: "backlog", issue_number: nil, owner_user: user) }
      folder = SmartFolder.for_subject(:job).find_by!(name: "Backlog")

      result = call(subject: "job", smart_folder_id: folder.id, scope: "team")

      capped_folder = result.fetch(:smart_folders).find { |candidate| candidate.fetch(:id) == folder.id }
      expect(capped_folder).to include(count: 2, count_capped: true)
    end

    it "hides the Backlog SmartFolder when the current user has no backlog Jobs" do
      result = call(subject: "job")

      folder = result.fetch(:smart_folders).find { |candidate| candidate.fetch(:key) == "backlogged_jobs" }
      expect(folder).to be_nil
    end

    it "navigates the Backlog SmartFolder to the backlog-filtered Job list" do
      backlogged = Factories.job_record(user: user, repository: repo, kind: "direct", state: "backlog", issue_number: nil, owner_user: user)

      result = call(subject: "job")
      folder = result.fetch(:smart_folders).find { |candidate| candidate.fetch(:key) == "backlogged_jobs" }
      followed = call(subject: "job", smart_folder_id: folder.fetch(:id))

      expect(followed.fetch(:items).map { |item| item.fetch(:id) }).to contain_exactly(backlogged.id)
    end
  end

  describe "kanban lane classification for overridden dependencies" do
    it "places an override-started, queued job in the queued lane, not blocked" do
      user.update_dashboard_kanban_lanes!(subject: :jobs, lanes: %w[queued blocked])
      blocker_one = Factories.job_record(user: user, repository: repo, state: "approved", approved_at: Time.current)
      blocker_two = Factories.job_record(user: user, repository: repo, state: "approved", approved_at: Time.current)
      job = Factories.job_record(user: user, repository: repo, kind: "direct", state: "queued", issue_number: nil)
      JobDependency.create!(job: job, depends_on_job: blocker_one, source: "manual", created_by_user: user)
      JobDependency.create!(job: job, depends_on_job: blocker_two, source: "manual", created_by_user: user)
      job.update!(dependencies_overridden_at: Time.current, dependencies_overridden_by_user: user)

      result = call(subject: "job", view: "kanban", scope: "mine")

      queued_lane = result.fetch(:lanes).find { |candidate| candidate.fetch(:key) == "queued" }
      blocked_lane = result.fetch(:lanes).find { |candidate| candidate.fetch(:key) == "blocked" }

      expect(queued_lane.fetch(:items).map { |item| item.fetch(:id) }).to include(job.id)
      expect(blocked_lane.fetch(:items).map { |item| item.fetch(:id) }).not_to include(job.id)
      expect(queued_lane.fetch(:items).find { |item| item.fetch(:id) == job.id }).to include(unsatisfied_dependency_count: 0)
    end

    it "counts an unreleased epic gate without adding a fake dependency row" do
      user.update_dashboard_kanban_lanes!(subject: :jobs, lanes: %w[queued blocked])
      epic = Factories.epic(user: user, repository: repo, state: "ready")
      job = Factories.job_record(user: user, repository: repo, epic: epic, state: "queued")

      result = call(subject: "job", view: "kanban", scope: "mine")
      blocked_lane = result.fetch(:lanes).find { |candidate| candidate.fetch(:key) == "blocked" }
      item = blocked_lane.fetch(:items).find { |candidate| candidate.fetch(:id) == job.id }

      expect(item.fetch(:dependencies)).to be_empty
      expect(item.fetch(:unsatisfied_dependency_count)).to eq(1)
    end

    it "moves a released child to Queued while its stored state catches up" do
      user.update_dashboard_kanban_lanes!(subject: :jobs, lanes: %w[queued blocked])
      epic = Factories.epic(repository: repo, state: "in_progress")
      parent = Factories.job_record(repository: repo, epic: epic, state: "implemented", branch_name: "base", pr_number: 7)
      parent.runs.create!(trigger_kind: "initial", agent_provider: parent.agent_provider, head_sha: "a" * 40)
      child = Factories.job_record(repository: repo, epic: epic, state: "blocked_by_epic")
      JobDependency.create!(job: child, depends_on_job: parent, source: "manual")

      lanes = call(subject: "job", view: "kanban", section: "rows")[:lanes].index_by { |lane| lane[:key] }
      expect(lanes["blocked"][:total_count]).to eq(0)
      expect(lanes["queued"][:items]).to contain_exactly(include(id: child.id, unsatisfied_dependency_count: 0))
      expect(call(subject: "epic", view: "list", section: "rows")[:items]).to contain_exactly(include(id: epic.id, blocked_child_count: 0))
    end

    it "batches dependency queries used to classify all candidate jobs" do
      user.update_dashboard_kanban_lanes!(subject: :jobs, lanes: %w[queued blocked])
      blocker = Factories.job_record(user: user, repository: repo, state: "running")
      4.times do
        job = Factories.job_record(user: user, repository: repo, state: "queued")
        JobDependency.create!(job: job, depends_on_job: blocker, source: "manual", created_by_user: user)
      end

      dependency_queries = 0
      subscriber = lambda do |_name, _started, _finished, _id, payload|
        sql = payload[:sql].to_s
        dependency_queries += 1 if sql.match?(/\ASELECT/i) && sql.include?("job_dependencies")
      end

      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        call(subject: "job", view: "kanban", scope: "mine")
      end

      expect(dependency_queries).to be <= 2
    end
  end

  describe "active workflow trigger on job items" do
    it "uses preloaded active workflow trigger data for running jobs" do
      job = Factories.job_record(user: user, repository: repo, state: "running")
      workflow = Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "running", started_at: Time.current)
      backfill_work_unit(workflow)

      allow_any_instance_of(Job).to receive(:active_workflow_trigger_kind).and_raise("unexpected fallback query")

      result = call(subject: "job", section: "rows")
      item = result[:items].find { |row| row[:id] == job.id }

      expect(item[:active_workflow_trigger_kind]).to eq("chat_feedback")
    end

    it "derives visible-page WorkUnit runtime facts from one ownership snapshot" do
      job = Factories.job_record(user: user, repository: repo, state: "running")
      workflow = Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "running", started_at: Time.current)
      backfill_work_unit(workflow)

      allow(WorkUnits::Ownership).to receive(:snapshot_for_job_ids).and_call_original
      allow(WorkUnits::Ownership).to receive(:runnable_unit_job_ids).and_call_original
      allow(WorkUnits::Ownership).to receive(:running_unit_job_ids).and_call_original
      allow(WorkUnits::Ownership).to receive(:blocked_job_ids).and_call_original
      allow(WorkUnits::Ownership).to receive(:active_trigger_kinds_by_job_id).and_call_original
      allow(WorkUnits::Ownership).to receive(:active_repair_work_by_job_id).and_call_original

      result = call(subject: "job", section: "rows")
      item = result[:items].find { |row| row[:id] == job.id }

      expect(item[:summary_state]).to eq("repairing")
      expect(item[:active_workflow_trigger_kind]).to eq("chat_feedback")
      expect(WorkUnits::Ownership).to have_received(:snapshot_for_job_ids).with([ job.id ]).once
      expect(WorkUnits::Ownership).not_to have_received(:runnable_unit_job_ids)
      expect(WorkUnits::Ownership).not_to have_received(:running_unit_job_ids)
      expect(WorkUnits::Ownership).not_to have_received(:blocked_job_ids)
      expect(WorkUnits::Ownership).not_to have_received(:active_trigger_kinds_by_job_id)
      expect(WorkUnits::Ownership).not_to have_received(:active_repair_work_by_job_id)
    end

    it "keeps merged jobs merged even when diagnostic WorkUnits look blocked" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "ci_failure", state: "running", started_at: Time.current)
      backfill_work_unit(workflow, state: "blocked", blocked_reason: "admission_control")
      job.update!(state: "closed", closure_reason: "pr_merged", finished_at: Time.current)

      payload = described_class.new(user: user, params: ActionController::Parameters.new(subject: "job", section: "rows"))

      expect(payload.send(:summary_state, job)).to eq("merged")
    end
  end

  describe "start-blocked row data" do
    it "only scans start-blocked workflow artifacts for the current job page" do
      visible = Factories.job_record(user: user, repository: repo, state: "queued")
      unrelated = Factories.job_record(user: user, repository: repo, state: "queued")
      visible_workflow = Workflow.create!(
        job: visible,
        trigger_kind: "initial",
        state: "queued",
        artifacts: { "start_blocked_reason" => "admission_control" }
      )
      backfill_work_unit(visible_workflow, state: "blocked", blocked_reason: "admission_control")
      Workflow.create!(
        job: unrelated,
        trigger_kind: "initial",
        state: "queued",
        artifacts: { "start_blocked_reason" => "main_branch_broken" }
      )

      payload = described_class.new(user: user, params: ActionController::Parameters.new(subject: "job", section: "rows"))
      payload.instance_variable_set(:@current_jobs, [ visible ])

      result = payload.send(:start_blocked_data_by_job_id)

      expect(result.keys).to eq([ visible.id ])
      expect(result.dig(visible.id, :reason)).to eq("admission_control")
    end
  end

  describe "default inbox view" do
    # Builtins are seeded by the service on each call, but we need them available
    # for assertions before the second call, so ensure them explicitly.
    before { SmartFolder.ensure_builtins_for_subject!("job") }

    let(:inbox_folder) { SmartFolder.find_builtin_by_attention("inbox") }

    it "reports the inbox SmartFolder's ID as active_smart_folder_id" do
      result = call(subject: "job", view: "list")
      expect(result[:active_smart_folder_id]).to eq(inbox_folder.id)
    end

    it "looks up the default inbox folder only once per call, not once per consumer" do
      allow(SmartFolder).to receive(:find_builtin_by_attention).and_call_original

      call(subject: "job", view: "list", section: "full")

      expect(SmartFolder).to have_received(:find_builtin_by_attention).once
    end

    it "reads sort preferences from the inbox folder's slot (round-trip)" do
      # The frontend saves sort preferences keyed by active_smart_folder_id.
      # On the default inbox view that is inbox_folder.id, so we write there.
      user.update_dashboard_folder_preferences!(
        subject: "job",
        smart_folder_id: inbox_folder.id,
        sort_column: "started_at",
        sort_direction: "asc"
      )

      result = call(subject: "job", view: "list")

      # active_folder_key_for_prefs must resolve to inbox_folder.id so the
      # preference slot written above is actually read back here.
      expect(result[:preferences][:sort]).to include(column: "started_at", direction: "asc")
    end

    it "does not bleed inbox folder preferences into the key-null slot" do
      # Preferences saved under the inbox folder's numeric ID must not affect
      # reads keyed by "null" (explicit smart_folder_id=nil in the URL).
      user.update_dashboard_folder_preferences!(
        subject: "job",
        smart_folder_id: inbox_folder.id,
        sort_column: "started_at",
        sort_direction: "asc"
      )

      # An explicit smart_folder_id=nil in params means "no folder" — should
      # NOT see the inbox-keyed preference.
      result = call(subject: "job", view: "list", smart_folder_id: nil)

      default_column = User::DASHBOARD_SORT_DEFAULTS.fetch("job").fetch("column")
      expect(result[:preferences][:sort]).to include(column: default_column)
    end

    it "does not activate inbox default when a filter param is present" do
      result = call(subject: "job", view: "list", "q" => "state:running")
      # With a filter param, default_inbox_smart_folder? is false;
      # active_smart_folder should be nil (no inbox fallback).
      expect(result[:active_smart_folder_id]).to be_nil
    end

    it "keeps folder-specific chrome fields out of rows payloads" do
      user.update_dashboard_folder_preferences!(
        subject: "job",
        smart_folder_id: inbox_folder.id,
        sort_column: "started_at",
        sort_direction: "asc"
      )

      result = call(subject: "job", view: "list", section: "rows")

      expect(result).not_to include(:active_smart_folder_id, :active_smart_folder_filter, :filter, :preferences, :controls)
      expect(result).not_to have_key(:smart_folders)
    end
  end

  describe "priority sort" do
    let(:urgent_job) { Factories.job_record(user: user, repository: repo, priority: "urgent") }
    let(:high_job) { Factories.job_record(user: user, repository: repo, priority: "high") }
    let(:medium_job) { Factories.job_record(user: user, repository: repo, priority: "medium") }
    let(:low_job) { Factories.job_record(user: user, repository: repo, priority: "low") }

    before { [ urgent_job, high_job, medium_job, low_job ] }

    it "sorts ascending: urgent first, then high, medium, low" do
      result = call(subject: "job", sort_column: "priority", sort_direction: "asc")
      ids = result[:items].map { |j| j[:id] }
      expect(ids.index(urgent_job.id)).to be < ids.index(high_job.id)
      expect(ids.index(high_job.id)).to be < ids.index(medium_job.id)
      expect(ids.index(medium_job.id)).to be < ids.index(low_job.id)
    end

    it "sorts descending: low first, then medium, high, urgent" do
      result = call(subject: "job", sort_column: "priority", sort_direction: "desc")
      ids = result[:items].map { |j| j[:id] }
      expect(ids.index(low_job.id)).to be < ids.index(medium_job.id)
      expect(ids.index(medium_job.id)).to be < ids.index(high_job.id)
      expect(ids.index(high_job.id)).to be < ids.index(urgent_job.id)
    end

    it "exposes priority as a sortable column in controls" do
      result = call(subject: "job")
      expect(result[:controls][:sort_columns]).to include("priority")
    end

    it "exposes priority as an optional column" do
      result = call(subject: "job")
      optional_keys = result[:controls][:columns][:optional].map { |c| c[:key] }
      expect(optional_keys).to include("priority")
    end
  end

  describe "commits_behind_base column" do
    let(:far_behind_job) { Factories.job_record(user: user, repository: repo).tap { |j| j.update_columns(commits_behind_base: 55) } }
    let(:slightly_behind_job) { Factories.job_record(user: user, repository: repo).tap { |j| j.update_columns(commits_behind_base: 5) } }
    let(:current_job) { Factories.job_record(user: user, repository: repo).tap { |j| j.update_columns(commits_behind_base: 0) } }
    let(:unknown_job) { Factories.job_record(user: user, repository: repo) }

    before { [ far_behind_job, slightly_behind_job, current_job, unknown_job ] }

    it "serializes commits_behind_base in each job item" do
      result = call(subject: "job")
      item = result[:items].find { |j| j[:id] == far_behind_job.id }
      expect(item[:commits_behind_base]).to eq(55)
    end

    it "serializes nil for jobs with no commits_behind_base" do
      result = call(subject: "job")
      item = result[:items].find { |j| j[:id] == unknown_job.id }
      expect(item[:commits_behind_base]).to be_nil
    end

    it "exposes commits_behind_base as an optional column" do
      result = call(subject: "job")
      optional_keys = result[:controls][:columns][:optional].map { |c| c[:key] }
      expect(optional_keys).to include("commits_behind_base")
    end

    it "exposes commits_behind_base as a sortable column in controls" do
      result = call(subject: "job")
      expect(result[:controls][:sort_columns]).to include("commits_behind_base")
    end

    it "sorts ascending: lowest commits_behind_base first, nulls last" do
      result = call(subject: "job", sort_column: "commits_behind_base", sort_direction: "asc")
      ids = result[:items].map { |j| j[:id] }
      expect(ids.index(current_job.id)).to be < ids.index(slightly_behind_job.id)
      expect(ids.index(slightly_behind_job.id)).to be < ids.index(far_behind_job.id)
      expect(ids.index(far_behind_job.id)).to be < ids.index(unknown_job.id)
    end

    it "sorts descending: highest commits_behind_base first, nulls last" do
      result = call(subject: "job", sort_column: "commits_behind_base", sort_direction: "desc")
      ids = result[:items].map { |j| j[:id] }
      expect(ids.index(far_behind_job.id)).to be < ids.index(slightly_behind_job.id)
      expect(ids.index(slightly_behind_job.id)).to be < ids.index(current_job.id)
      expect(ids.index(current_job.id)).to be < ids.index(unknown_job.id)
    end
  end

  describe "dashboard parity columns" do
    it "exposes requested job fields as column options and sortable columns alongside matching filters" do
      result = call(subject: "job", section: "controls")

      optional_columns = result.dig(:controls, :columns, :optional).map { |column| column.fetch(:key) }
      filter_fields = result.dig(:controls, :filter_schema).map { |field| field[:field] || field.fetch("field") }

      expect(optional_columns).to include(
        "kind", "job_type", "agent_provider", "closure_reason", "triaging_reason", "validity",
        "pr_number", "issue_number", "branch_name", "claimed_by", "claimed_at",
        "manual_pause_state", "needs_attention_reason"
      )
      expect(result.dig(:controls, :sort_columns)).to include(
        "kind", "job_type", "agent_provider", "closure_reason", "triaging_reason", "validity",
        "pr_number", "issue_number", "branch_name", "claimed_by", "claimed_at",
        "manual_pause_state", "needs_attention_reason", "workflows_count"
      )
      expect(filter_fields).to include(
        "kind", "job_type", "agent_provider", "closure_reason", "triaging_reason", "validity",
        "pr_number", "issue_number", "branch_name", "proposer"
      )
    end

    it "serializes and sorts epic dependency and child progress metrics" do
      blocked_dependency = Factories.job_record(user: user, repository: repo, state: "running")
      slow_epic = Factories.epic(user: user, repository: repo, title: "Slow road", state: "in_progress")
      fast_epic = Factories.epic(user: user, repository: repo, title: "Fast road", state: "in_progress")
      blocked_child = Factories.job_record(user: user, repository: repo, epic: slow_epic, state: "queued")
      JobDependency.create!(job: blocked_child, depends_on_job: blocked_dependency, source: "manual")
      EpicDependency.create!(epic: slow_epic, depends_on_job: blocked_dependency)
      Factories.job_record(user: user, repository: repo, epic: slow_epic, state: "running")
      Factories.job_record(user: user, repository: repo, epic: fast_epic, state: "closed", closure_reason: "pr_merged")

      rows = call(subject: "epic", view: "list", section: "rows", sort_column: "child_progress_percent", sort_direction: "desc")
      fast_item = rows[:items].find { |item| item[:id] == fast_epic.id }
      slow_item = rows[:items].find { |item| item[:id] == slow_epic.id }

      expect(rows[:items].map { |item| item[:id] }.first).to eq(fast_epic.id)
      expect(fast_item).to include(open_child_count: 0, blocked_child_count: 0, dependency_count: 0)
      expect(slow_item).to include(open_child_count: 2, blocked_child_count: 2, dependency_count: 1)
    end

    it "counts overlapping historical explicit and derived Epic dependencies once" do
      upstream = Factories.epic(user: user, repository: repo, title: "Marble delivery")
      dependent = Factories.epic(user: user, repository: repo, title: "Forum restoration", state: "in_progress")
      job_blocker = Factories.job_record(user: user, repository: repo, state: "running")
      now = Time.current
      EpicDependency.insert_all!([
        { epic_id: dependent.id, depends_on_epic_id: upstream.id, depends_on_job_id: nil, derived: false, created_at: now, updated_at: now },
        { epic_id: dependent.id, depends_on_epic_id: upstream.id, depends_on_job_id: nil, derived: true, created_at: now, updated_at: now },
        { epic_id: dependent.id, depends_on_epic_id: nil, depends_on_job_id: job_blocker.id, derived: false, created_at: now, updated_at: now }
      ])

      # The rows section is served for the list view; without it the board
      # view answers with no rows at all.
      rows = call(subject: "epic", view: "list", section: "rows")
      item = rows[:items].find { |row| row[:id] == dependent.id }

      expect(item).to include(dependency_count: 2, has_epic_dependency: true)
    end

    it "counts blocked epic children with the same semantics as unsatisfied dependencies" do
      epic = Factories.epic(user: user, repository: repo, title: "Dependency semantics", state: "in_progress")
      external_blocker = Factories.job_record(user: user, repository: repo, state: "queued")
      cancelled_dependency = Factories.job_record(user: user, repository: repo, state: "closed", closure_reason: "cancelled")
      approved_same_epic = Factories.job_record(user: user, repository: repo, epic: epic, state: "approved")
      landing_same_epic = Factories.job_record(user: user, repository: repo, epic: epic, state: "landing")

      blocked_child = Factories.job_record(user: user, repository: repo, epic: epic, state: "queued")
      JobDependency.create!(job: blocked_child, depends_on_job: external_blocker, source: "manual")

      overridden_child = Factories.job_record(
        user: user,
        repository: repo,
        epic: epic,
        state: "queued",
        dependencies_overridden_at: Time.current
      )
      JobDependency.create!(job: overridden_child, depends_on_job: external_blocker, source: "manual")

      closed_mode_child = Factories.job_record(user: user, repository: repo, epic: epic, state: "queued")
      JobDependency.create!(
        job: closed_mode_child,
        depends_on_job: cancelled_dependency,
        source: "manual",
        satisfaction_mode: "closed"
      )

      landed_without_evidence = Factories.job_record(user: user, repository: repo, state: "closed", closure_reason: "pr_merged")
      waiting_for_landing_child = Factories.job_record(user: user, repository: repo, epic: epic, state: "queued")
      JobDependency.create!(
        job: waiting_for_landing_child,
        depends_on_job: landed_without_evidence,
        source: "manual",
        satisfaction_mode: "landed"
      )
      landed_with_evidence = Factories.job_record(
        user: user,
        repository: repo,
        state: "closed",
        closure_reason: "pr_merged",
        landed_sha: "landed123"
      )
      released_after_landing_child = Factories.job_record(user: user, repository: repo, epic: epic, state: "queued")
      JobDependency.create!(
        job: released_after_landing_child,
        depends_on_job: landed_with_evidence,
        source: "manual",
        satisfaction_mode: "landed"
      )

      staging = SyrusYml::DeploymentStage.new(name: "staging", label: "Staging", tag: "staging", tag_pattern: nil)
      allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repo).and_return(
        RepoDeploymentStagesReader::Result.new(stages: [ staging ], source: ".syrus.yml", note: nil)
      )
      deployed_dependency = Factories.job_record(user: user, repository: repo, state: "closed", closure_reason: "pr_merged")
      pending_deployment_dependency = Factories.job_record(user: user, repository: repo, state: "closed", closure_reason: "pr_merged")
      waiting_for_stage_child = Factories.job_record(user: user, repository: repo, epic: epic, state: "queued")
      JobDependency.create!(
        job: waiting_for_stage_child,
        depends_on_job: pending_deployment_dependency,
        source: "manual",
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )
      reached_stage_child = Factories.job_record(user: user, repository: repo, epic: epic, state: "queued")
      JobDependency.create!(
        job: reached_stage_child,
        depends_on_job: deployed_dependency,
        source: "manual",
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )
      deployed_dependency.deployment_stage_statuses.create!(stage_name: "staging", reached_at: Time.current)

      approved_child = Factories.job_record(user: user, repository: repo, epic: epic, state: "queued")
      JobDependency.create!(job: approved_child, depends_on_job: approved_same_epic, source: "manual")

      landing_child = Factories.job_record(user: user, repository: repo, epic: epic, state: "queued")
      JobDependency.create!(job: landing_child, depends_on_job: landing_same_epic, source: "manual")

      held_epic = Factories.epic(user: user, repository: repo, title: "Not released yet", state: "ready")
      Factories.job_record(user: user, repository: repo, epic: held_epic, state: "queued")

      rows = call(subject: "epic", view: "list", section: "rows", sort_column: "blocked_child_count", sort_direction: "desc")
      semantic_item = rows[:items].find { |item| item[:id] == epic.id }
      held_item = rows[:items].find { |item| item[:id] == held_epic.id }

      expect(semantic_item[:blocked_child_count]).to eq(3)
      expect(held_item[:blocked_child_count]).to eq(1)
    end

    it "omits workflow runtime cleanup and worker details from compact rows" do
      low_job = Factories.job_record(user: user, repository: repo, issue_title: "Few runs")
      high_job = Factories.job_record(user: user, repository: repo, issue_title: "Many runs")
      low = Workflow.create!(job: low_job, trigger_kind: "initial", state: "failed", failure_reason: "one failed", worker_hostname: "worker-a", worker_storage_key: "store-a")
      high = Workflow.create!(job: high_job, trigger_kind: "retry", state: "failed", failure_reason: "two failed", worker_hostname: "worker-b", worker_storage_key: "store-b")
      low_step = Step.create!(workflow: low, kind: "implement", position: 1, state: "failed")
      high_step = Step.create!(workflow: high, kind: "implement", position: 1, state: "failed")
      Run.create!(job: low_job, user: user, step: low_step, trigger_kind: "initial", state: "failed")
      2.times { Run.create!(job: high_job, user: user, step: high_step, trigger_kind: "retry", state: "failed") }

      rows = call(subject: "workflow", section: "rows")
      high_item = rows[:items].find { |item| item[:id] == high.id }

      expect(high_item).to include(failure_reason: "two failed")
      expect(high_item).not_to include(:run_count, :worker_hostname, :worker_storage_key, :cleaned_up_at)
    end
  end

  describe "deployment column" do
    let(:staging) { SyrusYml::DeploymentStage.new(name: "staging", label: "On Staging", tag: "staging", tag_pattern: nil) }
    let(:production) { SyrusYml::DeploymentStage.new(name: "production", label: "In Production", tag: "production", tag_pattern: nil) }

    before do
      allow(RepoDeploymentStagesReader).to receive(:for_repository).and_return(
        RepoDeploymentStagesReader::Result.new(stages: [ staging, production ], source: ".syrus.yml", note: nil)
      )
    end

    it "exposes deployment as an optional job column" do
      result = call(subject: "job")
      optional_keys = result[:controls][:columns][:optional].map { |c| c[:key] }

      expect(optional_keys).to include("deployment")
    end

    it "serializes the furthest configured deployment stage reached" do
      job = Factories.job_record(user: user, repository: repo, landed_sha: "abc123")
      job.deployment_stage_statuses.create!(stage_name: "staging", reached_at: Time.zone.parse("2026-07-30T12:00:00Z"))
      job.deployment_stage_statuses.create!(stage_name: "production", reached_at: Time.zone.parse("2026-07-30T13:00:00Z"))

      result = call(subject: "job")
      item = result[:items].find { |i| i[:id] == job.id }

      expect(item[:latest_deployment_stage]).to eq(
        name: "production",
        label: "In Production",
        scope: "repository",
        reached_at: "2026-07-30T13:00:00Z"
      )
    end

    it "serializes nil when deployment stages are configured but none are reached" do
      job = Factories.job_record(user: user, repository: repo, landed_sha: "abc123")

      result = call(subject: "job")
      item = result[:items].find { |i| i[:id] == job.id }

      expect(item).to include(latest_deployment_stage: nil)
    end
  end

  describe "landing queue blocker job entries" do
    before { SmartFolder.ensure_builtins_for_subject!("job") }

    let(:landing_queue_folder) { SmartFolder.find_builtin_by_attention("landing_queue") }
    let(:blocker_repo) { Factories.repository(user: user) }

    it "includes repository, latest workflow fields, and timestamps for blocker jobs in landing queue entries" do
      blocker_job = Factories.job_record(user: user, repository: blocker_repo, state: "implemented", issue_number: 20, issue_title: "Blocker")
      workflow = Workflow.create!(job: blocker_job, trigger_kind: "initial", state: "failed")

      approved_job = Factories.job_record(user: user, repository: repo, state: "implemented")
      approved_job.approve!(via: "github_review")

      JobDependency.create!(job: approved_job, depends_on_job: blocker_job, source: "manual", created_by_user: user)
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)
      entries = result.dig(:landing_queue, :entries)
      blocker_entry = entries&.flat_map { |e| e[:blocker_jobs] }&.find { |b| b[:id] == blocker_job.id }

      expect(blocker_entry).to include(
        id: blocker_job.id,
        work_status: hash_including(effective_state: "implemented"),
        repository: hash_including(id: blocker_repo.id, slug: blocker_repo.slug),
        latest_workflow_id: workflow.id,
        latest_workflow_state: "failed",
        latest_workflow_trigger_kind: "initial",
        created_at: blocker_job.created_at.iso8601
      )
    end

    it "limits cached blocker statuses, dependency edges and bundle counts to visible Jobs" do
      other = Factories.user
      blocker_repo.repository_memberships.create!(user: other, role: "read")
      hidden = Factories.job_record(user: other, repository: Factories.repository(user: other), state: "landing")
      visible = Factories.job_record(user: user, repository: blocker_repo, state: "landing", landing_failure_reason: "Checks failed")
      Job.where(id: [ hidden.id, visible.id ]).update_all(landing_queue_entry_key: "job_bundle:9")
      queued = Factories.job_record(user: user, repository: repo, state: "approved")
      queued.update_columns(
        landing_queue_blocker_job_ids: [ hidden.id, visible.id ],
        landing_queue_dependency_edges: [ hidden, visible ].map { |job| { from_job_id: job.id, to_job_id: queued.id } }
      )
      payload = described_class.new(user: user, params: ActionController::Parameters.new(subject: "job"))
      allow(payload).to receive(:current_landing_queue_jobs).and_return([ queued.reload ])
      allow(payload).to receive(:landing_queue_visible?).and_return(true)

      entry = payload.send(:landing_queue_entries_json).sole
      expect(entry[:blocker_jobs].sole).to include(
        id: visible.id, bundle_other_job_count: 0, landing_failure_reason: "Checks failed",
        repository: hash_including(multiple_members: true), work_status: hash_including(effective_state: "landing_failed")
      )
      expect(entry[:dependency_edges]).to eq([ { "from_job_id" => visible.id, "to_job_id" => queued.id } ])
    end

    it "reports a bundle-other-job-count for a blocker that's landing as part of a job bundle" do
      a = Factories.job_record(user: user, repository: blocker_repo, state: "landing", issue_number: 21, issue_title: "Bundle member A", pr_number: 201)
      b = Factories.job_record(user: user, repository: blocker_repo, state: "landing", issue_number: 22, issue_title: "Bundle member B", pr_number: 202)
      train = MergeTrain.create!(repository: blocker_repo, base_branch: blocker_repo.default_branch, priority: "medium")
      MergeTrainMember.create!(merge_train: train, job: a, position: 0)
      MergeTrainMember.create!(merge_train: train, job: b, position: 1)

      approved_job = Factories.job_record(user: user, repository: repo, state: "implemented")
      approved_job.approve!(via: "github_review")
      JobDependency.create!(job: approved_job, depends_on_job: a, source: "manual", created_by_user: user)
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)
      entries = result.dig(:landing_queue, :entries)
      blocker_entry = entries&.flat_map { |e| e[:blocker_jobs] }&.find { |blocker| blocker[:id] == a.id }

      expect(blocker_entry).to include(bundle_other_job_count: 1)
      expect(blocker_entry).not_to have_key(:epic_id)
    end

    it "reports a merge-train start blocker as a blocked reason" do
      epic = Factories.epic(user: user, repository: repo, state: "in_progress")
      first = Factories.job_record(user: user, repository: repo, epic: epic, state: "landing", pr_number: 101)
      tip = Factories.job_record(user: user, repository: repo, epic: epic, state: "landing", pr_number: 102)
      train = MergeTrain.create!(epic: epic, repository: repo, base_branch: repo.default_branch)
      MergeTrainMember.create!(merge_train: train, job: first, position: 0)
      MergeTrainMember.create!(merge_train: train, job: tip, position: 1)
      workflow = Workflow.create!(
        job: tip,
        trigger_kind: "merge_train",
        state: "queued",
        artifacts: { "merge_train_id" => train.id, "start_blocked_reason" => "urgent_job_active" }
      )
      backfill_work_unit(workflow, state: "blocked", blocked_reason: "urgent_job_active")

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)
      items = result[:items].index_by { |item| item[:id] }

      expect(items.fetch(first.id)[:landing_queue_blocked_reason]).to eq("Merge train queued: urgent job active")
      expect(items.fetch(first.id)[:landing_queue_wait_reason]).to be_nil
      expect(items.fetch(tip.id)[:landing_queue_blocked_reason]).to eq("Merge train queued: urgent job active")
      expect(items.fetch(tip.id)[:landing_queue_wait_reason]).to be_nil
    end

    it "reports a member-owned merge-train blocker without relying on workflow artifacts" do
      epic = Factories.epic(user: user, repository: repo, state: "in_progress")
      first = Factories.job_record(user: user, repository: repo, epic: epic, state: "landing", pr_number: 101)
      tip = Factories.job_record(user: user, repository: repo, epic: epic, state: "landing", pr_number: 102)
      train = MergeTrain.create!(epic: epic, repository: repo, base_branch: repo.default_branch)
      MergeTrainMember.create!(merge_train: train, job: first, position: 0)
      MergeTrainMember.create!(merge_train: train, job: tip, position: 1)
      intent = WorkIntent.create!(
        kind: "merge_train",
        state: "requested",
        repository: repo,
        scope_type: "job",
        scope_id: first.id,
        actor: user,
        source_type: "spec"
      )
      workflow = Workflow.create!(
        job: tip,
        trigger_kind: "merge_train",
        state: "succeeded",
        artifacts: { "merge_train_id" => train.id }
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "merge_train",
        state: "blocked",
        repository: repo,
        scope_type: "job",
        scope_id: first.id,
        workflow: workflow,
        blocked_reason: "urgent_job_active"
      )
      unit.work_unit_members.create!(job: first, role: "primary")
      unit.work_unit_members.create!(job: tip, role: "member")

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)
      items = result[:items].index_by { |item| item[:id] }

      expect(items.fetch(first.id)[:landing_queue_blocked_reason]).to eq("Merge train queued: urgent job active")
      expect(items.fetch(first.id)[:landing_queue_wait_reason]).to be_nil
      expect(items.fetch(tip.id)[:landing_queue_blocked_reason]).to eq("Merge train queued: urgent job active")
      expect(items.fetch(tip.id)[:landing_queue_wait_reason]).to be_nil
    end

    it "reports ordinary Epic merge-train participation as neutral queue status" do
      repo.update!(auto_merge_enabled: true)
      epic = Factories.epic(user: user, repository: repo, state: "in_progress")
      child = Factories.job_record(user: user, repository: repo, epic: epic, state: "implemented", pr_number: 101)
      child.approve!(via: "github_review")
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)
      item = result[:items].find { |row| row[:id] == child.id }

      expect(item[:landing_queue_blocked_reason]).to be_nil
      expect(item[:landing_queue_wait_reason]).to eq({ "key" => "waiting_epic_merge_train" })
      expect(child.reload.landing_queue_blocked_reason).to eq({ "key" => "waiting_epic_merge_train" })
      expect(result.dig(:landing_queue, :status, :title)).to eq("Landing queue is waiting for an Epic merge-train.")
      expect(result.dig(:landing_queue, :status, :summary)).to include("is approved, but its Epic is not ready to land yet")
      expect(result.dig(:landing_queue, :status, :summary)).not_to include("should pick it up shortly")
    end

    # Regression: an Epic gained new child Jobs after its first five were
    # approved. The approved Jobs were first in line, the new ones still
    # running, and the status told the operator the processor "should pick it
    # up shortly" for half an hour -- the Epic was correctly waiting for its
    # unfinished members, but nothing said so.
    it "says an approved Epic is waiting for its unfinished members, not about to dispatch" do
      repo.update!(auto_merge_enabled: true)
      epic = Factories.epic(user: user, repository: repo, state: "in_progress")
      first = Factories.job_record(user: user, repository: repo, epic: epic, state: "implemented", pr_number: 101)
      first.approve!(via: "github_review")
      Factories.job_record(user: user, repository: repo, epic: epic, parent_job: first, state: "running")
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)

      expect(result.dig(:landing_queue, :status, :summary)).not_to include("should pick it up shortly")
      expect(result.dig(:landing_queue, :status, :title)).to eq("Landing queue is waiting for an Epic merge-train.")
      expect(result.dig(:landing_queue, :status, :summary)).to include("is approved, but 1 Epic member is still unfinished")
    end

    it "reports merge-train waits instead of sequential blockers for an approved linear Epic" do
      repo.update!(auto_merge_enabled: true)
      epic = Factories.epic(user: user, repository: repo, state: "in_progress")
      first = Factories.job_record(user: user, repository: repo, epic: epic, state: "implemented", pr_number: 101)
      second = Factories.job_record(user: user, repository: repo, epic: epic, parent_job: first, state: "implemented", pr_number: 102)
      third = Factories.job_record(user: user, repository: repo, epic: epic, parent_job: second, state: "implemented", pr_number: 103)
      [ first, second, third ].each { |job| job.approve!(via: "github_review") }
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)
      items = result[:items].index_by { |item| item[:id] }

      expect(items.values_at(first.id, second.id, third.id).map { |item| item[:landing_queue_blocked_reason] }).to all(be_nil)
      expect(items.values_at(first.id, second.id, third.id).map { |item| item[:landing_queue_wait_reason] }).to all(
        eq({ "key" => "waiting_epic_merge_train" })
      )
    end

    it "retains the active merge-train reason when the cached snapshot has the generic Epic wait" do
      repo.update!(auto_merge_enabled: true)
      epic = Factories.epic(user: user, repository: repo, state: "in_progress")
      child = Factories.job_record(user: user, repository: repo, epic: epic, state: "implemented", pr_number: 101)
      child.approve!(via: "github_review")
      LandingQueueProcessor.refresh_snapshot!(user.jobs)
      MergeTrain.create!(epic: epic, repository: repo, base_branch: repo.default_branch)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)
      item = result[:items].find { |row| row[:id] == child.id }

      expect(item[:landing_queue_blocked_reason]).to be_nil
      expect(item[:landing_queue_wait_reason]).to eq({ key: "waiting_active_epic_merge_train" })
    end

    it "reports a wait for a rebase slot as neutral queue status" do
      repo.update!(auto_merge_enabled: true)
      job = Factories.job_record(user: user, repository: repo, state: "implemented", pr_number: 101)
      job.approve!(via: "github_review")
      job.update!(github_mergeable_state: "behind", mergeability_checked_at: Time.current)
      PollRebaseJob::CONCURRENT_REBASES_PER_REPO.times do |index|
        other = Factories.job_record(user: user, repository: repo, state: "implemented", pr_number: 200 + index,
                                     branch_name: "syrus/other-#{index}")
        RebaseWorkflowSelector.instantiate(job: other)
      end
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)
      item = result[:items].find { |row| row[:id] == job.id }

      cap = PollRebaseJob::CONCURRENT_REBASES_PER_REPO
      expect(item[:landing_queue_blocked_reason]).to be_nil
      expect(item[:landing_queue_wait_reason]).to eq({ "key" => "waiting_rebase_slot", "params" => { "held" => cap, "cap" => cap } })
      expect(result.dig(:landing_queue, :status, :title)).to eq("Landing queue is waiting for a rebase slot.")
      expect(result.dig(:landing_queue, :status, :summary)).to include("every rebase slot in the repository is in use (#{cap}/#{cap})")
    end

    it "reports ordinary epicless job-bundle participation as neutral queue status" do
      Feature.create!(slug: "epicless_job_bundling", category: "Labs", name: "Epicless Job bundling", enabled: true)
      repo.update!(auto_merge_enabled: true)
      first = Factories.job_record(user: user, repository: repo, state: "implemented", pr_number: 101)
      second = Factories.job_record(user: user, repository: repo, state: "implemented", pr_number: 102)
      [ first, second ].each { |job| job.approve!(via: "github_review") }
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)
      item = result[:items].find { |row| row[:id] == second.id }

      expect(item[:landing_queue_blocked_reason]).to be_nil
      expect(item[:landing_queue_wait_reason]).to eq({ "key" => "waiting_epicless_bundle" })
      expect(second.reload.landing_queue_blocked_reason).to eq({ "key" => "waiting_epicless_bundle" })
      expect(result.dig(:landing_queue, :status, :title)).to eq("Landing queue is waiting for a Job bundle.")
      expect(result.dig(:landing_queue, :status, :summary)).to include("is approved, but its Job bundle is not ready to land yet")
      expect(result.dig(:landing_queue, :status, :summary)).not_to include("should pick it up shortly")
    end

    it "shows waiting Epic units in queue entry order before eligible standalone Jobs" do
      repo.update!(auto_merge_enabled: true)

      epic = Factories.epic(user: user, repository: repo, state: "in_progress")
      first_child = Factories.job_record(user: user, repository: repo, epic: epic, state: "implemented", pr_number: 101)
      first_child.approve!(via: "github_review")
      first_child.update!(approved_at: 30.minutes.ago)
      second_child = Factories.job_record(user: user, repository: repo, epic: epic, parent_job: first_child, state: "implemented", pr_number: 102)
      second_child.approve!(via: "github_review")
      second_child.update!(approved_at: 20.minutes.ago)

      standalone = Factories.job_record(user: user, repository: repo, state: "implemented", pr_number: 103)
      standalone.approve!(via: "github_review")
      standalone.update!(approved_at: 10.minutes.ago)
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)

      expect(result[:items].map { |item| item[:id] }).to eq([ first_child.id, second_child.id, standalone.id ])
      expect(result[:items].map { |item| item[:landing_queue_position] }).to eq([ 1, 2, 3 ])
      expect(result[:items].map { |item| item[:landing_queue_entry_key] }).to eq([ "epic:#{epic.id}", "epic:#{epic.id}", "job:#{standalone.id}" ])
      expect(first_child.reload.landing_queue_position).to be_nil
      expect(second_child.reload.landing_queue_position).to be_nil
      expect(standalone.reload.landing_queue_position).to eq(1)
    end

    it "reverses queue entry position when Queue is descending" do
      repo.update!(auto_merge_enabled: true)

      older = Factories.job_record(user: user, repository: repo, state: "implemented", pr_number: 101)
      older.approve!(via: "github_review")
      older.update!(approved_at: 30.minutes.ago)

      epic = Factories.epic(user: user, repository: repo, state: "in_progress")
      epic_child = Factories.job_record(user: user, repository: repo, epic: epic, state: "implemented", pr_number: 102)
      epic_child.approve!(via: "github_review")
      epic_child.update!(approved_at: 20.minutes.ago)

      newer = Factories.job_record(user: user, repository: repo, state: "implemented", pr_number: 103)
      newer.approve!(via: "github_review")
      newer.update!(approved_at: 10.minutes.ago)
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id, sort_column: "landing_queue_position", sort_direction: "desc")

      expect(result[:items].map { |item| item[:id] }).to eq([ newer.id, epic_child.id, older.id ])
      expect(result[:items].map { |item| item[:landing_queue_position] }).to eq([ 3, 2, 1 ])
      expect(result[:items].map { |item| item[:landing_queue_entry_key] }).to eq([ "job:#{newer.id}", "epic:#{epic.id}", "job:#{older.id}" ])
    end

    it "shows the backend priority order in the Queue column" do
      repo.update!(auto_merge_enabled: true)
      low = Factories.job_record(user: user, repository: repo, state: "implemented", priority: "low", pr_number: 101)
      high = Factories.job_record(user: user, repository: repo, state: "implemented", priority: "high", pr_number: 102)
      low.approve!(via: "github_review")
      high.approve!(via: "github_review")
      low.update!(approved_at: 30.minutes.ago)
      high.update!(approved_at: 10.minutes.ago)
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)

      expect(result[:items].map { |item| item[:id] }).to eq([ high.id, low.id ])
      expect(result[:items].map { |item| item[:landing_queue_position] }).to eq([ 1, 2 ])
    end

    it "shows dependency prerequisites before higher-priority dependents in the Queue column" do
      repo.update!(auto_merge_enabled: true)
      dependent = Factories.job_record(user: user, repository: repo, state: "implemented", priority: "high", pr_number: 102)
      prerequisite = Factories.job_record(user: user, repository: repo, state: "implemented", priority: "medium", pr_number: 101)
      dependent.approve!(via: "github_review")
      prerequisite.approve!(via: "github_review")
      dependent.update!(approved_at: 10.minutes.ago)
      prerequisite.update!(approved_at: 30.minutes.ago)
      JobDependency.create!(job: dependent, depends_on_job: prerequisite, source: "manual")
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)

      expect(result[:items].map { |item| item[:id] }).to eq([ prerequisite.id, dependent.id ])
      expect(result[:items].map { |item| item[:landing_queue_position] }).to eq([ 1, 2 ])
    end

    it "applies queue entry sorting before paginating" do
      blocked_repo = Factories.repository(user: user, auto_merge_enabled: false)
      repo.update!(auto_merge_enabled: true)
      blocked_jobs = Array.new(described_class::PER_PAGE) do |index|
        Factories.job_record(user: user, repository: blocked_repo, state: "implemented", pr_number: 200 + index).tap do |job|
          job.approve!(via: "github_review")
          job.update!(approved_at: (described_class::PER_PAGE - index + 1).minutes.ago)
        end
      end
      visible_first = Factories.job_record(user: user, repository: repo, state: "implemented", pr_number: 300)
      visible_first.approve!(via: "github_review")
      visible_first.update!(approved_at: Time.current)
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id, sort_column: "landing_queue_position", sort_direction: "asc")

      expect(result[:items].first[:id]).to eq(blocked_jobs.first.id)
      expect(result[:items]).not_to include(hash_including(id: visible_first.id))
      expect(result[:items].map { |item| item[:id] }).to include(blocked_jobs.first.id)
    end

    it "falls back to landing state drift when a landing row has no active workflow or train" do
      job = Factories.job_record(user: user, repository: repo, state: "landing", pr_number: 101)
      Workflow.create!(job: job, trigger_kind: "auto_merge", state: "failed")

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)
      item = result[:items].find { |row| row[:id] == job.id }

      expect(item[:landing_queue_blocked_reason]).to eq("Landing state drift: no active workflow")
      expect(item[:landing_queue_wait_reason]).to be_nil
    end

    it "summarizes a failed landing workflow at the top of the landing queue" do
      job = Factories.job_record(user: user, repository: repo, state: "landing", pr_number: 101)
      workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "failed")
      Step.create!(workflow: workflow, kind: "prepare", position: 0, state: "failed")
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)

      expect(result.dig(:landing_queue, :status)).to include(
        tone: "danger",
        title: "Landing queue is stopped on #{job.slug}.",
        summary: include("#{workflow.slug} failed: Prepare workspace failed")
      )
      expect(result.dig(:landing_queue, :status, :links)).to include(
        { label: job.slug, path: "/jobs/#{job.id}" },
        { label: workflow.slug, path: "/jobs/#{job.id}?tab=workflows#workflow-#{workflow.id}" }
      )
    end

    it "summarizes inconsistent active landing ownership when the workflow is already terminal" do
      job = Factories.job_record(user: user, repository: repo, state: "landing", pr_number: 101)
      workflow = Workflow.create!(job: job, trigger_kind: "external_pr_merge", state: "failed")
      backfill_work_unit(workflow, state: "running")
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)

      expect(result.dig(:landing_queue, :status)).to include(
        tone: "danger",
        title: "Landing queue is wedged on #{job.slug}.",
        summary: include("#{workflow.slug} is failed")
      )
    end

    it "does not show a queue summary while the first landing unit has runnable work" do
      job = Factories.job_record(user: user, repository: repo, state: "landing", pr_number: 101)
      workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running")
      backfill_work_unit(workflow, state: "running")
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)

      expect(result.dig(:landing_queue, :status)).to be_nil
    end

    it "summarizes suspicious active grader barriers at the top of the landing queue" do
      job = Factories.job_record(user: user, repository: repo, state: "landing", pr_number: 101)
      workflow = Workflow.create!(job: job, trigger_kind: "merge_train", state: "running", started_at: 1.hour.ago)
      fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 1, state: "succeeded")
      failed = Step.create!(workflow: workflow, kind: "grader", position: 2, state: "failed", details: { "name" => "rspec" })
      running = Step.create!(workflow: workflow, kind: "grader", position: 3, state: "running", details: { "name" => "website-build" })
      running.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        agent_provider: "claude",
        state: "running",
        started_at: 45.minutes.ago,
        last_heartbeat_at: 40.minutes.ago
      )
      Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 4,
        state: "queued",
        depends_on_ids: [ failed.id, running.id ],
        next_step: nil
      )
      fanout.update!(next_step: failed)
      attach_work_unit(workflow, state: "running", kind: "merge_train", member_jobs: [ job ])
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)

      expect(result.dig(:landing_queue, :status)).to include(
        tone: "danger",
        title: "Landing queue is waiting on #{job.slug} graders.",
        summary: include("#{workflow.slug} is at Aggregate graders: 1/2 complete", "1 failed (rspec)", "1 stale running")
      )
      expect(result.dig(:landing_queue, :status, :links)).to include(
        { label: job.slug, path: "/jobs/#{job.id}" },
        { label: workflow.slug, path: "/jobs/#{job.id}?tab=workflows#workflow-#{workflow.id}" }
      )
    end

    it "does not show the idle dispatch summary while another landing unit is active for the visible repository" do
      first = Factories.job_record(user: user, repository: repo, state: "landing", pr_number: 101)
      first.update_columns(
        landing_queue_position: 1,
        landing_queue_entry_position: 1,
        landing_queue_entry_key: "job:#{first.id}",
        landing_queue_cached_at: Time.current
      )

      active = Factories.job_record(user: user, repository: repo, state: "landing", pr_number: 102)
      active_workflow = Workflow.create!(job: active, trigger_kind: "merge_train", state: "running")
      attach_work_unit(active_workflow, state: "running", kind: "merge_train", member_jobs: [ active ])

      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)

      expect(result.dig(:landing_queue, :status)).to be_nil
    end

    it "shows required landing queue status in the Queue column" do
      result = call(subject: "job", smart_folder_id: landing_queue_folder.id)
      required = result[:controls][:columns][:required]

      expect(required.map { |column| column[:key] }).to include("landing_queue_position")
      expect(required.find { |column| column[:key] == "landing_queue_position" }[:title]).to eq("Queue")
      expect(required.map { |column| column[:key] }).not_to include("landing_queue_wait_reason")
      expect(required.map { |column| column[:key] }).not_to include("landing_queue_blocked_reason")
    end
  end

  describe "commits_behind_base in job items" do
    it "includes commits_behind_base in the job item payload" do
      job = Factories.job_record(user: user, repository: repo)
      job.update_columns(commits_behind_base: 25)

      result = call(subject: "job")
      item = result[:items].find { |i| i[:id] == job.id }

      expect(item).to include(commits_behind_base: 25)
    end

    it "includes nil commits_behind_base when not yet computed" do
      job = Factories.job_record(user: user, repository: repo)

      result = call(subject: "job")
      item = result[:items].find { |i| i[:id] == job.id }

      expect(item).to include(commits_behind_base: nil)
    end
  end

  describe "blocked folder blocked_reason" do
    before { SmartFolder.ensure_builtins_for_subject!("job") }

    let(:blocked_folder) { SmartFolder.find_builtin_by_attention("blocked") }

    it "returns nil blocked_reason outside the blocked folder" do
      job = Factories.job_record(user: user, repository: repo)
      job.update_columns(pr_mergeable: false)

      result = call(subject: "job")
      item = result[:items].find { |i| i[:id] == job.id }

      expect(item[:blocked_reason]).to be_nil
    end

    it "shows required columns including blocked_reason when viewing blocked folder" do
      result = call(subject: "job", smart_folder_id: blocked_folder.id)
      required_keys = result[:controls][:columns][:required].map { |c| c[:key] }

      expect(required_keys).to include("blocked_reason")
      expect(required_keys).not_to include("landing_queue_position")
    end

    it "returns the selected folder's required columns with each page of rows" do
      queued = SmartFolder.find_builtin_by_attention("queued")
      landing = SmartFolder.find_builtin_by_attention("landing_queue")
      columns = lambda do |folder|
        call(subject: "job", section: "rows", smart_folder_id: folder.id).fetch(:required_columns).pluck(:key)
      end

      expect(columns.call(queued)).to eq(%w[checkbox issue])
      expect(columns.call(blocked_folder)).to eq(%w[checkbox blocked_reason issue])
      expect(columns.call(landing)).to eq(%w[checkbox landing_queue_position issue])
      expect(columns.call(queued)).to eq(%w[checkbox issue])
    end

    it "does not count ordinary Epic merge-train waits as blocked" do
      repo.update!(auto_merge_enabled: true)
      epic = Factories.epic(user: user, repository: repo, state: "in_progress")
      child = Factories.job_record(user: user, repository: repo, epic: epic, state: "implemented", pr_number: 101)
      child.approve!(via: "github_review")
      LandingQueueProcessor.refresh_snapshot!(user.jobs)

      result = call(subject: "job", smart_folder_id: blocked_folder.id)

      expect(result[:total]).to eq(0)
      expect(result[:items]).to be_empty
    end

    it "reports pr_not_mergeable for jobs with pr_mergeable false" do
      job = Factories.job_record(user: user, repository: repo, state: "running")
      job.update_columns(pr_mergeable: false)

      result = call(subject: "job", smart_folder_id: blocked_folder.id)
      item = result[:items].find { |i| i[:id] == job.id }

      expect(item[:blocked_reason]).to eq({ key: "pr_not_mergeable" })
    end

    it "prefers landing_queue_blocked_reason over pr_not_mergeable" do
      job = Factories.job_record(user: user, repository: repo, state: "running")
      job.update_columns(
        pr_mergeable: false,
        landing_queue_blocked_reason: { key: "pr_checks_failing", params: { slug: job.slug } }
      )

      result = call(subject: "job", smart_folder_id: blocked_folder.id)
      item = result[:items].find { |i| i[:id] == job.id }

      expect(item[:blocked_reason]).to eq({ "key" => "pr_checks_failing", "params" => { "slug" => job.slug } })
    end

    def expect_blocked(expected)
      result = call(subject: "job", smart_folder_id: blocked_folder.id)
      expect(result[:total]).to eq(expected.size)
      expect(result[:smart_folders].find { |folder| folder[:id] == blocked_folder.id }[:count]).to eq(expected.size)
      expect(result[:items].to_h { |item| [ item[:id], item[:blocked_reason] ] }).to eq(expected)
    end

    def record_head(job)
      job.runs.create!(trigger_kind: "initial", agent_provider: job.agent_provider, head_sha: "a" * 40)
    end

    it "distinguishes strict Epic success from explicit landing and closure gates" do
      upstream = Factories.job_record(repository: repo, state: "running")
      reasons = { "success" => "waiting_to_merge", "landed" => "waiting_for_landing", "closed" => "waiting_for_closure" }
      expected = reasons.to_h do |mode, key|
        epic = Factories.epic(repository: repo, state: "in_progress")
        EpicDependency.create!(epic: epic, depends_on_job: upstream, satisfaction_mode: mode)
        child = Factories.job_record(repository: repo, epic: epic, state: "blocked_by_epic")
        [ child.id, { key: key, params: { slug: upstream.slug } } ]
      end

      expect_blocked(expected)
    end

    it "keeps restricted direct and Epic prerequisites anonymous for other repository members" do
      Factories.user(admin: true) # The first account is automatically promoted.
      owner = Factories.user(admin: false)
      member = Factories.user(admin: false)
      shared = Factories.repository(user: owner)
      shared.repository_memberships.create!(user: member, role: "read")
      parent = Factories.job_record(repository: shared, state: "implemented", branch_name: nil,
        origin: "private_tasks", origin_id: "42")
      direct = Factories.job_record(repository: shared)
      JobDependency.create!(job: direct, depends_on_job: parent, source: "manual")
      epic = Factories.epic(repository: shared, state: "in_progress")
      upstream = Factories.job_record(repository: shared, state: "running", origin: parent.origin, origin_id: parent.origin_id)
      EpicDependency.create!(epic: epic, depends_on_job: upstream)
      child = Factories.job_record(repository: shared, epic: epic, state: "blocked_by_epic")

      # Built-ins filter to the viewer's own Jobs. Shared views use the same
      # attention presets without the ownership chip.
      member_blocked, member_queue = %w[blocked landing_queue].map do |preset|
        SmartFolder.create!(user: member, subject_type: "job", kind: "user_defined", name: "Team #{preset}",
          filter: SmartFolder.attention_preset_filter(preset))
      end
      dashboard = lambda do |viewer, folder|
        params = ActionController::Parameters.new(subject: "job", scope: "team", view: "list", smart_folder_id: folder)
        described_class.call(user: viewer, params: params)
      end
      rows = ->(viewer, folder) { dashboard.call(viewer, folder)[:items].index_by { |item| item[:id] } }
      allowed = ->(viewer) { viewer == owner ? [ parent.origin_id ] : [] }
      with_job_visibility_restriction(origin: parent.origin, visible_origin_ids: allowed) do
        restricted = rows.call(member, member_blocked.id)
        expect(restricted.keys).to contain_exactly(direct.id, child.id)
        expect(restricted.values.pluck(:blocked_reason)).to all(eq({ key: "waiting_on_dependency" }))
        expect(restricted.fetch(direct.id)[:dependencies]).to be_empty
        expect(rows.call(member, "").fetch(direct.id)[:dependencies]).to be_empty

        visible = rows.call(owner, blocked_folder.id)
        expect(visible.fetch(direct.id)[:dependencies].sole).to include(slug: parent.slug, state: parent.state)
        expect(visible.fetch(direct.id)[:blocked_reason]).to eq(key: "dependency_missing_branch", params: { slug: parent.slug })
        expect(visible.fetch(child.id)[:blocked_reason]).to include(params: { slug: upstream.slug })

        cached = { "key" => "waiting_to_merge", "params" => { "slug" => parent.slug } }
        direct.update_columns(landing_queue_blocked_reason: cached)
        expect(rows.call(member, member_blocked.id).fetch(direct.id)[:blocked_reason]).to eq(key: "waiting_on_dependency")
        expect(rows.call(owner, blocked_folder.id).fetch(direct.id)[:blocked_reason]).to eq(cached)

        queue = SmartFolder.find_builtin_by_attention("landing_queue")
        direct.update_columns(state: "approved", landing_queue_cached_at: Time.current,
          landing_queue_blocker_job_ids: [ parent.id ],
          landing_queue_dependency_edges: [ { from_job_id: parent.id, to_job_id: direct.id } ])
        hidden = dashboard.call(member, member_queue.id)
        expect(hidden[:items].sole[:landing_queue_blocked_reason]).to eq(key: "waiting_on_dependency")
        expect(hidden.dig(:landing_queue, :entries).sole).to include(blocker_jobs: [], dependency_edges: [])
        entry = dashboard.call(owner, queue.id).dig(:landing_queue, :entries).sole
        expect(entry[:blocker_jobs].sole[:id]).to eq(parent.id)
        expect(entry[:dependency_edges].sole["from_job_id"]).to eq(parent.id)
      end
    end

    it "authorizes cached sibling checks and cross-repository Epic waits in both dashboard folders" do
      Factories.user(admin: true) # Keep both viewers non-admins.
      owner = Factories.user
      member = Factories.user
      shared = Factories.repository(user: owner)
      shared.repository_memberships.create!(user: member, role: "read")
      epic = Factories.epic(repository: shared, state: "in_progress")
      sibling = Factories.job_record(repository: shared, epic: epic, origin: "private_tasks", origin_id: "42")
      upstream = Factories.epic(repository: Factories.repository(user: owner), state: "in_progress")

      cached = %w[ci_failure_in_progress ci_repair_no_effective_change pr_checks_failing pr_checks_pending].map do |key|
        { "key" => key, "params" => { "slug" => sibling.slug } }
      end
      cached << { "key" => "waiting_epic_to_complete", "params" => { "number" => upstream.number } }
      jobs = cached.map do |reason|
        Factories.job_record(repository: shared, epic: epic, state: "approved", pr_mergeable: false,
          landing_queue_cached_at: Time.current, landing_queue_blocked_reason: reason)
      end
      own = Factories.job_record(repository: shared, state: "approved", pr_mergeable: false, landing_queue_cached_at: Time.current)
      own_check = { "key" => "pr_checks_pending", "params" => { "slug" => own.slug } }
      own.update_columns(landing_queue_blocked_reason: own_check)

      allowed = ->(viewer) { viewer == owner ? [ sibling.origin_id ] : [] }
      with_job_visibility_restriction(origin: sibling.origin, visible_origin_ids: allowed) do
        { "blocked" => :blocked_reason, "landing_queue" => :landing_queue_blocked_reason }.each do |preset, field|
          [ member, owner ].each do |viewer|
            folder = SmartFolder.create!(user: viewer, subject_type: "job", kind: "user_defined", name: "Team #{preset}",
              filter: SmartFolder.attention_preset_filter(preset))
            params = ActionController::Parameters.new(subject: "job", scope: "team", view: "list", smart_folder_id: folder.id)
            items = described_class.call(user: viewer, params: params)[:items].index_by { |item| item[:id] }
            expect(items.fetch(own.id)[field]).to eq(own_check)
            reasons = jobs.map { |job| items.fetch(job.id)[field] }
            if viewer == owner
              expect(reasons).to eq(cached)
            else
              expect(reasons.first(4)).to all(eq({ key: "waiting_on_dependency" }))
              expect(reasons.last).to eq(key: "waiting_epic_release")
            end
          end
        end
      end
    end

    it "clears a dedicated fan-in wait as soon as one approved sibling lands" do
      epic = Factories.epic(repository: repo, state: "in_progress")
      child = Factories.job_record(repository: repo, epic: epic, state: "queued")
      parents = 2.times.map do |index|
        parent = Factories.job_record(repository: repo, epic: epic, state: "approved", branch_name: "base-#{index}", pr_number: index + 10)
        record_head(parent)
        Factories.legacy_job_dependency(job: child, depends_on_job: parent)
        parent
      end
      workflow = child.workflows.create!(user: child.user, trigger_kind: "initial", state: "queued")
      failure = JobStackPreparedBaseBuilder::Result.new(false, "conflict", nil, nil, [], "conflict")
      builder = instance_double(JobStackPreparedBaseBuilder)
      expect(builder).to receive(:call).once.and_return(failure)
      resolver = JobStackResolver.new(child.reload, workflow: workflow, prepared_base_builder: builder)
      resolution = resolver.resolve!(apply: false)
      expect(resolution.reason).to eq(StepDispatcher::FAN_IN_BLOCK_REASON)
      unit = backfill_work_unit(workflow, state: "blocked", blocked_reason: resolution.reason, blocked_details: resolution.blocker)
      blocked_children = -> { call(subject: "epic", view: "list", section: "rows")[:items].sole[:blocked_child_count] }

      expect_blocked(child.id => { key: "waiting_for_combined_branch" })
      expect(blocked_children.call).to eq(1)
      parents.first.update_columns(state: "closed", closure_reason: "pr_merged")
      expect(resolver.resolve!(apply: false)).to be_ready
      expect_blocked({})
      expect(blocked_children.call).to eq(0)
      expect(unit.reload.blocked_reason).to eq(StepDispatcher::FAN_IN_BLOCK_REASON)
    end

    it "keeps a fan-in stall until one branch contains all prerequisite changes" do
      child = Factories.job_record(repository: repo, state: "queued")
      first, second = 2.times.map do |index|
        parent = Factories.job_record(repository: repo, state: "implemented", branch_name: "base-#{index}", pr_number: index + 10)
        record_head(parent)
        JobDependency.create!(job: child, depends_on_job: parent, source: "manual")
        parent
      end
      workflow = child.workflows.create!(user: child.user, trigger_kind: "initial", state: "queued")
      resolution = JobStackResolver.new(child.reload, workflow: workflow).resolve!(apply: false)
      expect(resolution.reason).to eq(StepDispatcher::STACK_BLOCK_REASON)
      expect(resolution.blocker).to include("kind" => "fan_in_base_unavailable")
      backfill_work_unit(workflow, state: "blocked", blocked_reason: resolution.reason, blocked_details: resolution.blocker)

      expect_blocked(child.id => { key: "waiting_for_combined_branch" })
      JobDependency.create!(job: second, depends_on_job: first, source: "manual")
      expect(JobStackResolver.new(child.reload).resolve!(apply: false)).to be_ready
      expect_blocked(second.id => { key: "waiting_to_merge", params: { slug: first.slug } })
    end

    it "tracks a group waiting for implementation through missing artifacts and release" do
      parent = Factories.job_record(repository: repo, state: "running")
      children = 6.times.map do |index|
        child = Factories.job_record(repository: repo, issue_number: 100 + index)
        JobDependency.create!(job: child, depends_on_job: parent, source: "manual")
        child.id
      end
      check = lambda do |key|
        expect_blocked(children.index_with { { key: key, params: { slug: parent.slug } } })
      end

      check.call("waiting_for_implementation")
      parent.update_columns(state: "failed")
      check.call("prerequisite_failed")
      parent.update_columns(state: "implemented", branch_name: nil, pr_number: nil)
      check.call("dependency_missing_branch")
      parent.update_columns(branch_name: "feature")
      check.call("dependency_missing_pr")
      parent.update_columns(pr_number: 11)
      check.call("dependency_missing_head")
      record_head(parent)
      expect_blocked({})
    end

    it "skips a usable implementation before a real blocker and requires external success for landing" do
      parent = Factories.job_record(repository: repo, state: "implemented", branch_name: "base", pr_number: 10)
      record_head(parent)
      blocker = Factories.job_record(repository: repo, state: "running")
      child = Factories.job_record(repository: repo)
      JobDependency.create!(job: child, depends_on_job: parent, source: "manual")
      JobDependency.create!(job: child, depends_on_job: blocker, source: "manual")
      expect_blocked(child.id => { key: "waiting_for_implementation", params: { slug: blocker.slug } })
      blocker.update_columns(state: "closed", closure_reason: "pr_merged")
      expect_blocked({})
      child.update_columns(state: "approved")
      expect_blocked(child.id => { key: "waiting_to_merge", params: { slug: parent.slug } })
      parent.update_columns(state: "closed", closure_reason: "pr_merged")
      expect_blocked({})
    end

    it "reports the upstream Epic before sibling waits and reads early release without anchoring" do
      allow(Feature).to receive(:early_epic_dependency_execution_enabled?).and_return(false)
      upstream = Factories.epic(repository: repo, state: "in_progress")
      tail = Factories.job_record(repository: repo, epic: upstream, state: "implemented", branch_name: "tail", pr_number: 10)
      record_head(tail)
      epic = Factories.epic(repository: repo, state: "in_progress")
      root = Factories.job_record(repository: repo, epic: epic)
      child = Factories.job_record(repository: repo, epic: epic)
      JobDependency.create!(job: child, depends_on_job: root, source: "manual")
      EpicDependency.create!(epic: epic, depends_on_epic: upstream)
      wait = { key: "waiting_on_epic", params: { slug: upstream.slug } }
      root.update_columns(dependencies_overridden_at: Time.current)
      expect_blocked(root.id => wait, child.id => wait)

      allow(Feature).to receive(:early_epic_dependency_execution_enabled?).and_return(true)
      expect_blocked(child.id => { key: "waiting_for_implementation", params: { slug: root.slug } })
      expect(root.reload.parent_job_id).to be_nil
      expect(root.dependencies).to be_empty
      root.update_columns(state: "approved")
      child.update_columns(state: "implemented")
      expect_blocked(root.id => wait, child.id => wait)
      upstream.update_columns(state: "done")
      expect_blocked({})
      root.update_columns(state: "landing")
      expect_blocked({})
    end

    it "paginates only genuinely blocked Jobs" do
      stub_const("App::DashboardPayload::PER_PAGE", 2)
      parent = Factories.job_record(repository: repo, state: "implemented", branch_name: "base", pr_number: 10)
      record_head(parent)
      children = 4.times.map do |index|
        child = Factories.job_record(repository: repo, issue_number: 100 + index, state: index == 3 ? "queued" : "approved")
        JobDependency.create!(job: child, depends_on_job: parent, source: "manual")
        child
      end
      pages = [ 1, 2 ].map { |page| call(subject: "job", smart_folder_id: blocked_folder.id, page: page) }
      expect(pages.map { |page| page[:total] }).to eq([ 3, 3 ])
      expect(call(subject: "job", smart_folder_id: blocked_folder.id, section: "rows")).to include(total: 3, total_estimated: false)
      expect(pages.flat_map { |page| page[:items].pluck(:id) }).to match_array(children.first(3).map(&:id))
    end

    it "keeps explicit closure, landing and pending references distinct" do
      parent = Factories.job_record(repository: repo, state: "running")
      closed, landed, pending = 3.times.map { Factories.job_record(repository: repo) }
      JobDependency.create!(job: closed, depends_on_job: parent, source: "manual", satisfaction_mode: "closed")
      JobDependency.create!(job: landed, depends_on_job: parent, source: "manual", satisfaction_mode: "landed")
      JobDependency.create!(job: pending, source: "parsed", unresolved_owner: repo.owner, unresolved_repo: repo.name, unresolved_number: 123)
      expect_blocked(
        closed.id => { key: "waiting_for_closure", params: { slug: parent.slug } },
        landed.id => { key: "waiting_for_landing", params: { slug: parent.slug } },
        pending.id => { key: "waiting_for_resolution", params: { slug: "#{repo.owner}/#{repo.name}#123" } }
      )
    end

    it "shows waiting-for-job reason for dependency-blocked jobs" do
      blocker = Factories.job_record(user: user, repository: repo, state: "running")
      blocked_job = Factories.job_record(user: user, repository: repo, state: "implemented")
      JobDependency.create!(job: blocked_job, depends_on_job: blocker, source: "manual", created_by_user: user)

      result = call(subject: "job", smart_folder_id: blocked_folder.id)
      item = result[:items].find { |i| i[:id] == blocked_job.id }

      expect(item[:blocked_reason]).to eq({ key: "waiting_to_merge", params: { slug: blocker.slug } })
    end

    it "shows required and latest stages for deployment-stage dependency blockers" do
      staging = SyrusYml::DeploymentStage.new(name: "staging", label: "On Staging", tag: "staging", tag_pattern: nil)
      production = SyrusYml::DeploymentStage.new(name: "production", label: "Production", tag: "production", tag_pattern: nil)
      allow(RepoDeploymentStagesReader).to receive(:for_repository).and_return(
        RepoDeploymentStagesReader::Result.new(stages: [ staging, production ], source: ".syrus.yml", note: nil)
      )
      blocker = Factories.job_record(user: user, repository: repo, state: "closed", landed_sha: "abc123")
      blocker.deployment_stage_statuses.create!(stage_name: "staging", reached_at: Time.zone.parse("2026-07-30T12:00:00Z"))
      blocked_job = Factories.job_record(user: user, repository: repo, state: "implemented")
      dependency = JobDependency.create!(
        job: blocked_job,
        depends_on_job: blocker,
        source: "manual",
        created_by_user: user,
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "production"
      )

      result = call(subject: "job", smart_folder_id: blocked_folder.id)
      item = result[:items].find { |i| i[:id] == blocked_job.id }

      expect(item[:blocked_reason]).to eq(
        key: "waiting_for_deployment_stage",
        params: { slug: blocker.slug, stage: "production", latest_stage: "On Staging" }
      )
      expect(item[:dependencies].first).to include(id: dependency.id, slug: blocker.slug, pending: false, succeeded: false)
    end

    it "batches deployment status queries when serializing dashboard dependencies" do
      staging = SyrusYml::DeploymentStage.new(name: "staging", label: "On Staging", tag: "staging", tag_pattern: nil)
      production = SyrusYml::DeploymentStage.new(name: "production", label: "Production", tag: "production", tag_pattern: nil)
      allow(RepoDeploymentStagesReader).to receive(:for_repository).and_return(
        RepoDeploymentStagesReader::Result.new(stages: [ staging, production ], source: ".syrus.yml", note: nil)
      )
      6.times do |index|
        blocker = Factories.job_record(user: user, repository: repo, state: "closed", landed_sha: "abc123")
        blocker.deployment_stage_statuses.create!(stage_name: "staging", reached_at: Time.zone.parse("2026-07-30T12:00:00Z"))
        blocked_job = Factories.job_record(user: user, repository: repo, state: "implemented", issue_number: 100 + index)
        JobDependency.create!(
          job: blocked_job,
          depends_on_job: blocker,
          source: "manual",
          created_by_user: user,
          satisfaction_mode: "deployment_stage",
          required_deployment_stage_name: "production"
        )
      end

      deployment_stage_queries = 0
      subscriber = lambda do |_name, _started, _finished, _id, payload|
        sql = payload[:sql].to_s
        deployment_stage_queries += 1 if sql.match?(/\ASELECT/i) && sql.include?("job_deployment_stage_statuses")
      end

      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        call(subject: "job", smart_folder_id: blocked_folder.id)
      end

      expect(deployment_stage_queries).to be <= 3
    end

    it "does not show dep reason when the only dependency is already satisfied" do
      blocker = Factories.job_record(user: user, repository: repo, state: "closed", closure_reason: "pr_merged")
      # Job is in the blocked folder due to pr_mergeable:false, not the dep (which is satisfied)
      blocked_job = Factories.job_record(user: user, repository: repo, state: "running")
      blocked_job.update_columns(pr_mergeable: false)
      JobDependency.create!(job: blocked_job, depends_on_job: blocker, source: "manual", created_by_user: user)

      result = call(subject: "job", smart_folder_id: blocked_folder.id)
      item = result[:items].find { |i| i[:id] == blocked_job.id }

      # satisfied dep should not be shown; pr_not_mergeable takes effect instead
      expect(item[:blocked_reason]).to eq({ key: "pr_not_mergeable" })
    end
  end

  describe "start_blocked_reason on job items" do
    before { SmartFolder.ensure_builtins_for_subject!("job") }

    it "includes start_blocked_reason from the queued workflow's artifacts" do
      job = Factories.job_record(user: user, repository: repo, state: "queued")
      workflow = Workflow.create!(
        job: job,
        trigger_kind: "initial",
        state: "queued",
        artifacts: {
          "start_blocked_reason" => "stack_fan_in_base_unavailable",
          "start_blocked_details" => {
            "kind" => "fan_in_base_unavailable",
            "dependencies" => [ { "slug" => "JOB-874" } ]
          }
        }
      )
      backfill_work_unit(
        workflow,
        state: "blocked",
        blocked_reason: "stack_fan_in_base_unavailable",
        blocked_details: {
          "kind" => "fan_in_base_unavailable",
          "dependencies" => [ { "slug" => "JOB-874" } ]
        }
      )

      result = call(subject: "job")
      item = result[:items].find { |i| i[:id] == job.id }

      expect(item).to include(start_blocked_reason: "stack_fan_in_base_unavailable")
      expect(item).not_to include(:start_blocked_details, :start_blocked_next_check_at, :start_blocked_count)
    end

    it "prefers the current WorkUnit blocker over historical main-health evidence" do
      job = Factories.job_record(user: user, repository: repo, state: "queued")
      workflow = Workflow.create!(
        job: job,
        trigger_kind: "initial",
        state: "queued",
        artifacts: { "main_broken" => true }
      )
      backfill_work_unit(
        workflow,
        state: "blocked",
        blocked_reason: "stack_dependencies_not_ready",
        blocked_details: { "start_blocked_reason" => "stack_dependencies_not_ready" }
      )

      item = call(subject: "job")[:items].find { |candidate| candidate[:id] == job.id }

      expect(item[:start_blocked_reason]).to eq("stack_dependencies_not_ready")
    end

    it "serializes an active main-health WorkUnit block" do
      repo.update!(
        risk_profile: "production",
        main_branch_health_enabled: true,
        main_branch_repair_blocks_work: true,
        landing_paused: true,
        ci_health: "broken"
      )
      job = Factories.job_record(user: user, repository: repo, state: "queued")
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "queued", artifacts: { "main_broken" => true })
      backfill_work_unit(
        workflow,
        state: "blocked",
        blocked_reason: "main_branch_health",
        blocked_details: { "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON }
      )

      item = call(subject: "job")[:items].find { |candidate| candidate[:id] == job.id }

      expect(item[:start_blocked_reason]).to eq(StepDispatcher::MAIN_HEALTH_BLOCK_REASON)
    end

    it "does not serialize a stale main-health WorkUnit block after recovery" do
      job = Factories.job_record(user: user, repository: repo, state: "queued")
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "queued", artifacts: { "main_broken" => true })
      backfill_work_unit(workflow, state: "blocked", blocked_reason: "main_branch_health")

      item = call(subject: "job")[:items].find { |candidate| candidate[:id] == job.id }

      expect(item[:start_blocked_reason]).to be_nil
    end

    it "does not serialize a stale main-health WorkUnit block when policy no longer blocks work" do
      repo.update!(
        risk_profile: "standard",
        main_branch_health_enabled: true,
        main_branch_repair_blocks_work: false,
        landing_paused: true,
        ci_health: "broken"
      )
      job = Factories.job_record(user: user, repository: repo, state: "queued")
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "queued", artifacts: { "main_broken" => true })
      backfill_work_unit(workflow, state: "blocked", blocked_reason: "main_branch_health")

      item = call(subject: "job")[:items].find { |candidate| candidate[:id] == job.id }

      expect(item[:start_blocked_reason]).to be_nil
    end

    it "includes nil start_blocked_reason when no blocked workflow exists" do
      job = Factories.job_record(user: user, repository: repo, state: "queued")
      Workflow.create!(job: job, trigger_kind: "initial", state: "queued")

      result = call(subject: "job")
      item = result[:items].find { |i| i[:id] == job.id }

      expect(item).to include(start_blocked_reason: nil)
    end

    it "keeps start-blocked detail off compact rows" do
      job = Factories.job_record(user: user, repository: repo, state: "queued")
      next_check = 5.minutes.from_now.iso8601
      workflow = Workflow.create!(
        job: job,
        trigger_kind: "initial",
        state: "queued",
        artifacts: {
          "start_blocked_reason" => "urgent_job_active",
          "start_blocked_at" => 10.minutes.ago.iso8601,
          "start_blocked_next_check_at" => next_check,
          "start_blocked_count" => 3
        }
      )
      backfill_work_unit(workflow, state: "blocked", blocked_reason: "urgent_job_active", blocked_until: Time.zone.parse(next_check))

      result = call(subject: "job")
      item = result[:items].find { |i| i[:id] == job.id }

      expect(item).not_to include(:start_blocked_next_check_at, :start_blocked_count, :start_blocked_details)
    end

    it "omits empty start-blocked detail fields" do
      job = Factories.job_record(user: user, repository: repo, state: "queued")
      workflow = Workflow.create!(
        job: job,
        trigger_kind: "initial",
        state: "queued",
        artifacts: { "start_blocked_reason" => "urgent_job_active" }
      )
      backfill_work_unit(workflow, state: "blocked", blocked_reason: "urgent_job_active")

      result = call(subject: "job")
      item = result[:items].find { |i| i[:id] == job.id }

      expect(item).not_to include(:start_blocked_next_check_at, :start_blocked_count, :start_blocked_details)
    end

    it "shows running workflows with deferred progress as paused instead of in progress" do
      job = Factories.job_record(user: user, repository: repo, state: "running")
      workflow = Workflow.create!(
        job: job,
        trigger_kind: "initial",
        state: "running",
        artifacts: {
          "pause_reason" => "workflow_admission_budget",
          "start_blocked_reason" => "workflow_admission_budget",
          "start_blocked_next_check_at" => 5.minutes.from_now.iso8601
        }
      )
      backfill_work_unit(
        workflow,
        state: "blocked",
        blocked_reason: "provider_availability",
        blocked_details: { "start_blocked_reason" => "workflow_admission_budget" }
      )

      rows = call(subject: "job", section: "rows")
      item = rows[:items].find { |i| i[:id] == job.id }
      expect(item[:summary_state]).to eq("paused")
      expect(item[:start_blocked_reason]).to eq("workflow_admission_budget")

      paused_folder = SmartFolder.find_builtin_by_attention("paused")
      in_progress_folder = SmartFolder.find_builtin_by_attention("in_progress")

      paused = call(subject: "job", smart_folder_id: paused_folder.id, section: "rows")
      in_progress = call(subject: "job", smart_folder_id: in_progress_folder.id, section: "rows")

      expect(paused[:items].map { |row| row[:id] }).to include(job.id)
      expect(in_progress[:items].map { |row| row[:id] }).not_to include(job.id)
    end

    it "shows blocked work units as paused without requiring legacy workflow artifacts" do
      job = Factories.job_record(user: user, repository: repo, state: "running")
      workflow = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: job)
      workflow.update!(state: "running")
      next_check = 5.minutes.from_now
      workflow.work_unit.block!(
        reason: "provider_availability",
        blocked_until: next_check,
        details: { "reason" => "worker_host_pressure_high", "source" => "spec" }
      )

      rows = call(subject: "job", section: "rows")
      item = rows[:items].find { |i| i[:id] == job.id }
      expect(item[:summary_state]).to eq("paused")
      expect(item[:start_blocked_reason]).to eq("provider_availability")
      expect(item).not_to include(:start_blocked_next_check_at, :start_blocked_details)

      paused_folder = SmartFolder.find_builtin_by_attention("paused")
      in_progress_folder = SmartFolder.find_builtin_by_attention("in_progress")

      paused = call(subject: "job", smart_folder_id: paused_folder.id, section: "rows")
      in_progress = call(subject: "job", smart_folder_id: in_progress_folder.id, section: "rows")

      expect(paused[:items].map { |row| row[:id] }).to include(job.id)
      expect(in_progress[:items].map { |row| row[:id] }).not_to include(job.id)
    end

    it "does not show a summary_state of paused for jobs blocked on ordinary scheduling contention" do
      job = Factories.job_record(user: user, repository: repo, state: "running")
      workflow = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: job)
      workflow.update!(state: "running")
      workflow.work_unit.block!(
        reason: "admission_control",
        details: { "reason" => "worker_host_pressure_high", "source" => "spec" }
      )

      rows = call(subject: "job", section: "rows")
      item = rows[:items].find { |i| i[:id] == job.id }

      # The job must not disappear from the dashboard entirely just because
      # it's no longer "paused" -- it still shows up with its real state.
      expect(item).to be_present
      expect(item[:summary_state]).not_to eq("paused")
      expect(item[:summary_state]).to eq("running")

      paused_folder = SmartFolder.find_builtin_by_attention("paused")
      paused = call(subject: "job", smart_folder_id: paused_folder.id, section: "rows")

      expect(paused[:items].map { |row| row[:id] }).not_to include(job.id)
    end

    it "shows active CI repair despite a resource block while a Run is running" do
      job = Factories.job_record(user: user, repository: repo, state: "approved")
      workflow = WorkUnits::Launcher.instantiate(kind: "ci_failure", job: job)
      workflow.update!(state: "running")
      workflow.work_unit.block!(reason: "resource_safety", details: { "source" => "spec" })
      step = workflow.steps.create!(kind: "grader", position: 1, state: "running")
      step.runs.create!(job: job, user: user, trigger_kind: workflow.trigger_kind, state: "running")

      rows = call(subject: "job", section: "rows")
      item = rows[:items].find { |i| i[:id] == job.id }

      expect(item[:summary_state]).to eq("repairing")
      expect(item[:start_blocked_reason]).to eq("resource_safety")

      paused_folder = SmartFolder.find_builtin_by_attention("paused")
      in_progress_folder = SmartFolder.find_builtin_by_attention("in_progress")

      paused = call(subject: "job", smart_folder_id: paused_folder.id, section: "rows")
      in_progress = call(subject: "job", smart_folder_id: in_progress_folder.id, section: "rows")

      expect(paused[:items].map { |row| row[:id] }).not_to include(job.id)
      expect(in_progress[:items].map { |row| row[:id] }).to include(job.id)
    end

    it "does not offer failed-step Retry while a queued Workflow is current" do
      job = Factories.job_record(user: user, repository: repo, state: "failed", failure_count: 1)
      queued_workflow = Workflow.create!(job: job, trigger_kind: "retry", state: "queued", created_at: 3.minutes.ago)
      queued_step = queued_workflow.steps.create!(kind: "prepare", position: 1, state: "queued")
      queued_step.runs.create!(job: job, user: user, trigger_kind: "retry", state: "queued", created_at: 3.minutes.ago)
      failed_workflow = Workflow.create!(
        job: job,
        trigger_kind: "initial",
        state: "failed",
        failure_count: 1,
        failure_reason: "transient failure",
        created_at: 2.minutes.ago,
        finished_at: 2.minutes.ago
      )
      failed_step = failed_workflow.steps.create!(kind: "implement", position: 1, state: "failed")
      failed_step.runs.create!(
        job: job,
        user: user,
        trigger_kind: "initial",
        state: "failed",
        finished_at: 2.minutes.ago
      )

      rows = call(subject: "job", section: "rows")
      item = rows[:items].find { |i| i[:id] == job.id }

      expect(item[:summary_state]).to eq("failed")
      expect(item[:retry_state]).to include(
        retryable: false,
        state_label: "Waiting for operator"
      )
    end

    it "does not show stale pause artifacts as paused while WorkUnit-owned work is active" do
      job = Factories.job_record(user: user, repository: repo, state: "running")
      owner = Factories.job_record(user: user, repository: repo, state: "running")
      Workflow.create!(
        job: job,
        trigger_kind: "initial",
        state: "running",
        artifacts: {
          "pause_reason" => "workflow_admission_budget",
          "start_blocked_reason" => "workflow_admission_budget"
        }
      )
      workflow = WorkUnits::Launcher.instantiate(kind: "manual", job: owner)
      workflow.update!(state: "running")
      workflow.work_unit.work_unit_members.create!(job: job, role: "member")

      rows = call(subject: "job", section: "rows")
      item = rows[:items].find { |i| i[:id] == job.id }

      expect(item[:summary_state]).to eq("repairing")
      expect(item[:start_blocked_reason]).to be_nil
    end

    it "presents active landing bundle members as landing rows" do
      owner = Factories.job_record(user: user, repository: repo, state: "landing", pr_number: 101)
      member = Factories.job_record(user: user, repository: repo, state: "approved", pr_number: 102)
      stale_member_workflow = Workflow.create!(
        job: member,
        trigger_kind: "visual_diff",
        state: "cancelled",
        finished_at: 2.hours.ago
      )
      workflow = Workflow.create!(
        job: owner,
        trigger_kind: "merge_train",
        state: "running",
        started_at: 5.minutes.ago
      )
      unit = attach_work_unit(workflow, state: "running", kind: "job_bundle", member_jobs: [ owner, member ])
      workflow.steps.create!(kind: "prepare", state: "running")

      expect(unit.work_unit_locks.active.where("lock_key LIKE ?", "landing:repository:%")).to exist

      rows = call(subject: "job", section: "rows")
      items = rows[:items].index_by { |item| item[:id] }

      expect(items.fetch(owner.id)).to include(
        state: "landing",
        summary_state: "landing",
        latest_workflow_id: workflow.id,
        latest_workflow_trigger_kind: "merge_train",
        latest_workflow_state: "running"
      )
      expect(items.fetch(member.id)).to include(
        state: "approved",
        summary_state: "landing",
        latest_workflow_id: workflow.id,
        latest_workflow_trigger_kind: "merge_train",
        latest_workflow_state: "running"
      )
      expect(items.fetch(member.id)[:latest_workflow_id]).not_to eq(stale_member_workflow.id)
      [ owner, member ].each do |job|
        expect(items.fetch(job.id)[:latest_workflow_progress]).to eq(step: "prepare", completed: 0, total: 1)
      end
    end

    it "keeps approved pre-lane landing work approved while retaining workflow and queue metadata" do
      SmartFolder.ensure_builtins_for_subject!("job")
      landing_queue_folder = SmartFolder.find_builtin_by_attention("landing_queue")
      job = Factories.job_record(
        user: user,
        repository: repo,
        state: "approved",
        pr_number: 103,
        landing_queue_blocked_reason: { key: "waiting_landing_lane" }
      )
      workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "queued")
      unit = attach_work_unit(workflow, state: "blocked", kind: "auto_merge", blocked_reason: "active_work_lock")
      unit.work_unit_locks.active.where("lock_key LIKE ?", "landing:repository:%").find_each(&:release!)

      rows = call(subject: "job", smart_folder_id: landing_queue_folder.id, section: "rows")
      item = rows[:items].find { |candidate| candidate[:id] == job.id }

      expect(item).to include(
        state: "approved",
        summary_state: "approved",
        active_workflow_trigger_kind: "auto_merge",
        latest_workflow_id: workflow.id,
        latest_workflow_trigger_kind: "auto_merge",
        landing_queue_wait_reason: { key: "blocked_by_active_landing_unit" }
      )
    end

    it "keeps canonical landing jobs visually landing without a lane lock" do
      job = Factories.job_record(user: user, repository: repo, state: "landing", pr_number: 104)

      rows = call(subject: "job", section: "rows")
      item = rows[:items].find { |candidate| candidate[:id] == job.id }

      expect(item).to include(state: "landing", summary_state: "landing")
    end

    it "batches active landing lane lock lookup for job rows" do
      jobs = 3.times.map do |index|
        job = Factories.job_record(user: user, repository: repo, state: "approved", pr_number: 110 + index)
        workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "queued")
        unit = attach_work_unit(workflow, state: "blocked", kind: "auto_merge", blocked_reason: "active_work_lock")
        unit.work_unit_locks.active.where("lock_key LIKE ?", "landing:repository:%").find_each(&:release!)
        job
      end

      lock_queries = 0
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
        lock_queries += 1 if payload[:sql].match?(/FROM\s+["`]?work_unit_locks["`]?/i)
      end

      result = begin
        call(subject: "job", section: "rows")
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      expect(result[:items].filter_map { |item| item[:id] if jobs.map(&:id).include?(item[:id]) }.size).to eq(3)
      expect(lock_queries).to eq(1)
    end

    it "shows failed jobs with active repair WorkUnits as repairing" do
      job = Factories.job_record(user: user, repository: repo, state: "failed")
      workflow = WorkUnits::Launcher.instantiate(kind: "ci_failure", job: job)
      workflow.update!(state: "running")
      workflow.work_unit.mark_running!

      rows = call(subject: "job", section: "rows")
      item = rows[:items].find { |i| i[:id] == job.id }

      expect(item).to include(
        state: "failed",
        summary_state: "repairing",
        active_workflow_trigger_kind: "ci_failure"
      )
      expect(item[:active_repair_work]).to include(
        kind: "ci_failure",
        workflow_id: workflow.id,
        workflow_state: "running",
        work_unit_id: workflow.work_unit.id,
        work_unit_state: "running"
      )

      in_progress_folder = SmartFolder.find_builtin_by_attention("in_progress")
      just_failed_folder = SmartFolder.find_builtin_by_attention("just_failed")
      in_progress = call(subject: "job", smart_folder_id: in_progress_folder.id, section: "rows")
      just_failed = call(subject: "job", smart_folder_id: just_failed_folder.id, section: "rows")

      expect(in_progress[:items].map { |row| row[:id] }).to include(job.id)
      expect(just_failed[:items].map { |row| row[:id] }).not_to include(job.id)
    end

    it "keeps admission-blocked landing workflows in landing queue instead of paused" do
      job = Factories.job_record(
        user: user,
        repository: repo,
        state: "landing",
        pr_number: 77,
        branch_name: "syrus/issue-77",
        approved_at: 1.minute.ago
      )
      workflow = Workflow.create!(
        job: job,
        trigger_kind: "auto_merge",
        state: "queued",
        artifacts: {
          "start_blocked_reason" => "landing start blocked: workflow admission budget",
          "start_blocked_next_check_at" => 5.minutes.from_now.iso8601
        }
      )
      backfill_work_unit(
        workflow,
        state: "blocked",
        blocked_reason: "admission_control",
        blocked_details: { "start_blocked_reason" => "landing start blocked: workflow admission budget" }
      )
      paused_folder = SmartFolder.find_builtin_by_attention("paused")
      landing_folder = SmartFolder.find_builtin_by_attention("landing_queue")

      paused = call(subject: "job", smart_folder_id: paused_folder.id, section: "rows")
      landing = call(subject: "job", smart_folder_id: landing_folder.id, section: "rows")

      expect(paused[:items].map { |row| row[:id] }).not_to include(job.id)
      expect(landing[:items].map { |row| row[:id] }).to include(job.id)
    end
  end

  describe "blocked_count on queued smart folder" do
    before { SmartFolder.ensure_builtins_for_subject!("job") }

    it "includes blocked_count on the queued folder when blocked jobs exist" do
      queued_job = Factories.job_record(user: user, repository: repo, state: "queued")
      workflow = Workflow.create!(
        job: queued_job,
        trigger_kind: "initial",
        state: "queued",
        artifacts: { "start_blocked_reason" => "urgent_job_active" }
      )
      backfill_work_unit(workflow, state: "blocked", blocked_reason: "urgent_job_active")

      result = call(subject: "job")
      queued_folder = result[:smart_folders].find { |f| f[:key] == "queued" }

      expect(queued_folder[:blocked_count]).to eq(1)
    end

    it "excludes blocked queued jobs owned by other users in team scope" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user, owner: "acme", name: "other-widgets")
      mine = Factories.job_record(user: user, repository: repo, state: "queued")
      theirs = Factories.job_record(user: other_user, repository: other_repo, state: "queued", owner_user: other_user)

      [ mine, theirs ].each do |job|
        workflow = Workflow.create!(
          job: job,
          trigger_kind: "initial",
          state: "queued",
          artifacts: { "start_blocked_reason" => "urgent_job_active" }
        )
        backfill_work_unit(workflow, state: "blocked", blocked_reason: "urgent_job_active")
      end

      result = call(subject: "job", ownership_scope: "team")
      queued_folder = result[:smart_folders].find { |f| f[:key] == "queued" }

      expect(queued_folder[:blocked_count]).to eq(1)
    end

    it "includes blocked_count of zero when no blocked queued jobs exist" do
      Factories.job_record(user: user, repository: repo, state: "queued")

      result = call(subject: "job")
      queued_folder = result[:smart_folders].find { |f| f[:key] == "queued" }

      expect(queued_folder[:blocked_count]).to eq(0)
    end

    it "does not include blocked_count on non-queued folders" do
      result = call(subject: "job")
      inbox_folder = result[:smart_folders].find { |f| f[:key] == "inbox" }

      expect(inbox_folder).not_to have_key(:blocked_count)
    end
  end

  describe "epics_claimable smart folder visibility on single-user instances" do
    it "hides the claimable folder when there is only one user" do
      result = call(subject: "epic")

      expect(result[:smart_folders].map { |f| f[:key] }).not_to include("epics_claimable")
    end

    it "shows the claimable folder when there are multiple users" do
      # "Multiple users" means multiple users who can reach the active
      # repositories: team_user_count scopes to RepositoryMembership, so an
      # unrelated account does not make a team folder appear.
      RepositoryMembership.create!(repository: repo, user: Factories.user, role: "write")

      result = call(subject: "epic")

      expect(result[:smart_folders].map { |f| f[:key] }).to include("epics_claimable")
    end

    it "still shows the claimable folder when it is the currently active folder, even for a single user" do
      SmartFolder.ensure_builtins_for_subject!("epic")
      claimable_folder = SmartFolder.for_subject("epic").builtin.find { |f| f.builtin_key == "epics_claimable" }

      result = call(subject: "epic", smart_folder_id: claimable_folder.id)

      expect(result[:smart_folders].map { |f| f[:key] }).to include("epics_claimable")
    end
  end

  describe "fast built-in smart folder counts" do
    before { SmartFolder.ensure_builtins_for_subject!("job") }

    it "keeps the optimized inbox count aligned with the generic inbox filter" do
      inbox_folder = SmartFolder.find_builtin_by_attention("inbox")
      implemented = Factories.job_record(user: user, repository: repo, state: "implemented")
      failed = Factories.job_record(user: user, repository: repo, state: "failed")
      running = Factories.job_record(user: user, repository: repo, state: "implemented")
      workflow = Workflow.create!(job: running, trigger_kind: "initial", state: "running")
      backfill_work_unit(workflow)
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user, owner: "acme", name: "other")
      Factories.job_record(user: other_user, owner_user: other_user, repository: other_repo, state: "implemented")

      result = call(subject: "job", section: "chrome")
      count = result.fetch(:smart_folders).find { |folder| folder[:key] == "inbox" }.fetch(:count)
      generic_count = Jobs::Filter.from_tree(inbox_folder.filter, user: user)
                                  .apply(App::DashboardPayload.new(user: user, params: ActionController::Parameters.new(subject: "job")).send(:jobs_base_scope))
                                  .count

      expect(count).to eq(generic_count)
      expect(count).to eq(2)
      expect([ implemented, failed ].map(&:id)).to all(be_present)
    end

    it "counts structured landing failures without reading a removed legacy reason prefix" do
      Factories.job_record(
        user: user,
        repository: repo,
        state: "approved",
        landing_failure_reason: "operator-visible landing failure",
        landing_failure_code: "merge_failed"
      )

      result = call(subject: "job", section: "chrome")
      count = result.fetch(:smart_folders).find { |folder| folder[:key] == "inbox" }.fetch(:count)

      expect(count).to eq(1)
    end
  end

  describe "smart folder count caching" do
    before { SmartFolder.ensure_builtins_for_subject!("job") }

    # A TTL-aligned instant after the setup records' commits have settled; see
    # spec/services/app/dashboard_counts_cache_spec.rb for the bucket contract.
    let(:counts_t0) { Time.zone.at(((Time.current.to_i / App::DashboardChromeCache::COUNTS_TTL) + 2) * App::DashboardChromeCache::COUNTS_TTL) }
    let(:revision_step) { (App::DashboardChromeCache::COUNT_REVISION_GRANULARITY * 2).seconds }

    it "keeps stable sidebar counts cached within the counts TTL and recomputes volatile counts" do
      cache_store = ActiveSupport::Cache::MemoryStore.new
      fetch_keys = []
      computed_folder_ids = []

      allow(SyrusVersion).to receive(:current).and_return("revision-that-must-not-enter-folder-count-cache")
      allow(Rails).to receive(:cache).and_return(cache_store)
      allow(cache_store).to receive(:fetch).and_wrap_original do |method, key, **options, &block|
        fetch_keys << key
        method.call(key, **options, &block)
      end
      allow_any_instance_of(described_class).to receive(:smart_folder_count_uncached).and_wrap_original do |method, folder|
        computed_folder_ids << folder.id
        method.call(folder)
      end

      first = travel_to(counts_t0) { call(subject: "job", section: "chrome") }
      second = travel_to(counts_t0 + (App::DashboardChromeCache::COUNTS_TTL - 1).seconds) do
        call(subject: "job", section: "chrome")
      end
      active_folder_id = first[:active_smart_folder_id]
      volatile_ids = SmartFolder.builtins(:job)
                                .select { |folder| folder.builtin_key.in?(%w[in_progress waiting_for_answer paused queued landing_queue blocked]) }
                                .map(&:id)
      stable_counted_ids = SmartFolder.for_subject("job")
                                      .where("user_id IS NULL OR user_id = ?", user.id)
                                      .where.not(id: volatile_ids)
                                      .select { |folder| !folder.builtin? || folder.visibility.in?([ :always, :when_present ]) || folder.id == active_folder_id }
                                      .map(&:id)
      stable_uncounted_ids = SmartFolder.for_subject("job")
                                        .where("user_id IS NULL OR user_id = ?", user.id)
                                        .where.not(id: volatile_ids + stable_counted_ids)
                                        .pluck(:id)

      expect(second[:smart_folders].map { |folder| [ folder[:id], folder[:count] ] }).to eq(
        first[:smart_folders].map { |folder| [ folder[:id], folder[:count] ] }
      )
      expect(fetch_keys.select { |key| Array(key).first == "dashboard_smart_folder_counts" }.size).to eq(2)
      expect(fetch_keys.flatten).not_to include("revision-that-must-not-enter-folder-count-cache")
      expect(fetch_keys).not_to include(a_collection_including("dashboard_smart_folder_count"))
      expect(computed_folder_ids.tally).to include(stable_counted_ids.index_with(1))
      expect(computed_folder_ids.tally).to include(volatile_ids.index_with(2))
      expect(computed_folder_ids & stable_uncounted_ids).to be_empty
    end

    it "isolates count snapshots by user, repository scope, ownership scope, selected owner, and subject" do
      cache_store = ActiveSupport::Cache::MemoryStore.new
      fetch_keys = []
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user, owner: "other", name: "count-cache")
      RepositoryMembership.create!(repository: repo, user: other_user, role: "read")

      allow(Rails).to receive(:cache).and_return(cache_store)
      allow(cache_store).to receive(:fetch).and_wrap_original do |method, key, **options, &block|
        fetch_keys << key if Array(key).first == "dashboard_smart_folder_counts"
        method.call(key, **options, &block)
      end

      call(subject: "job", section: "chrome", ownership_scope: "mine")
      call(subject: "job", section: "chrome", ownership_scope: "team")
      call(subject: "job", section: "chrome", ownership_scope: "user", owner_id: other_user.id)
      described_class.call(user: other_user, params: ActionController::Parameters.new(subject: "job", section: "chrome"))
      call(subject: "workflow", section: "chrome")

      expect(fetch_keys.map { |key| key[1] }).to include(user.id, other_user.id)
      expect(fetch_keys.map { |key| key[3] }).to include("mine", "team", "user")
      expect(fetch_keys).to include(a_collection_including(other_user.id))
      repository_scopes = fetch_keys.map { |key| key[5] }
      expect(repository_scopes).to include([ repo.id ])
      expect(repository_scopes).to include(match_array([ repo.id, other_repo.id ]))
      expect(fetch_keys.map { |key| key[2] }).to include("job", "workflow")
      expect(fetch_keys.uniq.size).to eq(fetch_keys.size)
    end

    it "invalidates nonvolatile counts after relevant job, workflow, epic, and smart-folder mutations" do
      cache_store = ActiveSupport::Cache::MemoryStore.new
      computed_folder_ids = []
      job = Factories.job_record(user: user, repository: repo, state: "backlog")
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "queued")
      epic = Factories.epic(user: user, repository: repo)
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        kind: "user_defined",
        name: "Backlog work",
        filter: { "and" => [] }
      )

      allow(Rails).to receive(:cache).and_return(cache_store)
      allow_any_instance_of(described_class).to receive(:smart_folder_count_uncached).and_wrap_original do |method, counted_folder|
        computed_folder_ids << counted_folder.id
        method.call(counted_folder)
      end

      # Each mutation lands in its own revision bucket (same-bucket follow-ups
      # are coalesced and surface a bucket later), all within one TTL bucket.
      travel_to(counts_t0) { call(subject: "job", section: "chrome") }
      travel_to(counts_t0 + 1.second) { call(subject: "job", section: "chrome") }
      expect(computed_folder_ids.count(folder.id)).to eq(1)

      [
        -> { job.update!(priority: "high") },
        -> { workflow.update!(state: "running") },
        -> { epic.update!(title: "Updated epic") },
        -> { folder.update!(name: "Renamed backlog work") }
      ].each.with_index(1) do |mutation, step|
        travel_to(counts_t0 + revision_step * step) do
          mutation.call
          call(subject: "job", section: "chrome")
        end
      end

      expect(computed_folder_ids.count(folder.id)).to eq(5)
    end

    it "invalidates workflow counts after parent-job ownership changes" do
      cache_store = ActiveSupport::Cache::MemoryStore.new
      computed_folder_ids = []
      other_user = Factories.user

      allow(Rails).to receive(:cache).and_return(cache_store)

      job = Factories.job_record(user: user, owner_user: user, repository: repo, state: "backlog")
      Workflow.create!(job: job, trigger_kind: "initial", state: "queued")
      folder = SmartFolder.create!(
        user: user,
        subject_type: "workflow",
        kind: "user_defined",
        name: "My workflows",
        filter: { "and" => [] }
      )

      allow_any_instance_of(described_class).to receive(:smart_folder_count_uncached).and_wrap_original do |method, counted_folder|
        computed_folder_ids << counted_folder.id
        method.call(counted_folder)
      end

      first = travel_to(counts_t0) { call(subject: "workflow", section: "chrome", ownership_scope: "mine") }
      cached = travel_to(counts_t0 + 1.second) { call(subject: "workflow", section: "chrome", ownership_scope: "mine") }
      invalidated = travel_to(counts_t0 + revision_step) do
        job.update!(owner_user: other_user)
        call(subject: "workflow", section: "chrome", ownership_scope: "mine")
      end

      expect(first[:smart_folders].find { |item| item[:id] == folder.id }[:count]).to eq(1)
      expect(cached[:smart_folders].find { |item| item[:id] == folder.id }[:count]).to eq(1)
      expect(invalidated[:smart_folders].find { |item| item[:id] == folder.id }[:count]).to eq(0)
      expect(computed_folder_ids.count(folder.id)).to eq(2)
    end
  end

  describe "start_blocked filter" do
    it "filters job items to queued workflows with a start blocked reason" do
      blocked_job = Factories.job_record(user: user, repository: repo, state: "queued")
      unblocked_job = Factories.job_record(user: user, repository: repo, state: "queued")
      workflow = Workflow.create!(
        job: blocked_job,
        trigger_kind: "initial",
        state: "queued",
        artifacts: { "start_blocked_reason" => "main_branch_broken" }
      )
      backfill_work_unit(
        workflow,
        state: "blocked",
        blocked_reason: "main_branch_health",
        blocked_details: { "start_blocked_reason" => "main_branch_broken" }
      )
      Workflow.create!(job: unblocked_job, trigger_kind: "initial", state: "queued")

      result = call(subject: "job", start_blocked: "1")

      expect(result[:items].map { |item| item[:id] }).to contain_exactly(blocked_job.id)
    end
  end

  describe "job_epic_json counts" do
    let(:other_user) { Factories.user }
    let(:epic) { Factories.epic(user: user, repository: repo) }

    it "reports jobs_count as the true epic total even when some jobs are excluded by the ownership filter" do
      job1 = Factories.job_record(user: user, repository: repo, epic: epic, owner_user: user, issue_number: 101)
      job2 = Factories.job_record(user: user, repository: repo, epic: epic, owner_user: user, issue_number: 102)
      # A mismatched owner can no longer be assigned into a populated Epic
      # through the normal create/update path (Job's
      # epic_children_share_one_effective_owner validation) -- simulate a
      # legacy/pre-existing multi-owner Epic by flipping the owner directly.
      job3 = Factories.job_record(user: user, repository: repo, epic: epic, owner_user: user, issue_number: 103)
      job3.update_column(:owner_user_id, other_user.id)

      result = call(subject: "job", scope: "mine")

      visible_ids = result[:items].map { |j| j[:id] }
      expect(visible_ids).to include(job1.id, job2.id)
      expect(visible_ids).not_to include(job3.id)

      item = result[:items].find { |j| j[:id] == job1.id }
      # jobs_count must reflect all 3 epic jobs, not just the 2 visible in the "mine" scope
      expect(item.dig(:epic, :jobs_count)).to eq(3)
    end

    it "reports landed_jobs_count counting only pr_merged and external_pr_merged closure reasons" do
      open_job = Factories.job_record(user: user, repository: repo, epic: epic, owner_user: user, issue_number: 101)
      Factories.job_record(user: user, repository: repo, epic: epic, owner_user: user,
                           issue_number: 102, state: "closed", closure_reason: "pr_merged")
      Factories.job_record(user: user, repository: repo, epic: epic, owner_user: user,
                           issue_number: 103, state: "closed", closure_reason: "external_pr_merged")
      Factories.job_record(user: user, repository: repo, epic: epic, owner_user: user,
                           issue_number: 104, state: "closed", closure_reason: "no_changes")

      result = call(subject: "job", scope: "mine")
      item = result[:items].find { |j| j[:id] == open_job.id }

      expect(item.dig(:epic, :jobs_count)).to eq(4)
      # no_changes does not count as landed; only pr_merged and external_pr_merged do
      expect(item.dig(:epic, :landed_jobs_count)).to eq(2)
    end
  end

  describe "epic row job aggregates" do
    it "bounds descriptions on compact epic rows" do
      epic = Factories.epic(user: user, repository: repo, description: "x" * 300)

      result = call(subject: "epic", view: "list", section: "rows")
      item = result[:items].find { |row| row[:id] == epic.id }

      expect(item[:description].length).to eq(200)
      expect(item[:description]).to end_with("...")
    end

    it "serializes epic job state without loading full child job rows" do
      epic = Factories.epic(user: user, repository: repo, state: "in_progress")
      Factories.job_record(user: user, repository: repo, epic: epic, issue_number: 201, state: "approved", commits_behind_base: 4)
      Factories.job_record(user: user, repository: repo, epic: epic, issue_number: 202, state: "closed", closure_reason: "pr_merged")
      Factories.job_record(user: user, repository: repo, epic: epic, issue_number: 203, state: "closed", closure_reason: "external_pr_closed")
      Factories.job_record(user: user, repository: repo, epic: epic, issue_number: 204, state: "landing")

      queries = []
      callback = lambda do |_name, _started, _finished, _id, payload|
        next if payload[:name] == "SCHEMA"
        next if payload[:cached]

        queries << payload[:sql].to_s.squish
      end

      result = nil
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        result = call(subject: "epic", view: "list", section: "rows")
      end

      item = result[:items].find { |row| row[:id] == epic.id }
      expect(item).to include(
        jobs_count: 4,
        landed_jobs_count: 1,
        max_commits_behind_base: 4,
        stuck: false,
        all_jobs_closed: false,
        landing: true
      )
      expect(item[:job_state_counts]).to eq("approved" => 1, "closed" => 1, "merged" => 1, "landing" => 1)
      expect(queries.grep(/SELECT ["`]?jobs["`]?\.\* FROM ["`]?jobs["`]?/i)).to be_empty
    end

    it "matches grouped and fallback Epic counts with Job summaries across outcomes and runtime overrides" do
      epic = Factories.epic(user: user, repository: repo, state: "in_progress")
      attrs = %w[external_pr_merged external_pr_closed cancelled investigation_reported too_many_failures].map do |reason|
        { state: "closed", closure_reason: reason }
      end
      attrs.push(
        { state: "approved" }, { state: "landing", landing_failure_reason: "Merge failed" },
        { state: "failed" }, { state: "running", manual_paused: true }, { state: "approved" }, { state: "failed" }
      )
      jobs = attrs.each_with_index.map do |attributes, i|
        Factories.job_record(user: user, repository: repo, epic: epic, issue_number: 300 + i, **attributes)
      end
      lane = Workflow.create!(job: jobs[-2], trigger_kind: "auto_merge", state: "running")
      attach_work_unit(lane, state: "running", kind: "auto_merge")
      repair = Workflow.create!(job: jobs.last, trigger_kind: "ci_failure", state: "running")
      attach_work_unit(repair, state: "running", kind: "ci_failure")
      repair.work_unit.block!(reason: "provider_availability")
      step = repair.steps.create!(kind: "grader", position: 1, state: "running")
      step.runs.create!(job: jobs.last, user: jobs.last.user, trigger_kind: repair.trigger_kind, state: "running")
      expected = {
        "merged" => 1, "closed" => 1, "cancelled" => 1, "completed" => 1, "gave_up" => 1, "approved" => 1,
        "landing_failed" => 1, "failed" => 1, "paused" => 1, "landing" => 1, "repairing" => 1
      }
      payload = described_class.new(user: user, params: ActionController::Parameters.new(subject: "epic"))
      fallback = payload.send(:epic_json, epic.reload)
      payload.send(:preload_epic_dashboard_job_stats, [ epic ])
      grouped = payload.send(:epic_json, epic)
      [ fallback, grouped ].each do |item|
        expect(item).to include(jobs_count: jobs.size, landed_jobs_count: 1, job_state_counts: expected,
          work_status: hash_including(effective_state: "landing"))
      end
      payload.send(:preload_job_runtime_state, jobs)
      expect(jobs.map { |job| payload.send(:summary_state, job) }.tally).to eq(expected)
    end

    it "reports landing false when no child Job is landing" do
      epic = Factories.epic(user: user, repository: repo, state: "in_progress")
      Factories.job_record(user: user, repository: repo, epic: epic, issue_number: 201, state: "approved")

      result = call(subject: "epic", view: "list", section: "rows")

      item = result[:items].find { |row| row[:id] == epic.id }
      expect(item[:landing]).to eq(false)
    end
  end

  describe "workflow row step counts" do
    it "serializes step counts without loading full step rows" do
      job = Factories.job_record(user: user, repository: repo, issue_number: 301)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      Step.create!(workflow: workflow, kind: "prepare", position: 1, state: "succeeded")
      Step.create!(workflow: workflow, kind: "implement", position: 2, state: "running")
      Step.create!(workflow: workflow, kind: "summarize", position: 3, state: "queued")

      queries = []
      callback = lambda do |_name, _started, _finished, _id, payload|
        next if payload[:name] == "SCHEMA"
        next if payload[:cached]

        queries << payload[:sql].to_s.squish
      end

      result = nil
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        result = call(subject: "workflow", section: "rows")
      end

      item = result[:items].find { |row| row[:id] == workflow.id }
      expect(item[:steps_count]).to eq(3)
      expect(queries.grep(/SELECT ["`]?steps["`]?\.\* FROM ["`]?steps["`]?/i)).to be_empty
      expect(queries.grep(/FROM ["`]?steps["`]?/i).size).to eq(1)
    end
  end

  describe "dashboard UI slot panels" do
    before { SmartFolder.ensure_builtins_for_subject!("job") }

    let(:inbox_folder) { SmartFolder.find_builtin_by_attention("inbox") }

    it "resolves plugin panels for the jobs dashboard notice slot" do
      panel = { id: "test.notice", component: "test/Notice", order: 10 }

      expect(App::UiSlotsPayload).to receive(:panels_for).exactly(3).times do |slot:, context:, cacheable:|
        next [] if slot == "dashboard.banner"

        expect(slot).to eq("dashboard.jobs.notice")
        expect(context[:user]).to eq(user)
        expect(context[:subject]).to eq("job")
        expect(context[:active_smart_folder]).to eq(inbox_folder)
        expect(context[:active_repositories_scope]).to respond_to(:where)
        expect(context[:accessible_jobs_scope]).to respond_to(:where)
        cacheable ? [ panel ] : []
      end

      result = call(subject: "job", smart_folder_id: inbox_folder.id)

      expect(result[:ui_panels]).to eq([ panel ])
    end

    it "does not add deleted core attention notices to dashboard panels" do
      user.update!(global_role: "admin")
      landing_queue_folder = SmartFolder.find_builtin_by_attention("landing_queue")

      expect(call(subject: "job", smart_folder_id: inbox_folder.id)[:ui_panels]).to be_empty
      expect(call(subject: "job", smart_folder_id: landing_queue_folder.id)[:ui_panels]).to be_empty
      expect(call(subject: "epic")[:ui_panels]).to be_empty
    end

    it "does not add deleted core attention notices for non-admins" do
      non_admin = Factories.user(admin: false)
      non_admin.update!(global_role: "user")

      result = described_class.call(
        user: non_admin,
        params: ActionController::Parameters.new(subject: "job", smart_folder_id: inbox_folder.id)
      )

      expect(result[:ui_panels]).to be_empty
    end

    it "keeps resolved plugin panels in chrome rather than rows" do
      panel = { id: "test.notice", component: "test/Notice", order: 10 }
      allow(App::UiSlotsPayload).to receive(:panels_for) do |cacheable:, **|
        cacheable ? [ panel ] : []
      end

      rows = call(subject: "job", section: "rows", smart_folder_id: inbox_folder.id)
      chrome = call(subject: "job", section: "chrome", smart_folder_id: inbox_folder.id)

      expect(rows).not_to have_key(:ui_panels)
      expect(chrome[:ui_panels]).to eq([ panel ])
    end

    it "does not expose the old core-owned untagged issues payload" do
      result = call(subject: "job", smart_folder_id: inbox_folder.id)

      expect(result).not_to have_key(:untagged_issues)
    end
  end

  describe "stable dashboard chrome caching" do
    let(:cache_store) { ActiveSupport::Cache::MemoryStore.new }

    before do
      SmartFolder.ensure_builtins_for_subject!("job")
      allow(Rails).to receive(:cache).and_return(cache_store)
      allow(App::UiSlotsPayload).to receive(:panels_for) do |context:, cacheable:, **|
        cacheable ? [ { id: "notice-#{context.fetch(:user).id}", component: "test/Notice" } ] : []
      end
    end

    it "returns equivalent cached and uncached chrome while building stable chrome once" do
      builds = 0
      allow_any_instance_of(described_class).to receive(:build_stable_chrome_payload).and_wrap_original do |method|
        builds += 1
        method.call
      end

      uncached = call(subject: "job", section: "chrome")
      cached = call(subject: "job", section: "chrome")

      expect(cached).to eq(uncached)
      expect(builds).to eq(1)
    end

    it "rebuilds volatile plugin panels without rebuilding stable chrome" do
      volatile_revision = 0
      allow(App::UiSlotsPayload).to receive(:panels_for) do |slot:, cacheable:, **|
        if slot == "dashboard.banner"
          []
        elsif cacheable
          [ { id: "stable", component: "test/Stable", order: 20 } ]
        else
          volatile_revision += 1
          [ { id: "volatile-#{volatile_revision}", component: "test/Volatile", order: 10 } ]
        end
      end
      builds = 0
      allow_any_instance_of(described_class).to receive(:build_stable_chrome_payload).and_wrap_original do |method|
        builds += 1
        method.call
      end

      first = call(subject: "job", section: "chrome")
      second = call(subject: "job", section: "chrome")

      expect(first.fetch(:ui_panels).map { |panel| panel.fetch(:id) }).to eq(%w[volatile-1 stable])
      expect(second.fetch(:ui_panels).map { |panel| panel.fetch(:id) }).to eq(%w[volatile-2 stable])
      expect(builds).to eq(1)
    end

    it "rotates stable cache keys when preferences, folders, permissions, plugins, or repositories change" do
      plugin = PluginRecord.find_or_create_by!(name: "dashboard-cache-spec")
      folder = SmartFolder.create!(
        user: user,
        subject_type: "job",
        kind: "user_defined",
        name: "Mine",
        filter: { "and" => [] }
      )
      builds = 0
      allow_any_instance_of(described_class).to receive(:build_stable_chrome_payload).and_wrap_original do |method|
        builds += 1
        method.call
      end

      call(subject: "job", section: "chrome")
      call(subject: "job", section: "chrome")
      expect(builds).to eq(1)

      user.update_dashboard_columns!(subject: "job", columns: %w[priority])
      user.reload
      call(subject: "job", section: "chrome")
      expect(builds).to eq(2)

      folder.update!(name: "My work")
      call(subject: "job", section: "chrome")
      expect(builds).to eq(3)

      repo.membership_for(user).update!(role: "write")
      call(subject: "job", section: "chrome")
      expect(builds).to eq(4)

      plugin.update!(config: { "banner" => true })
      call(subject: "job", section: "chrome")
      expect(builds).to eq(5)

      repo.update!(trigger_label: "dashboard-cache-spec")
      call(subject: "job", section: "chrome")
      expect(builds).to eq(6)
    end

    it "isolates stable chrome by user and keeps volatile counts fresh" do
      other_user = Factories.user
      Factories.repository(user: other_user, owner: "other", name: "dashboard-cache")

      first = call(subject: "job", section: "chrome")
      Factories.job_record(user: user, repository: repo, state: "queued")
      user.update_columns(landing_paused: true)
      second = call(subject: "job", section: "chrome")
      other = described_class.call(
        user: other_user,
        params: ActionController::Parameters.new(subject: "job", section: "chrome")
      )

      expect(second.dig(:counts, :jobs)).to eq(first.dig(:counts, :jobs) + 1)
      expect(first.dig(:landing_queue, :paused)).to be(false)
      expect(second.dig(:landing_queue, :paused)).to be(true)
      expect(first.fetch(:ui_panels).sole.fetch(:id)).to eq("notice-#{user.id}")
      expect(other.fetch(:ui_panels).sole.fetch(:id)).to eq("notice-#{other_user.id}")
    end
  end

  describe "job bulk action eligibility" do
    it "exposes per-row bulk actions that match dashboard mutation eligibility" do
      repo.update!(auto_merge_enabled: true)
      backlogged = Factories.job_record(user: user, repository: repo, kind: "direct", state: "backlog", issue_number: nil, owner_user: user)
      queued = Factories.job_record(user: user, repository: repo, kind: "direct", state: "queued", issue_number: nil, owner_user: user)
      paused = Factories.job_record(user: user, repository: repo, kind: "direct", state: "running", issue_number: nil, owner_user: user, manual_paused: true, manual_paused_by_user: user, manual_paused_at: Time.current)
      implemented = Factories.job_record(user: user, repository: repo, kind: "direct", state: "implemented", issue_number: nil, owner_user: user)

      result = call(subject: "job", section: "rows")
      items = result.fetch(:items).index_by { |item| item.fetch(:id) }

      expect(items.fetch(backlogged.id).fetch(:bulk_actions)).to include(
        release_from_backlog: true,
        move_to_backlog: false,
        unpause: false,
        approve: false
      )
      expect(items.fetch(queued.id).fetch(:bulk_actions)).to include(
        release_from_backlog: false,
        move_to_backlog: true,
        unpause: false,
        approve: false
      )
      expect(items.fetch(paused.id).fetch(:bulk_actions)).to include(
        pause: false,
        unpause: true,
        approve: false
      )
      expect(items.fetch(implemented.id).fetch(:bulk_actions)).to include(
        release_from_backlog: false,
        move_to_backlog: false,
        unpause: false,
        approve: true
      )
    end

    it "hides approval in bulk actions when bulk approve would skip the job" do
      repo.update!(auto_merge_enabled: false)
      job = Factories.job_record(user: user, repository: repo, kind: "direct", state: "implemented", issue_number: nil, owner_user: user)

      result = call(subject: "job", section: "rows")
      item = result.fetch(:items).find { |row| row.fetch(:id) == job.id }

      expect(item.fetch(:bulk_actions)).to include(approve: false)
    end

    it "does not offer owner-only bulk mutations to a repository writer" do
      repo.update!(auto_merge_enabled: true)
      writer = Factories.user
      RepositoryMembership.create!(repository: repo, user: writer, role: "write")
      job = Factories.job_record(user: user, repository: repo, state: "implemented", owner_user: user)

      result = described_class.call(
        user: writer,
        params: ActionController::Parameters.new(subject: "job", section: "rows")
      )
      actions = result.fetch(:items).find { |row| row.fetch(:id) == job.id }.fetch(:bulk_actions)

      expect(actions).to include(
        approve: true,
        retry: false,
        pause: false,
        unpause: false,
        set_priority: false,
        assign_owner: false,
        claim: true
      )
    end

    it "uses the preloaded latest workflow for retry eligibility" do
      job = Factories.job_record(user: user, repository: repo, kind: "direct", state: "queued", issue_number: nil, owner_user: user)
      Workflow.create!(job: job, trigger_kind: "initial", state: "failed")

      allow_any_instance_of(Job).to receive(:latest_workflow).and_raise("latest workflow should be preloaded")

      result = call(subject: "job", section: "rows")
      item = result.fetch(:items).find { |row| row.fetch(:id) == job.id }

      expect(item.fetch(:bulk_actions)).to include(retry: true)
    end
  end

  describe "localized presentation copy" do
    it "localizes German enum and serializer labels without changing their raw values" do
      direct_job = Factories.job_record(
        user: user,
        repository: repo,
        kind: "direct",
        issue_number: nil,
        issue_title: nil
      )
      teammate = Factories.user
      RepositoryMembership.create!(repository: repo, user: teammate, role: "write")
      epic = Factories.epic(user: user, repository: repo, state: "ready", owner: nil, owner_user: nil)

      controls = I18n.with_locale(:de) { call(subject: "job", section: "controls") }
      rows = I18n.with_locale(:de) { call(subject: "job", section: "rows") }
      epic_rows = I18n.with_locale(:de) { call(subject: "epic", view: "list", section: "rows", ownership_scope: "team") }

      expect(controls.dig(:controls, :priorities)).to include(value: "urgent", label: "Dringend")
      expect(controls.dig(:controls, :ownership_scopes)).to include(value: "claimable", label: "Übernehmbar")
      expect(controls.dig(:controls, :columns, :required)).to include(key: "issue", title: "Issue")
      expect(controls.dig(:controls, :kanban_lanes)).to include(key: "running", title: "Läuft")

      direct_row = rows.fetch(:items).find { |row| row.fetch(:id) == direct_job.id }
      expect(direct_row).to include(kind: "direct", title: "Direkt")

      epic_row = epic_rows.fetch(:items).find { |row| row.fetch(:id) == epic.id }
      expect(epic_row.dig(:owner_badge, :kind)).to eq("claimable")
      expect(epic_row.dig(:owner_badge, :label)).to eq("Übernehmbar")
    end

    it "localizes Latin presentation labels while preserving domain nouns and raw keys" do
      result = I18n.with_locale(:la) { call(subject: "workflow", section: "controls") }

      expect(result.dig(:controls, :priorities)).to include(value: "medium", label: "Media")
      expect(result.dig(:controls, :ownership_scopes)).to include(value: "mine", label: "Mea")
      expect(result.dig(:controls, :columns, :required)).to include(key: "workflow", title: "Workflow")
      expect(result.dig(:controls, :columns, :optional).map { |column| column.fetch(:key) }).not_to include(
        "run_count", "worker_hostname", "worker_storage_key", "cleaned_up_at"
      )
      expect(result.dig(:controls, :kanban_lanes)).to include(key: "done", title: "Perfectum")
    end
  end
end
