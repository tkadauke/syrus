require "rails_helper"

RSpec.describe AgentActivity::SessionsQuery do
  let_it_be(:operator) { Factories.user(admin: false) }
  let_it_be(:my_repository) { Factories.repository(user: operator) }
  let_it_be(:other_repository) { Factories.repository(user: Factories.user) }

  def sessions_for(scope:, user:, page: 1, per: AgentActivity::SessionsQuery::DEFAULT_PER)
    filter = AgentActivity::Filter.new(nil, user: user)
    described_class.call(scope: scope, user: user, filter: filter, page: page, per: per)
  end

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

  def record_chat_process(chat, started_at:, finished_at:, outcome:)
    agent = Agent.find_or_create_for!(chat)
    SpawnedProcess.create!(
      agent: agent,
      chat_session: chat,
      kind: "agent",
      command: "codex exec",
      hostname: "spec-host",
      started_at: started_at,
      finished_at: finished_at,
      outcome: outcome
    )
    agent
  end

  def design_doc_agent_run(requested_by_user:, title: "Design notes", repository: nil)
    doc = DesignDocs::DesignDoc.create!(
      owner_user: requested_by_user,
      title: title,
      markdown: "Alpha beta gamma",
      visibility: "private"
    )
    DesignDocs::DesignDocRepository.create!(design_doc: doc, repository: repository) if repository
    version = doc.versions.create!(markdown: doc.markdown, version_number: 1, actor_kind: "user", actor_user: requested_by_user)
    doc.update!(current_version: version)
    comment_result = DesignDocs::CreateComment.call(
      design_doc: doc,
      user: requested_by_user,
      attributes: { body: "Please help", start_offset: 0, end_offset: 5, selected_markdown: "Alpha" }
    )
    DesignDocs::DesignDocAgentRun.create!(
      design_doc: doc,
      thread: comment_result.thread,
      triggering_comment: comment_result.comment,
      requested_by_user: requested_by_user,
      base_version: version,
      agent_provider: "codex",
      status: "succeeded",
      started_at: 2.minutes.ago,
      finished_at: 1.minute.ago
    )
  end

  def record_design_doc_process(run)
    agent = Agent.find_or_create_for!(run)
    SpawnedProcess.create!(
      agent: agent,
      kind: "agent",
      command: "codex exec",
      hostname: "spec-host",
      started_at: 1.minute.ago,
      finished_at: 30.seconds.ago,
      outcome: "succeeded"
    )
    agent
  end

  def row_job_ids(result)
    result[:rows].map { |agent| agent.resumable.job_id }
  end

  def explain_details(relation)
    ActiveRecord::Base.connection
      .select_rows("EXPLAIN QUERY PLAN #{relation.to_sql}")
      .map(&:last)
  end

  it "only includes Runs whose Step is agentic" do
    job = agent_activity_job_with_run(repository: my_repository, user: operator, step_attrs: { kind: "implement" }, run_attrs: { state: "running", started_at: 1.minute.ago })
    agent_activity_job_with_run(repository: my_repository, user: operator, step_attrs: { kind: "prepare" }, run_attrs: { state: "running", started_at: 1.minute.ago })

    result = sessions_for(scope: :mine, user: operator)

    expect(row_job_ids(result)).to eq([ job.id ])
  end

  describe "scope: :mine" do
    it "includes sessions on repositories the user belongs to" do
      job = agent_activity_job_with_run(repository: my_repository, user: operator, run_attrs: { state: "running", started_at: 1.minute.ago })

      result = sessions_for(scope: :mine, user: operator)

      expect(row_job_ids(result)).to contain_exactly(job.id)
    end

    it "excludes sessions on repositories the user does not belong to and does not own" do
      agent_activity_job_with_run(repository: other_repository, user: other_repository.user, run_attrs: { state: "running", started_at: 1.minute.ago })

      result = sessions_for(scope: :mine, user: operator)

      expect(result[:rows]).to be_empty
    end

    it "includes a Job the user effectively owns even on a repository they don't otherwise belong to" do
      job = agent_activity_job_with_run(repository: other_repository, user: operator, owner_user: operator, run_attrs: { state: "running", started_at: 1.minute.ago })

      result = sessions_for(scope: :mine, user: operator)

      expect(row_job_ids(result)).to contain_exactly(job.id)
    end

    it "includes sessions on a repository granted through Team membership, mirroring Job.accessible_to" do
      team_member = Factories.user
      team = Team.create!(name: "Platform")
      team.team_memberships.create!(user: team_member, role: "member")
      team.team_repositories.create!(repository: other_repository, role: "read")
      job = agent_activity_job_with_run(repository: other_repository, user: other_repository.user, run_attrs: { state: "running", started_at: 1.minute.ago })

      result = sessions_for(scope: :mine, user: team_member)

      expect(row_job_ids(result)).to contain_exactly(job.id)
    end

    it "includes sessions on an upstream repository of a repository the user belongs to, mirroring Job.accessible_to" do
      upstream_repository = Factories.repository(user: Factories.user)
      Factories.repository(user: operator, upstream_repository: upstream_repository)
      job = agent_activity_job_with_run(repository: upstream_repository, user: upstream_repository.user, run_attrs: { state: "running", started_at: 1.minute.ago })

      result = sessions_for(scope: :mine, user: operator)

      expect(row_job_ids(result)).to contain_exactly(job.id)
    end

    it "matches exactly the Job set predicted by Job.accessible_to/effectively_owned_by" do
      team_member = Factories.user
      team = Team.create!(name: "Platform")
      team.team_memberships.create!(user: team_member, role: "member")
      team.team_repositories.create!(repository: other_repository, role: "read")

      upstream_repository = Factories.repository(user: Factories.user)
      Factories.repository(user: team_member, upstream_repository: upstream_repository)

      owned_elsewhere = Factories.repository(user: Factories.user)

      visible_via_team = agent_activity_job_with_run(repository: other_repository, user: other_repository.user, run_attrs: { state: "running", started_at: 3.minutes.ago })
      visible_via_upstream = agent_activity_job_with_run(repository: upstream_repository, user: upstream_repository.user, run_attrs: { state: "running", started_at: 2.minutes.ago })
      visible_via_ownership = agent_activity_job_with_run(repository: owned_elsewhere, user: team_member, owner_user: team_member, run_attrs: { state: "running", started_at: 1.minute.ago })
      not_visible = agent_activity_job_with_run(repository: owned_elsewhere, user: owned_elsewhere.user, run_attrs: { state: "running", started_at: 30.seconds.ago })

      predicted_job_ids = Job.accessible_to(team_member).or(Job.effectively_owned_by(team_member)).pluck(:id)

      result = sessions_for(scope: :mine, user: team_member)

      expect(predicted_job_ids).to include(visible_via_team.id, visible_via_upstream.id, visible_via_ownership.id)
      expect(predicted_job_ids).not_to include(not_visible.id)
      expect(row_job_ids(result)).to match_array(predicted_job_ids & [ visible_via_team.id, visible_via_upstream.id, visible_via_ownership.id, not_visible.id ])
    end
  end

  describe "scope: :admin" do
    it "includes sessions across every repository" do
      job = agent_activity_job_with_run(repository: other_repository, user: other_repository.user, run_attrs: { state: "running", started_at: 1.minute.ago })

      result = sessions_for(scope: :admin, user: Factories.user(admin: true))

      expect(row_job_ids(result)).to include(job.id)
    end

    it "still self-scopes chat-backed sessions to the requesting admin" do
      admin = Factories.user(admin: true)
      admin_chat = ChatSession.create!(user: admin, repository: Factories.repository(user: admin), mode: "coding")
      other_chat = ChatSession.create!(user: operator, repository: my_repository, mode: "coding")
      admin_agent = record_chat_process(admin_chat, started_at: 2.minutes.ago, finished_at: nil, outcome: nil)
      record_chat_process(other_chat, started_at: 1.minute.ago, finished_at: nil, outcome: nil)

      result = sessions_for(scope: :admin, user: admin)

      expect(result[:rows]).to contain_exactly(admin_agent)
    end
  end

  describe "chat-backed agents" do
    it "collapses multiple turns into one Agent Activity row" do
      chat = ChatSession.create!(user: operator, repository: my_repository, mode: "coding")
      agent = record_chat_process(chat, started_at: 3.minutes.ago, finished_at: 2.minutes.ago, outcome: "succeeded")
      record_chat_process(chat, started_at: 1.minute.ago, finished_at: nil, outcome: nil)

      result = sessions_for(scope: :mine, user: operator)

      expect(result[:rows]).to contain_exactly(agent)
      expect(result[:running_count]).to eq(1)
    end

    it "treats Failed as the latest spawned process outcome only" do
      latest_success_chat = ChatSession.create!(user: operator, repository: my_repository, mode: "coding")
      latest_failed_chat = ChatSession.create!(user: operator, repository: my_repository, mode: "coding")
      record_chat_process(latest_success_chat, started_at: 4.minutes.ago, finished_at: 3.minutes.ago, outcome: "failed")
      record_chat_process(latest_success_chat, started_at: 2.minutes.ago, finished_at: 1.minute.ago, outcome: "succeeded")
      failed_agent = record_chat_process(latest_failed_chat, started_at: 1.minute.ago, finished_at: Time.current, outcome: "failed")
      filter = AgentActivity::Filter.from_tree({ "and" => [ { "field" => "status", "op" => "is", "value" => "failed" } ] }, user: operator)

      result = described_class.call(scope: :mine, user: operator, filter: filter)

      expect(result[:rows]).to contain_exactly(failed_agent)
    end
  end

  describe "design-doc-backed agents" do
    it "includes visible design-doc agent runs with design-doc context" do
      run = design_doc_agent_run(requested_by_user: operator, title: "Merge train design")
      agent = record_design_doc_process(run)

      result = sessions_for(scope: :mine, user: operator)

      expect(result[:rows]).to contain_exactly(agent)
      payload = AgentActivity::SessionSerializer.call(agent)
      expect(payload[:role_label]).to eq("Design Doc")
      expect(payload[:outcome_summary]).to include("DOC-#{run.design_doc_id}", "Merge train design")
    end
  end

  describe "filters" do
    it "filters repository_id across workflow, chat, and design-doc contexts" do
      workflow_job = agent_activity_job_with_run(repository: my_repository, user: operator, run_attrs: { state: "succeeded", started_at: 3.minutes.ago })
      chat = ChatSession.create!(user: operator, repository: my_repository, mode: "coding")
      chat_agent = record_chat_process(chat, started_at: 2.minutes.ago, finished_at: 1.minute.ago, outcome: "succeeded")
      design_run = design_doc_agent_run(requested_by_user: operator, repository: my_repository)
      design_agent = record_design_doc_process(design_run)
      agent_activity_job_with_run(repository: other_repository, user: other_repository.user, run_attrs: { state: "succeeded", started_at: 4.minutes.ago })
      filter = AgentActivity::Filter.from_tree({ "and" => [ { "field" => "repository_id", "op" => "is", "value" => my_repository.id } ] }, user: operator)

      result = described_class.call(scope: :mine, user: operator, filter: filter)

      expect(result[:rows]).to match_array([ Agent.find_by!(resumable: workflow_job.runs.last), chat_agent, design_agent ])
    end

    it "filters role values for chat modes and design-doc agents" do
      coding_chat = ChatSession.create!(user: operator, repository: my_repository, mode: "coding")
      coding_agent = record_chat_process(coding_chat, started_at: 3.minutes.ago, finished_at: 2.minutes.ago, outcome: "succeeded")
      planning_chat = ChatSession.create!(user: operator, repository: my_repository, mode: "planning")
      record_chat_process(planning_chat, started_at: 2.minutes.ago, finished_at: 1.minute.ago, outcome: "succeeded")
      design_agent = record_design_doc_process(design_doc_agent_run(requested_by_user: operator, repository: my_repository))
      filter = AgentActivity::Filter.from_tree({ "and" => [ { "field" => "step_kind", "op" => "is_one_of", "value" => [ "coding", "design_doc" ] } ] }, user: operator)

      result = described_class.call(scope: :mine, user: operator, filter: filter)

      expect(result[:rows]).to match_array([ coding_agent, design_agent ])
    end
  end

  describe "preloading" do
    it "loads process and context associations needed by the serializer" do
      workflow_job = agent_activity_job_with_run(repository: my_repository, user: operator, run_attrs: { state: "succeeded", started_at: 4.minutes.ago })
      workflow_agent_record = Agent.find_by!(resumable: workflow_job.runs.last)
      SpawnedProcess.create!(
        agent: workflow_agent_record,
        run: workflow_job.runs.last,
        kind: "grader",
        command: "bin/grade",
        hostname: "spec-host",
        started_at: 3.minutes.ago,
        finished_at: 2.minutes.ago,
        outcome: "succeeded"
      )
      chat = ChatSession.create!(user: operator, repository: my_repository, mode: "coding")
      chat_agent = record_chat_process(chat, started_at: 3.minutes.ago, finished_at: 2.minutes.ago, outcome: "succeeded")
      design_agent = record_design_doc_process(design_doc_agent_run(requested_by_user: operator, repository: my_repository))

      result = sessions_for(scope: :mine, user: operator)

      workflow_agent = result[:rows].find { |agent| agent.resumable == workflow_job.runs.last }
      expect(workflow_agent.association(:spawned_processes)).to be_loaded
      expect(workflow_agent.spawned_processes.map(&:kind)).to eq([ "agent" ])
      expect(workflow_agent.spawned_processes.first.attributes.keys).to contain_exactly(
        "id", "agent_id", "kind", "started_at", "finished_at", "outcome"
      )
      expect(workflow_agent.resumable.association(:job)).to be_loaded
      expect(workflow_agent.resumable.association(:step)).to be_loaded
      expect(workflow_agent.resumable.step.association(:workflow)).to be_loaded
      expect(chat_agent.reload.association(:spawned_processes)).not_to be_loaded
      loaded_chat_agent = result[:rows].find { |agent| agent.id == chat_agent.id }
      expect(loaded_chat_agent.association(:spawned_processes)).to be_loaded
      expect(loaded_chat_agent.resumable.association(:repository_attachments)).to be_loaded
      loaded_design_agent = result[:rows].find { |agent| agent.id == design_agent.id }
      expect(loaded_design_agent.association(:spawned_processes)).to be_loaded
      expect(loaded_design_agent.resumable.association(:design_doc)).to be_loaded
      expect(loaded_design_agent.resumable.design_doc.association(:repositories)).to be_loaded
    end
  end

  describe "running_count" do
    it "counts running sessions within scope regardless of pagination/filter" do
      agent_activity_job_with_run(repository: my_repository, user: operator, run_attrs: { state: "running", started_at: 1.minute.ago })
      agent_activity_job_with_run(repository: my_repository, user: operator, run_attrs: { state: "succeeded", started_at: 10.minutes.ago, finished_at: 5.minutes.ago })

      result = sessions_for(scope: :mine, user: operator)

      expect(result[:running_count]).to eq(1)
      expect(result[:total]).to eq(2)
    end

    it "delegates to the shared Filters::BaseFilter cap so running_count stops growing past the configured cap" do
      stub_const("SmartFolder::COUNT_CAP", 1)
      agent_activity_job_with_run(repository: my_repository, user: operator, issue_number: 1, run_attrs: { state: "running", started_at: 1.minute.ago })
      agent_activity_job_with_run(repository: my_repository, user: operator, issue_number: 2, run_attrs: { state: "running", started_at: 2.minutes.ago })

      result = sessions_for(scope: :mine, user: operator)

      expect(result[:running_count]).to eq(1)
    end
  end

  describe ".count_for_smart_folder" do
    it "keeps the single-status Running folder's exact_status_count uncapped even when the shared cap is small" do
      stub_const("SmartFolder::COUNT_CAP", 1)
      SmartFolder.ensure_builtins_for_subject!(AgentActivity::SmartFolders::SUBJECT)
      agent_activity_job_with_run(repository: my_repository, user: operator, issue_number: 1, run_attrs: { state: "running", started_at: 1.minute.ago })
      agent_activity_job_with_run(repository: my_repository, user: operator, issue_number: 2, run_attrs: { state: "running", started_at: 2.minutes.ago })
      folder = SmartFolder.builtins(AgentActivity::SmartFolders::SUBJECT).find_by!(name: "Running")
      base_scope = described_class.visible_relation(scope: :mine, user: operator)

      result = described_class.count_for_smart_folder(base_scope, folder)

      expect(result).to eq(2)
    end

    it "caps the All folder's count at the shared limit and flags it as capped" do
      stub_const("SmartFolder::COUNT_CAP", 1)
      SmartFolder.ensure_builtins_for_subject!(AgentActivity::SmartFolders::SUBJECT)
      agent_activity_job_with_run(repository: my_repository, user: operator, issue_number: 1, run_attrs: { state: "running", started_at: 1.minute.ago })
      agent_activity_job_with_run(repository: my_repository, user: operator, issue_number: 2, run_attrs: { state: "succeeded", started_at: 10.minutes.ago, finished_at: 5.minutes.ago })
      folder = SmartFolder.builtins(AgentActivity::SmartFolders::SUBJECT).find_by!(name: "All")
      base_scope = described_class.visible_relation(scope: :mine, user: operator)

      result = described_class.count_for_smart_folder(base_scope, folder)

      expect(result).to eq(count: 1, count_capped: true)
    end

    it "does not flag the All folder's count as capped when it is below the shared limit" do
      SmartFolder.ensure_builtins_for_subject!(AgentActivity::SmartFolders::SUBJECT)
      agent_activity_job_with_run(repository: my_repository, user: operator, issue_number: 1, run_attrs: { state: "running", started_at: 1.minute.ago })
      folder = SmartFolder.builtins(AgentActivity::SmartFolders::SUBJECT).find_by!(name: "All")
      base_scope = described_class.visible_relation(scope: :mine, user: operator)

      result = described_class.count_for_smart_folder(base_scope, folder)

      expect(result).to eq(count: 1, count_capped: false)
    end

    it "counts the Failed folder by each agent's latest agent process, breaking a start-time tie by id" do
      SmartFolder.ensure_builtins_for_subject!(AgentActivity::SmartFolders::SUBJECT)
      chats = Array.new(4) { ChatSession.create!(user: operator, repository: my_repository, mode: "coding") }
      record_chat_process(chats[0], started_at: 4.minutes.ago, finished_at: 3.minutes.ago, outcome: "succeeded")
      failed_last = record_chat_process(chats[0], started_at: 2.minutes.ago, finished_at: 1.minute.ago, outcome: "failed")
      record_chat_process(chats[1], started_at: 4.minutes.ago, finished_at: 3.minutes.ago, outcome: "failed")
      recovered = record_chat_process(chats[1], started_at: 2.minutes.ago, finished_at: 1.minute.ago, outcome: "succeeded")
      record_chat_process(chats[2], started_at: 4.minutes.ago, finished_at: 3.minutes.ago, outcome: "failed")
      record_chat_process(chats[2], started_at: 1.minute.ago, finished_at: nil, outcome: nil)
      tied_at = 2.minutes.ago
      record_chat_process(chats[3], started_at: tied_at, finished_at: 1.minute.ago, outcome: "succeeded")
      failed_on_tie = record_chat_process(chats[3], started_at: tied_at, finished_at: 1.minute.ago, outcome: "failed")
      folder = SmartFolder.builtins(AgentActivity::SmartFolders::SUBJECT).find_by!(name: "Failed")
      base_scope = described_class.visible_relation(scope: :mine, user: operator)
      status = ->(value) { AgentActivity::Filter.from_tree({ "and" => [ { "field" => "status", "op" => "is", "value" => value } ] }, user: operator) }

      failed_rows = described_class.call(scope: :mine, user: operator, filter: status.call("failed"))[:rows]
      succeeded_rows = described_class.call(scope: :mine, user: operator, filter: status.call("succeeded"))[:rows]

      expect(failed_rows).to contain_exactly(failed_last, failed_on_tie)
      expect(succeeded_rows).to contain_exactly(recovered)
      expect(described_class.count_for_smart_folder(base_scope, folder)).to eq(failed_rows.size)
    end
  end

  describe "pagination" do
    it "defaults to 20 rows per page" do
      21.times { |n| agent_activity_job_with_run(repository: my_repository, user: operator, issue_number: n + 1, run_attrs: { state: "running", started_at: (n + 1).minutes.ago }) }

      result = sessions_for(scope: :mine, user: operator)

      expect(result[:rows].size).to eq(20)
      expect(result[:total]).to eq(21)
      expect(result[:per]).to eq(20)
    end

    it "limits and pages rows while total reflects the full filtered count" do
      3.times { |n| agent_activity_job_with_run(repository: my_repository, user: operator, issue_number: n + 1, run_attrs: { state: "running", started_at: (n + 1).minutes.ago }) }

      result = sessions_for(scope: :mine, user: operator, page: 1, per: 2)

      expect(result[:rows].size).to eq(2)
      expect(result[:total]).to eq(3)
      expect(result[:page]).to eq(1)
      expect(result[:per]).to eq(2)
    end

    it "uses a page-probe total for unfiltered feeds instead of counting every matching run" do
      22.times { |n| agent_activity_job_with_run(repository: my_repository, user: operator, issue_number: n + 1, run_attrs: { state: "running", started_at: (n + 1).minutes.ago }) }

      queries = capture_sql do
        result = sessions_for(scope: :mine, user: operator)

        expect(result[:rows].size).to eq(20)
        expect(result[:total]).to eq(21)
      end

      expect(queries.grep(/COUNT/i)).to be_empty
    end
  end

  describe "ordering" do
    it "orders most-recently-started first" do
      older = agent_activity_job_with_run(repository: my_repository, user: operator, run_attrs: { state: "succeeded", started_at: 20.minutes.ago, finished_at: 15.minutes.ago })
      newer = agent_activity_job_with_run(repository: my_repository, user: operator, run_attrs: { state: "running", started_at: 1.minute.ago })

      result = sessions_for(scope: :mine, user: operator)

      expect(row_job_ids(result)).to eq([ newer.id, older.id ])
    end
  end

  describe "visibility query shape" do
    # Regression guard for the query-shape half of this fix: visibility must
    # be resolved as a single `job_id IN (SELECT ...)` filter sourced from
    # Job.accessible_to/effectively_owned_by, not an ad-hoc `.or` spanning the
    # already-joined Run/Step/Job relation. The old shape forced the OR (and
    # its per-branch subqueries) to be evaluated against the joined relation
    # directly instead of once over `jobs` alone, which is what actually made
    # the query hard to plan.
    it "filters through one job_id subquery instead of an OR across the joined relation" do
      relation = described_class.visible_relation(scope: :mine, user: operator)

      sql = relation.to_sql
      outer_clause = sql.split("(SELECT", 2).first

      expect(sql).to match(/"?agents"?\."?resumable_type"?\s*=\s*'Run'/i)
      expect(sql).to match(/"?runs"?\."?job_id"?\s+IN\s+\(SELECT/i)
      expect(outer_clause).not_to match(/repository_id/i)
      expect(outer_clause).not_to match(/\bOR\b/i)
    end
  end

  describe "recency sort query plan" do
    it "uses the agent-process recency index for status SmartFolders" do
      3.times do |n|
        Factories.job_with_run(
          repository: my_repository,
          user: operator,
          issue_number: n + 1,
          run_attrs: { state: "running", started_at: (n + 1).minutes.ago }
        )
      end

      filter = AgentActivity::Filter.from_tree({ "and" => [ { "field" => "status", "op" => "is", "value" => "running" } ] }, user: operator)
      relation = filter
        .apply(described_class.visible_relation(scope: :mine, user: operator))
        .order(Arel.sql("#{described_class.latest_process_started_sql} DESC"), id: :desc)
        .limit(AgentActivity::SessionsQuery::DEFAULT_PER)

      sql = relation.to_sql
      expect(sql).to include("spawned_processes.finished_at IS NULL")
      expect(sql).not_to match(/agents\."?state"?/i)

      details = explain_details(relation)

      expect(details).to include(match(/idx_spawned_processes_agent_activity_recency/))
    end

    # SQLite still reports a temp sort for the polymorphic Agent-backed relation
    # because workflow, chat, and design-doc visibility are merged through OR
    # branches. Keep this spec focused on the status-filtered process lookup
    # that SQLite can cleanly verify.
  end

  describe "latest-outcome status query plan" do
    # Regression: the Failed folder count read each visible agent's latest
    # process row to learn its outcome. Those rows lie scattered across the
    # process table, and on a cold cache the count took over ten seconds.
    # A latest-outcome status reads agent processes from indexes alone.
    it "reads the agent processes of a Failed filter from indexes alone" do
      chat = ChatSession.create!(user: operator, repository: my_repository, mode: "coding")
      record_chat_process(chat, started_at: 1.minute.ago, finished_at: Time.current, outcome: "failed")
      filter = AgentActivity::Filter.from_tree({ "and" => [ { "field" => "status", "op" => "is", "value" => "failed" } ] }, user: operator)
      relation = filter.apply(described_class.visible_relation(scope: :mine, user: operator))

      process_tables = relation.to_sql
        .scan(/FROM\s+"?spawned_processes"?(?:\s+(?!WHERE\b)(\w+))?/i)
        .map { |(table_alias)| table_alias || "spawned_processes" }
        .uniq
      process_reads = explain_details(relation).grep(/\A(?:SCAN|SEARCH) (?:#{process_tables.join("|")})\b/)

      expect(process_reads).not_to be_empty
      expect(process_reads).to all(include("COVERING INDEX"))
    end
  end
end
