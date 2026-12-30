require "rails_helper"

RSpec.describe Mcp::Tools::ReadJobTool do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ described_class ],
      server_context: { chat_session: chat_session }
    )
  end

  it "returns state transition history without querying each transition user separately" do
    job = Factories.job(repository: repository)
    transition_users = Array.new(10) { Factories.user }
    transition_users.each_with_index do |transition_user, index|
      StateTransition.create!(
        subject: job, from_state: "queued", to_state: "running", event_name: "start",
        source: "operator", user: transition_user, metadata: { "sequence" => index }
      )
    end

    response = nil
    queries = capture_sql { response = call_tool(job_id: job.id) }
    payload = response_payload(response)

    expect(payload.dig(:job, :state_transitions).size).to be >= 10
    user_queries = queries.grep(/SELECT [`"]?users[`"]?\.\* FROM [`"]?users[`"]? WHERE/i)
    expect(user_queries.size).to be <= 2
  end

  def call_tool(arguments)
    raw = server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "read_job", arguments: arguments } }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def response_payload(response)
    JSON.parse(response.fetch(:result).fetch(:content).first.fetch(:text), symbolize_names: true)
  end

  def capture_sql
    queries = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      next if payload[:cached] || payload[:name] == "SCHEMA"

      queries << payload[:sql]
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    queries
  end

  it "returns metadata, latest workflow summary, and transcript head/tail" do
    job = Factories.job(repository: repository, issue_number: 123, issue_title: "Fix the aqueduct", branch_name: "syrus/issue-123", pr_number: 9)
    upstream = Factories.job_record(user: user, repository: repository, issue_title: "Survey the aqueduct", state: "closed")
    JobDependency.create!(job: job, depends_on_job: upstream, source: "manual")
    JobDependency.create!(
      job: job,
      unresolved_owner: repository.owner,
      unresolved_repo: repository.name,
      unresolved_number: 456,
      source: "parsed"
    )
    workflow = job.latest_workflow
    workflow.set_artifact!("summary", "Raised the aqueduct by one cubit.")
    run = workflow.first_step.latest_run
    run.job_logs.create!(sequence: 0, kind: "stdout", chunk: "head-" + ("a" * 9.kilobytes))
    run.job_logs.create!(sequence: 1, kind: "stdout", chunk: "tail")

    response = call_tool(job_id: job.id)
    payload = response_payload(response)

    expect(response[:result][:isError]).to be_falsey
    expect(payload[:job]).to include(id: job.id, repository_slug: repository.slug, issue_number: 123, pr_number: 9, branch_name: "syrus/issue-123", agent_provider: "claude")
    expect(payload[:job]).to include(commits_behind_base: nil)
    expect(payload[:job][:dependencies]).to contain_exactly(
      include(id: upstream.id, issue_title: "Survey the aqueduct", work_status: include(outcome: "neutral")),
      include(pending: true, unresolved_ref: "#{repository.owner}/#{repository.name}#456", source: "parsed")
    )
    expect(payload[:workflow_count]).to eq(1)
    expect(payload[:workflows_index]).to contain_exactly(a_hash_including(id: workflow.id, trigger_kind: "initial", summary: "Raised the aqueduct by one cubit.", run_count: 1))
    expect(payload[:latest_workflow]).to include(id: workflow.id, trigger_kind: "initial", summary: "Raised the aqueduct by one cubit.")
    expect(payload[:transcript]).to include(
      total_chunks: 2,
      sampled_chunks: 2,
      read_run_transcript_hint: "Use read_run_transcript(run_id, page, per) for full paginated logs."
    )
    expect(payload[:transcript][:head]).to start_with("head-")
    expect(payload[:transcript][:tail]).to include("tail")
  end

  it "returns unapplied durable chat feedback" do
    job = Factories.job_record(repository: repository, state: "failed")
    feedback = job.job_chat_feedbacks.create!(feedback: "Keep this change on recovery.", status: "pending", chat_session: chat_session)

    payload = response_payload(call_tool(job_id: job.id))

    expect(payload.dig(:job, :pending_chat_feedback)).to contain_exactly(
      include(id: feedback.id, feedback: "Keep this change on recovery.", workflow_id: nil)
    )
  end

  it "returns the bounded recovery decision and intervention provenance" do
    job = Factories.job_record(user:, repository:, state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed")
    step = workflow.steps.create!(kind: "implement", position: 0, state: "failed")
    run = step.runs.create!(job:, trigger_kind: "initial", state: "failed")
    job.recovery_interventions.create!(
      source_workflow: workflow, source_step: step, source_run: run,
      actor_type: "agent", actor_display: "Repair agent", origin: "mcp_retry_job",
      action: "repair", recovery_kind: "measured_failure", recovery_mode: "failed_step",
      guidance: "Fix the persistent assertion.", failure_evidence: {}, performed_at: Time.current
    )

    recovery = response_payload(call_tool(job_id: job.id)).fetch(:recovery)

    expect(recovery[:decision]).to include(
      outcome: "operator_needed", recommended_action: "operator_only", headline: be_present
    )
    expect(recovery.dig(:decision, :references)).to include(job: "JOB-#{job.id}", source_workflow: "WF-#{workflow.id}")
    expect(recovery.dig(:interventions, :items, 0)).to include(
      recovery_kind: "measured_failure", origin: "mcp_retry_job",
      requested_actor: include(type: "agent", display: "Repair agent")
    )
  end

  it "presents an agent-blocked Job with its cannot-proceed reason" do
    job = Factories.job_record(user: user, repository: repository, state: "running")
    workflow = Workflow.create!(
      job: job,
      trigger_kind: "initial",
      state: "blocked",
      artifacts: { "cannot_proceed" => { "reason" => "required binary is missing" } }
    )
    job.set_needs_attention!(reason: "agent_cannot_proceed")

    payload = response_payload(call_tool(job_id: job.id))

    expect(payload[:job]).to include(
      state: "blocked",
      underlying_state: "running",
      state_label: "blocked: agent cannot proceed",
      needs_attention_reason: "agent_cannot_proceed",
      cannot_proceed_reason: "required binary is missing"
    )
    expect(payload[:latest_workflow]).to include(id: workflow.id, state: "blocked")
  end

  it "does not preload every job log row through the workflow graph" do
    job = Factories.job(repository: repository)
    run = job.initial_run
    50.times { |index| run.job_logs.create!(sequence: index, kind: "stdout", chunk: "chunk-#{index}") }

    queries = capture_sql { call_tool(job_id: job.id) }

    expect(queries.grep(/SELECT [`"]?job_logs[`"]?\\.\\* FROM [`"]?job_logs[`"]? WHERE [`"]?job_logs[`"]?\\.[`"]?run_id[`"]? IN/i)).to be_empty
  end

  it "includes commits_behind_base when the job has a known staleness distance" do
    job = Factories.job(repository: repository)
    job.update_column(:commits_behind_base, 7)

    response = call_tool(job_id: job.id)
    payload = response_payload(response)

    expect(response[:result][:isError]).to be_falsey
    expect(payload[:job]).to include(commits_behind_base: 7)
  end

  it "includes landed_sha and configured deployment stages for landed jobs" do
    staging = SyrusYml::DeploymentStage.new(name: "staging", label: "Staging", tag: "staging", tag_pattern: nil)
    production = SyrusYml::DeploymentStage.new(name: "production", label: "Production", tag: "production", tag_pattern: nil)
    allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(
      RepoDeploymentStagesReader::Result.new(stages: [ staging, production ], source: ".syrus.yml", note: nil)
    )
    job = Factories.job(repository: repository, landed_sha: "merge-sha", state: "closed")
    reached_at = Time.zone.parse("2026-07-30T12:00:00Z")
    job.deployment_stage_statuses.create!(stage_name: "staging", reached_at: reached_at, tag_sha: "tag-sha")

    response = call_tool(job_id: job.id)
    payload = response_payload(response)

    expect(response[:result][:isError]).to be_falsey
    expect(payload[:job]).to include(landed_sha: "merge-sha")
    expect(payload[:job][:deployment_stages]).to eq([
      { name: "staging", label: "Staging", scope: "repository", reached: true, reached_at: reached_at.iso8601, tag_sha: "tag-sha" },
      { name: "production", label: "Production", scope: "repository", reached: false, reached_at: nil, tag_sha: nil }
    ])
  end

  it "omits deployment stages for jobs that have not landed" do
    expect(RepoDeploymentStagesReader).not_to receive(:for_repository)
    job = Factories.job(repository: repository, landed_sha: nil)

    response = call_tool(job_id: job.id)
    payload = response_payload(response)

    expect(response[:result][:isError]).to be_falsey
    expect(payload[:job]).to include(landed_sha: nil)
    expect(payload[:job]).not_to have_key(:deployment_stages)
  end

  it "omits deployment stages when the repository has none configured" do
    allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(
      RepoDeploymentStagesReader::Result.new(stages: [], source: "none", note: "no deployment_stages configured")
    )
    job = Factories.job(repository: repository, landed_sha: "merge-sha", state: "closed")

    response = call_tool(job_id: job.id)
    payload = response_payload(response)

    expect(response[:result][:isError]).to be_falsey
    expect(payload[:job]).to include(landed_sha: "merge-sha")
    expect(payload[:job]).not_to have_key(:deployment_stages)
  end

  it "includes approval evidence, invalidation evidence, and landing blocker override grant when present" do
    admin = Factories.user(admin: true)
    job = Factories.job(
      repository: repository,
      approval_evidence: { "rule" => "if_graders_pass", "source" => "ScheduledTasks::Task#7", "grader_step_id" => 99 },
      invalidation_evidence: [ "https://github.com/acme/widgets/pull/12" ],
      landing_blocker_override_key: "landing_paused",
      landing_blocker_override_reason: "Verified queue pause was stale.",
      landing_blocker_override_requested_at: Time.zone.parse("2026-08-10T09:00:00Z"),
      landing_blocker_override_requested_by_user: admin
    )

    response = call_tool(job_id: job.id)
    payload = response_payload(response)

    expect(response[:result][:isError]).to be_falsey
    expect(payload[:job]).to include(
      approval_evidence: { rule: "if_graders_pass", source: "ScheduledTasks::Task#7", grader_step_id: 99 },
      invalidation_evidence: [ "https://github.com/acme/widgets/pull/12" ],
      landing_blocker_override_requested_at: "2026-08-10T09:00:00Z",
      landing_blocker_override_requested_by: { id: admin.id, display_name: admin.display_name, email_address: admin.email_address }
    )
  end

  it "omits approval evidence, invalidation evidence, and landing blocker override grant when absent" do
    job = Factories.job(repository: repository)

    response = call_tool(job_id: job.id)
    payload = response_payload(response)

    expect(response[:result][:isError]).to be_falsey
    expect(payload[:job]).not_to have_key(:approval_evidence)
    expect(payload[:job]).not_to have_key(:invalidation_evidence)
    expect(payload[:job]).not_to have_key(:landing_blocker_override_requested_at)
    expect(payload[:job]).not_to have_key(:landing_blocker_override_requested_by)
  end

  it "reads jobs outside the chat repository when they belong to the chat user" do
    other = Factories.job(repository: Factories.repository(user: user))

    response = call_tool(job_id: other.id)
    payload = response_payload(response)

    expect(response[:result][:isError]).to be_falsey
    expect(payload[:job]).to include(id: other.id)
  end

  it "allows an admin to read another user's job" do
    admin = Factories.user(admin: true)
    other_job = Factories.job(repository: Factories.repository(user: Factories.user))
    admin_session = ChatSession.create!(user: admin)
    admin_server = MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ described_class ],
      server_context: { chat_session: admin_session }
    )

    raw = admin_server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "read_job", arguments: { job_id: other_job.id } } }.to_json)
    response = JSON.parse(raw, symbolize_names: true)

    expect(response[:result][:isError]).to be_falsey
    expect(response_payload(response)[:job]).to include(id: other_job.id)
  end

  it "includes epic dependencies in the dependency list" do
    job = Factories.job(repository: repository)
    upstream_epic = Factories.epic(repository: repository, user: user, title: "Aqueduct surveying")
    JobDependency.create!(job: job, depends_on_epic: upstream_epic, source: "manual")

    response = call_tool(job_id: job.id)
    payload = response_payload(response)

    expect(response[:result][:isError]).to be_falsey
    expect(payload[:job][:dependencies]).to contain_exactly(
      include(epic_id: upstream_epic.id, title: "Aqueduct surveying", state: "backlog")
    )
    expect(payload[:job][:dependencies].first).to include(:display_number)
  end

  it "includes scheduled_task_id for cron jobs" do
    task = ScheduledTasks::Task.create!(repository: repository,
      user: user,
      kind: "cron",
      name: "Nightly task",
      prompt: "Review the repo.",
      cron_expression: "0 3 * * *",
      pr_pileup_policy: "skip"
    )
    job = Factories.job(repository: repository, kind: "cron", issue_number: nil, scheduled_task_id: task.id)

    response = call_tool(job_id: job.id)
    payload = response_payload(response)

    expect(response[:result][:isError]).to be_falsey
    expect(payload[:job]).to include(scheduled_task_id: task.id)
  end

  it "returns all workflows in newest-first index order" do
    job = Factories.job(repository: repository)
    older = job.latest_workflow
    older.update!(created_at: 2.hours.ago)
    newer = Workflow.create!(job: job, trigger_kind: "pr_comment", created_at: 1.hour.ago)
    step = newer.steps.create!(kind: "respond", position: 0)
    step.runs.create!(job: job, trigger_kind: "pr_comment", state: "succeeded", agent_summary: "Addressed feedback.")

    response = call_tool(job_id: job.id)
    payload = response_payload(response)

    expect(payload[:workflow_count]).to eq(2)
    expect(payload[:workflows_index].map { |workflow| workflow[:id] }).to eq([ newer.id, older.id ])
    expect(payload[:workflows_index].first).to include(summary: "Addressed feedback.", started_at: nil)
  end

  it "keeps a 200-run workflow index bounded and avoids whole-row association sorts" do
    job = build_large_inspection_job(user: user, repository: repository)
    workflow = job.latest_workflow
    expected_step_count = workflow.steps.count
    expected_run_count = Run.joins(:step).where(steps: { workflow_id: workflow.id }).count
    # Warm process-level caches (settings, schema, plugin lookups) first, so the
    # budget counts what the inspection itself queries rather than whichever
    # cache an earlier example happened to leave cold.
    call_tool(job_id: job.id)

    queries = capture_sql do
      expect(wide_row_sort_statements { @large_response = call_tool(job_id: job.id) }).to be_empty
    end
    payload = response_payload(@large_response)

    expect(payload[:workflows_index].first).to include(step_count: expected_step_count, run_count: expected_run_count)
    expect(queries.size).to be < 40
  end

  it "returns the underlying database error when Job inspection SQL fails" do
    job = Factories.job(repository: repository)
    allow(described_class).to receive(:workflow_index_for).and_raise(
      ActiveRecord::StatementInvalid, "Out of sort memory, consider increasing server sort buffer size"
    )

    response = call_tool(job_id: job.id)

    expect(response.dig(:result, :isError)).to be(true)
    expect(response_payload(response)).to eq(
      error: {
        code: "database_error", message: "Job inspection could not query the database.", retryable: true,
        diagnostics: {
          exception: "ActiveRecord::StatementInvalid",
          database_message: "Out of sort memory, consider increasing server sort buffer size"
        }
      }
    )
  end
end
