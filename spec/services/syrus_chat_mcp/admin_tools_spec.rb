require "rails_helper"

RSpec.describe "Mcp::Tools admin tools" do
  before(:all) { ensure_solid_queue_test_tables! }
  after(:all) { drop_solid_queue_test_tables! }
  before { clear_solid_queue_test_tables! }
  before { Admin::StuckItemsCache.clear! }

  let(:admin) { Factories.user(admin: true, email_address: "admin@example.com") }
  let(:user) { Factories.user(email_address: "user@example.com") }
  let(:repository) { Factories.repository(user: admin) }
  let(:admin_session) { ChatSession.create!(user: admin, repository: repository) }
  let(:user_session) { ChatSession.create!(user: user, repository: Factories.repository(user: user)) }

  before { admin }

  ADMIN_TOOLS = {
    "admin_overview" => {},
    "admin_stuck_jobs" => {},
    "admin_queue_detail" => { tab: "pending" },
    "admin_list_processes" => {},
    "admin_list_runs" => {},
    "admin_list_users" => {},
    "admin_version" => {},
    "read_worker_health" => {},
    "admin_mcp_tool_usage" => {},
    "admin_kill_process" => { process_id: 1 },
    "admin_reap_stale_runs" => {},
    "admin_pause_polling" => {},
    "admin_unpause_polling" => {},
    "admin_pause_runs" => {},
    "admin_unpause_runs" => {},
    "admin_clear_github_cache" => {},
    "admin_pause_user_scheduling" => { user_id: 1 },
    "admin_unpause_user_scheduling" => { user_id: 1 },
    "admin_retry_step" => { workflow_id: 1, step_slug: "implement", reason: "Retry the failed implement step." },
    "admin_cleanup_workspace" => { workflow_id: 1, reason: "Free an abandoned workspace." },
    "admin_refresh_installations" => {},
    "admin_github_app_installation_diagnostic" => {},
    "force_fail_job" => { job_id: 1, reason: "Mark a stuck running job failed." },
    "reconcile_job_state" => { job_id: 1, mode: "auto", reason: "Repair state drift." },
    "force_state_transition" => { job_id: 1, event: "force_fail", reason: "Repair state drift." },
    "cancel_stale_work" => { job_id: 1, reason: "Cancel stale work." },
    "reenqueue_work" => { job_id: 1, reason: "Re-enqueue queued work." },
    "force_rebase" => { job_id: 1, reason: "Bypass the landing queue proximity guard." },
    "detach_job" => { job_id: 1, destination_base: "main", reason: "Repair accidental stack parent." },
    "restack_epic" => { epic_id: 1, reason: "Repair stale stack topology." },
    "force_landing_recheck" => { job_id: 1, reason: "Refresh stale landing metadata." },
    "manual_agentic_run" => { job_id: 1, base: "current_pr_branch", instructions: "Inspect one failing check.", reason: "Run focused manual repair." },
    "refresh_pr_checks" => { job_id: 1 },
    "rerun_ci_repair" => { job_id: 1, reason: "Rerun stale CI repair." },
    "mark_ci_repair_noop" => { job_id: 1, workflow_id: 1, reason: "No branch or check progress." },
    "override_landing_blocker_once" => { job_id: 1, blocker_key: "active_workflow", reason: "Verified blocker is stale." },
    "wake_landing_queue" => { reason: "Repair completed." },
    "inspect_provider_circuit" => { provider: "codex" },
    "repair_provider_circuit_evidence" => { evidence_type: "run_failure_classification", evidence_id: 1, repair_status: "false_positive", reason: "Bad evidence." },
    "clear_provider_circuit" => { provider: "codex", user_id: 1, positive_evidence: "Newer Codex run succeeded.", reason: "Circuit is stale." },
    "wake_provider_admission" => { provider: "codex", reason: "Evidence repaired." }
  }.freeze

  def server_for(chat_session)
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: Mcp::Sidecar::CHAT_ADMIN_TOOLS,
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool(chat_session, name, arguments = {})
    grant_full_chat_access(chat_session.user)
    raw = server_for(chat_session).handle_json(
      { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name, arguments: arguments } }.to_json
    )
    JSON.parse(raw, symbolize_names: true)
  end

  def payload_for(response)
    JSON.parse(response.fetch(:result).fetch(:content).first.fetch(:text), symbolize_names: true)
  end

  def error_text(response)
    response.fetch(:result).fetch(:content).first.fetch(:text)
  end

  def landing_recheck_state(*jobs)
    fields = %w[
      pr_checks_state
      pr_checks_sha
      github_mergeable
      github_mergeable_state
      mergeability_head_sha
      mergeability_base_sha
      mergeability_base_ref
      commits_behind_base
      landing_queue_blocked_reason
      landing_queue_position
      landing_queue_entry_position
      landing_queue_waiting_job_ids
      landing_queue_blocker_job_ids
      landing_queue_dependency_edges
    ]

    jobs.index_with do |job|
      reloaded = job.reload
      fields.index_with { |field| reloaded.public_send(field) }
    end
  end

  def seed_landing_recheck_state(job, suffix:)
    job.update_columns(
      pr_checks_state: "pending",
      pr_checks_sha: "checks-#{suffix}",
      github_mergeable: false,
      github_mergeable_state: "dirty",
      mergeability_head_sha: "head-#{suffix}",
      mergeability_base_sha: "base-#{suffix}",
      mergeability_base_ref: "main",
      commits_behind_base: suffix.to_i,
      landing_queue_blocked_reason: { "key" => "stale_#{suffix}", "message" => "Stale #{suffix}" },
      landing_queue_position: suffix.to_i,
      landing_queue_entry_position: suffix.to_i + 10,
      landing_queue_waiting_job_ids: [ suffix.to_i + 100 ],
      landing_queue_blocker_job_ids: [ suffix.to_i + 200 ],
      landing_queue_dependency_edges: [ { "from" => suffix.to_i, "to" => suffix.to_i + 1 } ],
      landing_queue_cached_at: 5.minutes.ago
    )
  end

  def landing_recheck_result(job)
    LandingQueueRecheck::Result.new(
      job: job,
      pr_refreshed: true,
      checks_refreshed: true,
      commits_behind_refreshed: true,
      queue_entry: nil,
      warnings: []
    )
  end

  it "returns unauthorized errors for non-admin users at runtime" do
    ADMIN_TOOLS.each do |name, arguments|
      response = call_tool(user_session, name, arguments)

      expect(response.dig(:result, :isError)).to be(true), name
      expect(error_text(response)).to eq("Unauthorized: Admin access required")
    end
  end

  it "returns MCP usage stats with chat as the default surface and no raw payload data" do
    job = Factories.job(user: admin, repository: repository)
    run = job.initial_run
    workflow_chat = ChatSession.create!(user: admin, repository: repository)
    now = Time.zone.parse("2026-09-01 12:00:00")

    travel_to(now) do
      McpToolUsageRecorder.record_chat_tool_call(
        chat_session: workflow_chat,
        tool_name: "mcp__syrus-chat-sidecar__repo_info",
        tool_use_id: "chat_recent",
        tool_input: { "secret" => "never-return-this" },
        provider: "codex",
        sidecar_mode: "persistent"
      )
      McpToolUsageRecorder.record_chat_tool_result(
        chat_session: workflow_chat,
        tool_name: "mcp__syrus-chat-sidecar__repo_info",
        tool_use_id: "chat_recent",
        content: { "token" => "never-return-this-either" },
        error: false,
        provider: "codex",
        sidecar_mode: "persistent"
      )
      McpToolUsageRecorder.record_workflow_tool_call(
        run: run,
        tool_name: "syrus-mcp-sidecar.read_live_state",
        tool_use_id: "workflow_recent",
        tool_input: {}
      )
    end

    travel_to(now + 1.second) do
      response = call_tool(admin_session, "admin_mcp_tool_usage")
      body = payload_for(response)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(body).to include(surface: "chat")
      expect(body.fetch(:totals)).to include(calls: 1, errors: 0)
      expect(body.fetch(:top_tools)).to contain_exactly(
        include(tool_name: "repo_info", server_name: "syrus-chat-sidecar", calls: 1)
      )
      expect(body.fetch(:surface_breakdown)).to contain_exactly(
        include(surface: "chat", calls: 1, errors: 0)
      )
      expect(body.fetch(:provider_breakdown)).to contain_exactly(
        include(provider: "codex", calls: 1, errors: 0)
      )
      expect(body.fetch(:server_breakdown)).to contain_exactly(
        include(server_name: "syrus-chat-sidecar", calls: 1, errors: 0)
      )
      expect(body.fetch(:sidecar_mode_breakdown)).to contain_exactly(
        include(sidecar_mode: "persistent", calls: 1, errors: 0)
      )
      expect(body.fetch(:unused_advertised_tools)).to include("admin_mcp_tool_usage")
      expect(body.fetch(:recent_calls)).to contain_exactly(
        include(tool_name: "repo_info", server_name: "syrus-chat-sidecar", chat_session_id: workflow_chat.id)
      )
      expect(body.to_json).not_to include("never-return-this")
    end
  end

  it "allows admins to query workflow usage with time, tool, server, and limit filters" do
    job = Factories.job(user: admin, repository: repository)
    run = job.initial_run
    chat = ChatSession.create!(user: admin, repository: repository)
    now = Time.zone.parse("2026-09-01 12:00:00")

    travel_to(now - 90.minutes) do
      McpToolUsageRecorder.record_workflow_tool_call(
        run: run,
        tool_name: "syrus-mcp-sidecar.submit_summary",
        tool_use_id: "wanted",
        tool_input: {}
      )
      McpToolUsageRecorder.record_workflow_tool_result(
        run: run,
        tool_name: "syrus-mcp-sidecar.submit_summary",
        tool_use_id: "wanted",
        content: { "message" => "boom" },
        error: true,
        error_class: "RuntimeError"
      )
      McpToolUsageRecorder.record_workflow_tool_call(
        run: run,
        tool_name: "syrus-mcp-sidecar.submit_test_plan",
        tool_use_id: "other_tool",
        tool_input: {}
      )
      McpToolUsageRecorder.record_chat_tool_call(
        chat_session: chat,
        tool_name: "mcp__syrus-chat-sidecar__submit_summary",
        tool_use_id: "other_surface",
        tool_input: {}
      )
    end

    travel_to(now - 3.hours) do
      McpToolUsageRecorder.record_workflow_tool_call(
        run: run,
        tool_name: "syrus-mcp-sidecar.submit_summary",
        tool_use_id: "old",
        tool_input: {}
      )
    end

    travel_to(now) do
      response = call_tool(
        admin_session,
        "admin_mcp_tool_usage",
        {
          surface: "workflow",
          window: "2h",
          tool_name: "submit_summary",
          server_name: "syrus-mcp-sidecar",
          limit: 1,
          recent_limit: 1
        }
      )
      body = payload_for(response)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(body).to include(surface: "workflow")
      expect(Time.zone.parse(body.dig(:window, :start))).to eq(now - 2.hours)
      expect(body.fetch(:filters)).to eq(tool_name: "submit_summary", server_name: "syrus-mcp-sidecar")
      expect(body.fetch(:totals)).to include(calls: 1, errors: 1)
      expect(body.fetch(:top_tools)).to contain_exactly(
        include(tool_name: "submit_summary", server_name: "syrus-mcp-sidecar", calls: 1, errors: 1)
      )
      expect(body.fetch(:error_rates)).to contain_exactly(
        include(tool_name: "submit_summary", error_rate: 1.0)
      )
      expect(body.fetch(:recent_calls)).to contain_exactly(
        include(
          tool_name: "submit_summary",
          surface: "workflow",
          server_name: "syrus-mcp-sidecar",
          status: "failed",
          error_class: "RuntimeError",
          error_message_summary: "boom"
        )
      )
    end
  end

  it "honors explicit start and end bounds through the MCP tool" do
    job = Factories.job(user: admin, repository: repository)
    run = job.initial_run
    now = Time.zone.parse("2026-09-01 12:00:00")

    travel_to(now - 150.minutes) do
      McpToolUsageRecorder.record_workflow_tool_call(
        run: run,
        tool_name: "syrus-mcp-sidecar.submit_summary",
        tool_use_id: "inside_explicit_window",
        tool_input: {}
      )
    end

    travel_to(now - 90.minutes) do
      McpToolUsageRecorder.record_workflow_tool_call(
        run: run,
        tool_name: "syrus-mcp-sidecar.submit_test_plan",
        tool_use_id: "after_explicit_window",
        tool_input: {}
      )
    end

    travel_to(now) do
      response = call_tool(
        admin_session,
        "admin_mcp_tool_usage",
        {
          surface: "workflow",
          start: (now - 3.hours).iso8601,
          end: (now - 2.hours).iso8601
        }
      )
      body = payload_for(response)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(Time.zone.parse(body.dig(:window, :start))).to eq(now - 3.hours)
      expect(Time.zone.parse(body.dig(:window, :end))).to eq(now - 2.hours)
      expect(body.fetch(:totals)).to include(calls: 1)
      expect(body.fetch(:recent_calls).map { |call| call.fetch(:tool_name) }).to eq([ "submit_summary" ])
    end
  end

  it "creates pending confirmations for admin side-effect tools" do
    process = SpawnedProcess.create!(
      kind: "agent",
      command: "codex exec",
      hostname: "worker-a",
      pid: 123,
      started_at: 2.minutes.ago
    )
    target_user = Factories.user(email_address: "target@example.com")
    workflow = Factories.job(user: admin, repository: repository).initial_run.step.workflow
    workflow.job.update_columns(state: "approved", pr_number: 99, auto_merge_enabled: true, approved_at: 1.minute.ago, approved_via: "operator")
    workflow.job.update_columns(branch_name: "syrus/direct-#{workflow.job.id}")
    provider_classification = workflow.runs.first.create_run_failure_classification!(
      classification: "provider_usage_limit",
      confidence: 0.95,
      retryable: false,
      reason: "bad provider-circuit evidence",
      classified_at: Time.current
    )
    epic = Factories.epic(user: admin, repository: repository)
    Factories.job_record(user: admin, repository: repository, epic: epic, state: "approved", branch_name: "syrus/epic-#{epic.id}-child", pr_number: 77, commits_behind_base: 1)
    drift_job = Factories.job_record(user: admin, repository: repository, state: "running")
    Workflow.create!(job: drift_job, trigger_kind: "initial", agent_provider: "claude", state: "failed", finished_at: 1.minute.ago)
    retry_workflow = Factories.job(user: admin, repository: repository, issue_number: 42).initial_run.step.workflow
    retry_workflow.runs.update_all(state: "failed", finished_at: 1.minute.ago)
    retry_workflow.update_columns(state: "failed", finished_at: 1.minute.ago)
    retry_workflow.steps.find_by!(kind: "implement").update_columns(state: "failed", finished_at: 1.minute.ago)
    cleanup_workflow = Factories.job(user: admin, repository: repository, issue_number: 43).initial_run.step.workflow
    cleanup_workflow.runs.update_all(state: "failed", finished_at: 1.minute.ago)
    cleanup_workflow.steps.update_all(state: "failed", finished_at: 1.minute.ago)
    cleanup_workflow.update_columns(state: "failed", finished_at: 1.minute.ago)

    cases = {
      "admin_kill_process" => [ { process_id: process.id }, { "process_id" => process.id } ],
      "admin_reap_stale_runs" => [ {}, {} ],
      "admin_pause_polling" => [ {}, {} ],
      "admin_unpause_polling" => [ {}, {} ],
      "admin_pause_runs" => [ {}, {} ],
      "admin_unpause_runs" => [ {}, {} ],
      "admin_clear_github_cache" => [ {}, {} ],
      "admin_pause_user_scheduling" => [ { user_id: target_user.id }, { "user_id" => target_user.id } ],
      "admin_unpause_user_scheduling" => [ { user_id: target_user.id }, { "user_id" => target_user.id } ],
      "admin_retry_step" => [ { workflow_id: retry_workflow.id, step_slug: "implement", reason: "Retry the failed step." }, { "workflow_id" => retry_workflow.id, "step_slug" => "implement" } ],
      "admin_cleanup_workspace" => [ { workflow_id: cleanup_workflow.id, reason: "Remove stale workspace files." }, { "workflow_id" => cleanup_workflow.id } ],
      "admin_refresh_installations" => [ {}, {} ],
      "force_fail_job" => [ { job_id: workflow.job.id, reason: "Operator determined it is stuck." }, { "job_id" => workflow.job.id, "previous_state" => workflow.job.state } ],
      "reconcile_job_state" => [ { job_id: drift_job.id, mode: "auto", reason: "Run targeted state repair." }, { "job_id" => drift_job.id, "mode" => "auto" } ],
      "force_state_transition" => [ { job_id: workflow.job.id, event: "force_fail", reason: "Apply a constrained state transition." }, { "job_id" => workflow.job.id, "event" => "force_fail" } ],
      "cancel_stale_work" => [ { job_id: workflow.job.id, workflow_ids: [ workflow.id ], run_ids: [ workflow.runs.first.id ], reason: "Cancel stale work." }, { "job_id" => workflow.job.id, "workflow_ids" => [ workflow.id ], "run_ids" => [ workflow.runs.first.id ], "reconcile" => true } ],
      "reenqueue_work" => [ { job_id: workflow.job.id, run_id: workflow.runs.first.id, reason: "Re-enqueue queued work." }, { "job_id" => workflow.job.id, "workflow_id" => nil, "run_id" => workflow.runs.first.id } ],
      "repair_queue_affinity" => [ { job_id: workflow.job.id, run_id: workflow.runs.first.id, reason: "Affinity points at a dead worker." }, { "job_id" => workflow.job.id, "workflow_id" => workflow.id, "run_id" => workflow.runs.first.id } ],
      "force_rebase" => [ { job_id: workflow.job.id, reason: "Bypass the landing queue proximity guard." }, { "job_id" => workflow.job.id, "bypass_front_of_queue" => true } ],
      "restack_epic" => [ { epic_id: epic.id, reason: "Repair stale stack topology." }, { "epic_id" => epic.id, "strategy" => "dependency_topology" } ],
      "force_landing_recheck" => [ { job_id: workflow.job.id, reason: "Refresh stale landing metadata." }, { "job_id" => workflow.job.id } ],
      "manual_agentic_run" => [ { job_id: workflow.job.id, base: "current_pr_branch", instructions: "Inspect one failing check.", reason: "Run focused manual repair." }, { "job_id" => workflow.job.id, "base" => "current_pr_branch", "instructions" => "Inspect one failing check.", "push" => true } ],
      "override_landing_blocker_once" => [ { job_id: workflow.job.id, blocker_key: "active_workflow", reason: "Verified blocker is stale." }, { "job_id" => workflow.job.id, "blocker_key" => "active_workflow" } ],
      "wake_landing_queue" => [ { reason: "Repair completed." }, { "reason" => "Repair completed." } ],
      "repair_provider_circuit_evidence" => [ { evidence_type: "run_failure_classification", evidence_id: provider_classification.id, repair_status: "false_positive", reason: "Bad evidence." }, { "evidence_type" => "run_failure_classification", "evidence_id" => provider_classification.id, "repair_status" => "false_positive" } ],
      "clear_provider_circuit" => [ { provider: "codex", user_id: admin.id, positive_evidence: "Newer Codex run succeeded.", reason: "Circuit is stale." }, { "provider" => "codex", "user_id" => admin.id, "positive_evidence" => "Newer Codex run succeeded." } ],
      "wake_provider_admission" => [ { provider: "codex", reason: "Evidence repaired." }, { "provider" => "codex" } ]
    }

    cases.each do |name, (arguments, expected_payload)|
      response = call_tool(admin_session, name, arguments)
      expect(response.dig(:result, :isError)).to be_falsey, "#{name}: #{response.dig(:result, :content, 0, :text)}"
      payload = payload_for(response)
      action = ChatPendingAction.find(payload.fetch(:pending_action_id))

      expect(payload).to include(state: "pending", message: a_string_matching(/\?/))
      expect(action).to have_attributes(
        chat_session: admin_session,
        user: admin,
        repository: repository,
        action: name,
        requested_by: "agent"
      )
      expect(action.payload).to include(expected_payload)
      if name == "wake_provider_admission"
        expect(payload.fetch(:observed_preview)).to include(provider: "codex", workflow_count: 0, auto_retry_count: 0)
        expect(action.payload.fetch("observed_preview")).to include("provider" => "codex", "workflow_count" => 0, "auto_retry_count" => 0)
      end
      expect(action.reason).to be_present if name.in?(%w[admin_retry_step admin_cleanup_workspace force_fail_job reconcile_job_state force_state_transition cancel_stale_work reenqueue_work force_rebase restack_epic force_landing_recheck manual_agentic_run override_landing_blocker_once wake_landing_queue repair_provider_circuit_evidence clear_provider_circuit wake_provider_admission])
    end
  end

  it "creates a grouped pending action for force_landing_recheck job_ids" do
    job_one = Factories.job_record(user: admin, repository: repository, state: "approved", pr_number: 101, branch_name: "syrus/direct-101")
    job_two = Factories.job_record(user: admin, repository: repository, state: "approved", pr_number: 102, branch_name: "syrus/direct-102")

    response = call_tool(
      admin_session,
      "force_landing_recheck",
      { job_ids: [ job_one.id, job_two.id ], reason: "Refresh stale landing metadata for both." }
    )
    body = payload_for(response)
    group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

    expect(response.dig(:result, :isError)).to be_falsey
    expect(body).to include(state: "pending", member_count: 2, message: a_string_matching(/\?/))
    expect(group.chat_pending_actions.pluck(:action).uniq).to eq([ "force_landing_recheck" ])
    expect(group.chat_pending_actions.map { |a| a.payload["job_id"] }).to contain_exactly(job_one.id, job_two.id)
    expect(group.chat_pending_actions.pluck(:reason).uniq).to eq([ "Refresh stale landing metadata for both." ])
    expect(group.reason).to eq("Refresh stale landing metadata for both.")
  end

  it "creates one grouped repair for a bounded set of dead-queue Runs" do
    first = Factories.job(user: admin, repository: repository).initial_run
    second = Factories.job(user: admin, repository: repository).initial_run

    response = call_tool(admin_session, "repair_queue_affinity", {
      run_ids: [ first.id, second.id, first.id ],
      reason: "Both workers disappeared."
    })

    body = payload_for(response)
    group = PendingActionGroup.find(body.fetch(:pending_action_group_id))
    expect(body).to include(member_count: 2, run_ids: [ first.id, second.id ])
    expect(group.chat_pending_actions.map { |action| action.payload["run_id"] }).to contain_exactly(first.id, second.id)
    expect(group.chat_pending_actions.pluck(:reason).uniq).to eq([ "Both workers disappeared." ])
  end

  it "keeps cancel_stale_work single-Job pending action behavior" do
    workflow = Factories.job(user: admin, repository: repository).initial_run.step.workflow

    response = call_tool(
      admin_session,
      "cancel_stale_work",
      { job_id: workflow.job.id, workflow_ids: [ workflow.id ], reconcile: false, reason: "Cancel one stale workflow." }
    )
    body = payload_for(response)
    action = ChatPendingAction.find(body.fetch(:pending_action_id))

    expect(response.dig(:result, :isError)).to be_falsey
    expect(body).to include(state: "pending", message: "Cancel stale work for #{workflow.job.slug}?")
    expect(body).not_to have_key(:pending_action_group_id)
    expect(action.pending_action_group_id).to be_nil
    expect(action.payload).to eq(
      "job_id" => workflow.job.id,
      "workflow_ids" => [ workflow.id ],
      "run_ids" => [],
      "reconcile" => false
    )
  end

  it "refuses cancel_stale_work before creating a card when shared availability disables it" do
    workflow = Factories.job(user: admin, repository: repository).initial_run.step.workflow
    unavailable = Repairs::Availability::Entry.new(
      operation: "cancel_stale_work", status: "disabled", reason_code: "no_stale_work", message: "No stale work remains."
    )
    allow(Repairs::Availability).to receive(:check).and_return(unavailable)

    expect {
      @response = call_tool(admin_session, "cancel_stale_work", {
        job_id: workflow.job.id, workflow_ids: [ workflow.id ], reason: "Cancel stale work."
      })
    }.not_to change(ChatPendingAction, :count)

    expect(@response.dig(:result, :isError)).to be(true)
    expect(error_text(@response)).to include("No stale work remains.")
  end

  it "refuses reconcile_job_state before creating a card when shared availability disables it" do
    job = Factories.job_record(user: admin, repository: repository, state: "running")
    unavailable = Repairs::Availability::Entry.new(
      operation: "reconcile_job_state", status: "disabled", reason_code: "state_already_consistent", message: "State is already consistent."
    )
    allow(RepairPreflight).to receive(:reconcile_job_state).and_return(
      RepairEligibility.new(status: "eligible", operation: "reconcile_job_state")
    )
    allow(Repairs::Availability).to receive(:check).and_return(unavailable)

    expect {
      @response = call_tool(admin_session, "reconcile_job_state", {
        job_id: job.id, mode: "auto", reason: "Repair state drift."
      })
    }.not_to change(ChatPendingAction, :count)

    expect(@response.dig(:result, :isError)).to be(true)
    expect(error_text(@response)).to include(job.slug, "State is already consistent.")
  end

  it "refuses the remaining admin repair tools before creating confirmation cards" do
    rebase_job = Factories.job_record(user: admin, repository: repository, state: "running", pr_number: 41, branch_name: "repair-branch")
    cleanup_workflow = Factories.job(user: admin, repository: repository).latest_workflow
    cleanup_workflow.update_columns(state: "failed", finished_at: 1.minute.ago)
    cleanup_workflow.steps.update_all(state: "failed", finished_at: 1.minute.ago)
    cleanup_workflow.runs.update_all(state: "failed", finished_at: 1.minute.ago)
    retry_workflow = Factories.job(user: admin, repository: repository, issue_number: 84).latest_workflow
    retry_workflow.update_columns(state: "failed", finished_at: 1.minute.ago)
    retry_workflow.steps.find_by!(kind: "implement").update_columns(state: "failed", finished_at: 1.minute.ago)
    retry_workflow.runs.update_all(state: "failed", finished_at: 1.minute.ago)
    queued_job = Factories.job(user: admin, repository: repository)
    unavailable = Repairs::Availability::Entry.new(
      operation: "test", status: "disabled", reason_code: "precondition_changed", message: "The repair precondition changed."
    )
    allow(Repairs::Availability).to receive(:for).and_return(
      Repairs::Availability::OPERATIONS.index_with { unavailable }
    )
    allow(Repairs::Availability).to receive(:check).and_return(unavailable)

    cases = {
      "admin_retry_step" => { workflow_id: retry_workflow.id, step_slug: "implement", reason: "Retry the failed step." },
      "admin_cleanup_workspace" => { workflow_id: cleanup_workflow.id, reason: "Clean stale files." },
      "reenqueue_work" => { job_id: queued_job.id, run_id: queued_job.initial_run.id, reason: "Restore the queue claim." },
      "rerun_ci_repair" => { job_id: rebase_job.id, reason: "Retry CI repair." },
      "force_rebase" => { job_id: rebase_job.id, reason: "Refresh the branch." }
    }

    cases.each do |tool_name, arguments|
      expect {
        response = call_tool(admin_session, tool_name, arguments)
        expect(response.dig(:result, :isError)).to be(true), tool_name
        expect(error_text(response)).to include("The repair precondition changed."), tool_name
      }.not_to change(ChatPendingAction, :count)
    end
  end

  it "creates one cancel_stale_work group with each target's selections" do
    workflow_one = Factories.job(user: admin, repository: repository).initial_run.step.workflow
    workflow_two = Factories.job(user: admin, repository: repository).initial_run.step.workflow
    run_two = workflow_two.runs.first

    response = call_tool(
      admin_session,
      "cancel_stale_work",
      {
        targets: [
          { job_id: workflow_one.job.id, workflow_ids: [ workflow_one.id ] },
          { job_id: workflow_two.job.id, run_ids: [ run_two.id ], reconcile: true }
        ],
        reconcile: false,
        reason: "The same scheduler fault left both Jobs stale."
      }
    )
    body = payload_for(response)
    group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

    expect(response.dig(:result, :isError)).to be_falsey
    expect(body).to include(state: "pending", member_count: 2, message: "Cancel stale work for 2 Jobs?")
    expect(group.reason).to eq("The same scheduler fault left both Jobs stale.")
    expect(group.chat_pending_actions.map(&:payload)).to contain_exactly(
      { "job_id" => workflow_one.job.id, "workflow_ids" => [ workflow_one.id ], "run_ids" => [], "reconcile" => false },
      { "job_id" => workflow_two.job.id, "workflow_ids" => [], "run_ids" => [ run_two.id ], "reconcile" => true }
    )
    expect(group.chat_pending_actions.pluck(:action).uniq).to eq([ "cancel_stale_work" ])
    expect(group.chat_pending_actions.pluck(:reason).uniq).to eq([ "The same scheduler fault left both Jobs stale." ])
  end

  it "rejects a cancel_stale_work group as a whole when one target is ineligible" do
    eligible_workflow = Factories.job(user: admin, repository: repository).initial_run.step.workflow
    ineligible_workflow = Factories.job(user: admin, repository: repository).initial_run.step.workflow
    ineligible_workflow.update!(state: "succeeded", finished_at: Time.current)

    expect {
      @response = call_tool(
        admin_session,
        "cancel_stale_work",
        {
          targets: [
            { job_id: eligible_workflow.job.id, workflow_ids: [ eligible_workflow.id ] },
            { job_id: ineligible_workflow.job.id, workflow_ids: [ ineligible_workflow.id ] }
          ],
          reason: "Cancel work left stale by one scheduler fault."
        }
      )
    }.not_to change(PendingActionGroup, :count)

    expect(@response.dig(:result, :isError)).to be(true)
    expect(error_text(@response)).to include(ineligible_workflow.job.slug, "not active work")
    expect(ChatPendingAction.count).to eq(0)
  end

  it "rejects duplicate cancel_stale_work target job ids" do
    workflow = Factories.job(user: admin, repository: repository).initial_run.step.workflow

    response = call_tool(
      admin_session,
      "cancel_stale_work",
      {
        targets: [ { job_id: workflow.job.id }, { job_id: workflow.job.id } ],
        reason: "Cancel duplicate stale work."
      }
    )

    expect(response.dig(:result, :isError)).to be(true)
    expect(error_text(response)).to include("duplicate job_id values in targets: #{workflow.job.id}")
    expect(PendingActionGroup.count).to eq(0)
  end

  it "rejects an empty cancel_stale_work target list" do
    response = Mcp::Tools::CancelStaleWorkTool.call(
      targets: [],
      reason: "Cancel stale work.",
      server_context: { chat_session: admin_session }
    )

    expect(response).to be_a(MCP::Tool::Response)
    expect(response.content.first.fetch(:text)).to include("targets must not be empty")
    expect(PendingActionGroup.count).to eq(0)
  end

  it "rejects cancel_stale_work groups above the 100-target cap" do
    response = Mcp::Tools::CancelStaleWorkTool.call(
      targets: 101.times.map { |index| { job_id: index + 1 } },
      reason: "Cancel one oversized stale-work batch.",
      server_context: { chat_session: admin_session }
    )

    expect(response).to be_a(MCP::Tool::Response)
    expect(response.content.first.fetch(:text)).to include("targets may contain at most 100 Jobs")
    expect(PendingActionGroup.count).to eq(0)
  end

  it "creates a force_landing_recheck pending action without refreshing landing metadata first" do
    job = Factories.job_record(user: admin, repository: repository, state: "approved", pr_number: 42)
    seed_landing_recheck_state(job, suffix: "1")
    before_state = landing_recheck_state(job)

    expect(LandingQueueProcessor).not_to receive(:refresh_snapshot!)
    expect(LandingQueueRecheck).not_to receive(:call)

    response = call_tool(admin_session, "force_landing_recheck", { job_id: job.id, reason: "Refresh stale metadata." })
    action = ChatPendingAction.find(payload_for(response).fetch(:pending_action_id))

    expect(response.dig(:result, :isError)).to be_falsey
    expect(action.payload).to include(
      "observed_blocker" => { "key" => "stale_1", "message" => "Stale 1" },
      "observed_state" => a_hash_including(
        "pr_checks_state" => "pending",
        "github_mergeable_state" => "dirty",
        "commits_behind_base" => 1,
        "landing_queue_position" => 1,
        "landing_queue_entry_position" => 11
      )
    )
    expect(landing_recheck_state(job)).to eq(before_state)
  end

  it "rejects force_landing_recheck without refreshing landing metadata" do
    job = Factories.job_record(user: admin, repository: repository, state: "approved", pr_number: 42)
    seed_landing_recheck_state(job, suffix: "2")
    before_state = landing_recheck_state(job)

    expect(LandingQueueProcessor).not_to receive(:refresh_snapshot!)
    expect(LandingQueueRecheck).not_to receive(:call)

    response = call_tool(admin_session, "force_landing_recheck", { job_id: job.id, reason: "Refresh stale metadata." })
    action = ChatPendingAction.find(payload_for(response).fetch(:pending_action_id))

    expect(action.reject!).to be true
    expect(landing_recheck_state(job)).to eq(before_state)
  end

  it "creates a grouped force_landing_recheck without refreshing and confirms each recheck once" do
    job_one = Factories.job_record(user: admin, repository: repository, state: "approved", pr_number: 101, branch_name: "syrus/direct-101")
    job_two = Factories.job_record(user: admin, repository: repository, state: "approved", pr_number: 102, branch_name: "syrus/direct-102")
    seed_landing_recheck_state(job_one, suffix: "3")
    seed_landing_recheck_state(job_two, suffix: "4")
    before_state = landing_recheck_state(job_one, job_two)

    expect(LandingQueueProcessor).not_to receive(:refresh_snapshot!)
    allow(LandingQueueRecheck).to receive(:call) { |job| landing_recheck_result(job) }

    response = call_tool(
      admin_session,
      "force_landing_recheck",
      { job_ids: [ job_one.id, job_two.id ], reason: "Refresh stale landing metadata for both." }
    )
    group = PendingActionGroup.find(payload_for(response).fetch(:pending_action_group_id))

    expect(LandingQueueRecheck).not_to have_received(:call)
    expect(landing_recheck_state(job_one, job_two)).to eq(before_state)

    result = group.confirm_all!(user: admin)

    expect(result).to be_all_succeeded
    expect(LandingQueueRecheck).to have_received(:call).with(job_one).once
    expect(LandingQueueRecheck).to have_received(:call).with(job_two).once
  end

  it "rejects force_landing_recheck job_ids for non-admin users" do
    job = Factories.job_record(user: user, repository: repository, state: "approved")

    response = call_tool(user_session, "force_landing_recheck", { job_ids: [ job.id ], reason: "Refresh stale metadata." })

    expect(response.dig(:result, :isError)).to be(true)
    expect(error_text(response)).to eq("Unauthorized: Admin access required")
    expect(PendingActionGroup.count).to eq(0)
  end

  it "creates a grouped pending action for admin_kill_process process_ids" do
    process_one = SpawnedProcess.create!(kind: "agent", command: "codex exec", hostname: "worker-a", pid: 111, started_at: 2.minutes.ago)
    process_two = SpawnedProcess.create!(kind: "agent", command: "codex exec", hostname: "worker-b", pid: 222, started_at: 1.minute.ago)

    response = call_tool(admin_session, "admin_kill_process", { process_ids: [ process_one.id, process_two.id ] })
    body = payload_for(response)
    group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

    expect(response.dig(:result, :isError)).to be_falsey
    expect(body).to include(state: "pending", member_count: 2, message: "Kill 2 processes?")
    expect(group.chat_pending_actions.pluck(:action).uniq).to eq([ "admin_kill_process" ])
    expect(group.chat_pending_actions.map { |a| a.payload["process_id"] }).to contain_exactly(process_one.id, process_two.id)
  end

  it "rejects admin_kill_process process_ids up front when any process id is unknown" do
    process = SpawnedProcess.create!(kind: "agent", command: "codex exec", hostname: "worker-a", pid: 111, started_at: 2.minutes.ago)

    response = call_tool(admin_session, "admin_kill_process", { process_ids: [ process.id, process.id + 1_000_000 ] })

    expect(response.dig(:result, :isError)).to be true
    expect(error_text(response)).to include("process not found")
    expect(PendingActionGroup.count).to eq(0)
  end

  it "creates and confirms Job-scoped repair actions from repositoryless admin chats" do
    repositoryless_admin_session = ChatSession.create!(user: admin)
    job = Factories.job_record(user: user, repository: Factories.repository(user: user), state: "running")
    Workflow.create!(job: job, trigger_kind: "initial", agent_provider: "claude", state: "failed", finished_at: 1.minute.ago)
    repair_result = JobStateRepair::Result.new(job: job, message: "inspected")
    allow(JobStateRepair).to receive(:reconcile!)
      .with(job: job, mode: "auto", reason: "JOB-115 has state drift.")
      .and_return(repair_result)

    response = call_tool(
      repositoryless_admin_session,
      "reconcile_job_state",
      { job_id: job.id, mode: "auto", reason: "JOB-115 has state drift." }
    )
    payload = payload_for(response)
    action = ChatPendingAction.find(payload.fetch(:pending_action_id))

    expect(response.dig(:result, :isError)).to be_falsey
    expect(action).to have_attributes(
      chat_session: repositoryless_admin_session,
      user: admin,
      repository: nil,
      action: "reconcile_job_state",
      requested_by: "agent",
      reason: "JOB-115 has state drift."
    )
    expect(action.payload).to include("job_id" => job.id, "mode" => "auto")

    expect(action.confirm!(user: admin)).to be true
    expect(JobStateRepair).to have_received(:reconcile!)
      .with(job: job, mode: "auto", reason: "JOB-115 has state drift.")
    expect(action.reload).to be_confirmed
    expect(action.result).to eq(job)
    expect(action.before_snapshot).to include("jobs")
    expect(action.after_snapshot).to include("jobs")
  end

  it "rejects reconcile_job_state up front when the mode's AASM guard does not hold, without creating a pending action" do
    job = Factories.job(user: admin, repository: repository)
    job.update_columns(state: "triaging")

    expect {
      response = call_tool(
        admin_session,
        "reconcile_job_state",
        { job_id: job.id, mode: "mark_queued", reason: "Attempt to mark queued from triaging." }
      )

      expect(response.dig(:result, :isError)).to be(true)
      expect(error_text(response)).to match(/#{Regexp.escape(job.slug)} cannot apply mark_queued from triaging/)
    }.not_to change(ChatPendingAction, :count)
  end

  it "rejects force_state_transition up front when the event's AASM guard does not hold, without creating a pending action" do
    job = Factories.job(user: admin, repository: repository)
    job.update_columns(state: "approved")

    expect {
      response = call_tool(
        admin_session,
        "force_state_transition",
        { job_id: job.id, event: "queue_reopened_retry", reason: "Attempt an illegal transition." }
      )

      expect(response.dig(:result, :isError)).to be(true)
      expect(error_text(response)).to match(/#{Regexp.escape(job.slug)} cannot apply queue_reopened_retry from approved/)
    }.not_to change(ChatPendingAction, :count)
  end

  it "anchors admin pending actions to the current assistant message" do
    message = admin_session.messages.create!(role: "assistant", content: { "text" => "I can pause runs." })

    allow(AppEvents).to receive(:broadcast)
    expect(AppEvents).to receive(:broadcast) do |user:, payload:, **|
      expect(user).to eq(admin)
      expect(payload).to include(
        action: "pending_action_updated",
        chat_message_id: message.id
      )
    end

    response = Mcp::Tools::AdminPauseRunsTool.call(
      server_context: { chat_session: admin_session, current_message: message }
    )

    expect(response).to be_a(MCP::Tool::Response)
    expect(message.reload.pending_action).to eq(admin_session.pending_actions.last)
    expect(message.pending_action).to have_attributes(action: "admin_pause_runs", state: "pending")
  end

  it "confirms wake_landing_queue by enqueueing the processor" do
    response = call_tool(admin_session, "wake_landing_queue", { reason: "Retry after metadata repair." })
    action = ChatPendingAction.find(payload_for(response).fetch(:pending_action_id))

    expect {
      expect(action.confirm!).to be true
    }.to have_enqueued_job(LandingQueueProcessorJob)
      .and change { AdminAction.where(action: "repair_wake_landing_queue").count }.by(1)

    expect(action.reload.before_snapshot).to include("jobs" => [])
    expect(action.after_snapshot).to include("jobs" => [])
  end

  it "repairs false provider-usage evidence and wakes queued zero-run workflows" do
    failed_job = Factories.job(user: admin, repository: repository, agent_provider: "codex")
    failed_step = failed_job.latest_workflow.steps.find_by(kind: "implement") || failed_job.latest_workflow.first_step
    failed_run = Run.create!(
      job: failed_job,
      user: admin,
      step: failed_step,
      trigger_kind: "initial",
      state: "failed",
      agent_provider: "codex",
      agent_outcome: "turn_failed",
      finished_at: 1.minute.ago
    )
    RunDiagnostic.create!(
      run: failed_run,
      error_class: "CodexInvocation::Error",
      error_message: "Codex API error: model gpt-5.5 weekly usage limit exhausted"
    )
    classification = failed_run.reload.run_failure_classification || failed_run.build_run_failure_classification
    classification.update!(
      classification: "provider_usage_limit",
      confidence: 0.95,
      retryable: false,
      reason: "misclassified model-list decode failure",
      classified_at: 1.minute.ago
    )
    queued_job = Factories.job_record(user: admin, repository: repository, state: "queued", agent_provider: "codex")
    queued_workflow = Workflows::Initial.instantiate(job: queued_job, agent_provider: "codex")
    queued_workflow.update!(
      artifacts: {
        "start_blocked_reason" => "provider_circuit",
        "start_blocked_details" => { "provider" => "codex", "classification_id" => classification.id }
      }
    )
    attach_work_unit(
      queued_workflow,
      state: "blocked",
      blocked_reason: WorkUnits::Gates::ProviderAvailability::REASON,
      blocked_details: { "provider" => "codex", "classification_id" => classification.id }
    )

    expect(ProviderCircuitBreaker.call("codex")).to be_usage_limit

    repair_response = call_tool(
      admin_session,
      "repair_provider_circuit_evidence",
      {
        evidence_type: "run_failure_classification",
        evidence_id: classification.id,
        repair_status: "false_positive",
        reason: "JOB feedback was blocked by a bad provider_usage_limit classification."
      }
    )
    repair_action = ChatPendingAction.find(payload_for(repair_response).fetch(:pending_action_id))

    expect(repair_action.confirm!(user: admin)).to be true
    expect(ProviderCircuitBreaker.call("codex")).not_to be_open
    expect(classification.reload.repair_status).to eq("false_positive")

    wake_response = call_tool(
      admin_session,
      "wake_provider_admission",
      { provider: "codex", reason: "Provider evidence repaired." }
    )
    wake_action = ChatPendingAction.find(payload_for(wake_response).fetch(:pending_action_id))

    expect {
      expect(wake_action.confirm!(user: admin)).to be true
    }.to change { queued_workflow.runs.count }.from(0).to(1)

    expect(queued_workflow.reload.artifact("start_blocked_reason")).to be_nil
    expect(AdminAction.where(action: "repair_repair_provider_circuit_evidence")).to exist
    expect(AdminAction.where(action: "repair_wake_provider_admission")).to exist
  end

  it "returns force_rebase dry-run output without creating a pending action" do
    job = Factories.job_record(
      user: admin,
      repository: repository,
      state: "approved",
      branch_name: "syrus/direct-65",
      pr_number: 2265,
      commits_behind_base: 2,
      pr_checks_state: "failure",
      github_mergeable_state: "dirty",
      landing_queue_position: 4
    )

    response = call_tool(admin_session, "force_rebase", { job_id: job.id, dry_run: true })
    plan = payload_for(response).fetch(:plan)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(plan).to include(
      job_id: job.id,
      pr_number: 2265,
      commits_behind: 2,
      workflow_trigger_kind: "rebase",
      expected_landing_impact: "successful rebase will retry landing immediately"
    )
    expect(plan.fetch(:warnings)).to include("failing_or_pending_checks", "dirty_mergeability", "behind_base", "not_front_of_queue")
    expect(admin_session.pending_actions.where(action: "force_rebase")).to be_empty
  end

  it "confirms force_rebase by dispatching a rebase workflow with audit snapshots" do
    job = Factories.job_record(user: admin, repository: repository, state: "approved", branch_name: "syrus/direct-65", pr_number: 2265)
    allow(WorkUnits::Launcher).to receive(:start!)

    response = call_tool(admin_session, "force_rebase", { job_id: job.id, reason: "Bypass queue position." })
    body = payload_for(response)
    action = ChatPendingAction.find(body.fetch(:pending_action_id))

    expect(body.fetch(:plan)).to include(
      job_id: job.id,
      pr_number: 2265,
      workflow_trigger_kind: "rebase"
    )

    expect {
      expect(action.confirm!).to be true
    }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)

    workflow = action.reload.result
    expect(workflow).to have_attributes(job: job, trigger_kind: "rebase")
    expect(workflow.artifact("repair_action")).to eq("force_rebase")
    expect(WorkUnits::Launcher).to have_received(:start!).with(workflow)
    expect(action.before_snapshot).to include("jobs")
    expect(action.after_snapshot).to include("jobs")
  end

  it "returns restack_epic dry-run output with planned order and skipped nodes" do
    epic = Factories.epic(user: admin, repository: repository)
    root = Factories.job_record(user: admin, repository: repository, epic: epic, issue_number: 31, state: "approved", branch_name: "syrus/root", pr_number: 31, commits_behind_base: 0, mergeability_base_ref: repository.default_branch)
    child = Factories.job_record(user: admin, repository: repository, epic: epic, issue_number: 32, state: "approved", branch_name: "syrus/child", pr_number: 32, commits_behind_base: 0, mergeability_base_ref: root.branch_name)
    closed = Factories.job_record(user: admin, repository: repository, epic: epic, issue_number: 33, state: "closed", branch_name: "syrus/closed", pr_number: 33)
    JobDependency.create!(job: child, depends_on_job: root, source: "manual")

    response = call_tool(admin_session, "restack_epic", { epic_id: epic.id, dry_run: true })
    plan = payload_for(response).fetch(:plan)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(plan.fetch(:branch_order).map { |entry| entry.fetch(:job_id) }).to eq([ root.id, child.id ])
    expect(plan.fetch(:branch_order).map { |entry| entry.fetch(:target_base) }).to eq([ repository.default_branch, root.branch_name ])
    expect(plan.fetch(:actions).map { |entry| entry.fetch(:job_id) }).to eq([ child.id ])
    expect(plan.fetch(:actions).first.fetch(:repair_reasons)).to eq([ "parent_metadata" ])
    expect(plan.fetch(:skipped_nodes)).to include(hash_including(job_id: closed.id, reason: "closed"))
    expect(admin_session.pending_actions.where(action: "restack_epic")).to be_empty
  end

  it "returns a restack_epic no-op without creating a pending confirmation" do
    epic = Factories.epic(user: admin, repository: repository)
    root = Factories.job_record(user: admin, repository: repository, epic: epic, issue_number: 34, state: "approved", branch_name: "syrus/root", pr_number: 34, commits_behind_base: 0, mergeability_base_ref: repository.default_branch)
    child = Factories.job_record(user: admin, repository: repository, epic: epic, issue_number: 35, state: "approved", branch_name: "syrus/child", pr_number: 35, parent_job: root, commits_behind_base: 0, mergeability_base_ref: root.branch_name)
    JobDependency.create!(job: child, depends_on_job: root, source: "manual")

    response = call_tool(admin_session, "restack_epic", { epic_id: epic.id, reason: "Repair stale stack topology." })
    body = payload_for(response)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(body).to include(no_op: true, message: "No open child PR branches need restacking.")
    expect(body.fetch(:plan).fetch(:actions)).to be_empty
    expect(body).not_to have_key(:pending_action_id)
    expect(admin_session.pending_actions.where(action: "restack_epic")).to be_empty

    stale_action = admin_session.pending_actions.create!(
      action: "restack_epic",
      payload: { "epic_id" => epic.id, "strategy" => "dependency_topology" },
      reason: "Double-check clean stack."
    )

    expect {
      expect(stale_action.confirm!).to be true
    }.not_to change { Workflow.count }

    expect(stale_action.reload).to be_confirmed
    expect(stale_action.payload).to include("no_op" => true)
    expect(child.reload.parent_job).to eq(root)
    message = admin_session.messages.where(role: "system").last
    expect(message.content["outcome"]).to eq("confirmed")
    expect(message.content["text"]).to include("no workflows were launched")
    expect(message.content["text"]).not_to include("has been applied")
  end

  it "confirms restack_epic by updating stack parents and dispatching stack rebase" do
    epic = Factories.epic(user: admin, repository: repository)
    root = Factories.job_record(user: admin, repository: repository, epic: epic, issue_number: 41, state: "approved", branch_name: "syrus/root", pr_number: 41, commits_behind_base: 0, mergeability_base_ref: repository.default_branch)
    child = Factories.job_record(user: admin, repository: repository, epic: epic, issue_number: 42, state: "approved", branch_name: "syrus/child", pr_number: 42, commits_behind_base: 0, mergeability_base_ref: root.branch_name)
    JobDependency.create!(job: child, depends_on_job: root, source: "manual")
    allow(WorkUnits::Launcher).to receive(:start!)

    response = call_tool(admin_session, "restack_epic", { epic_id: epic.id, reason: "Repair stale stack topology." })
    action = ChatPendingAction.find(payload_for(response).fetch(:pending_action_id))

    expect {
      expect(action.confirm!).to be true
    }.to change { child.workflows.where(trigger_kind: "stack_rebase").count }.by(1)

    expect(child.reload.parent_job).to eq(root)
    workflow = action.reload.result
    expect(workflow).to have_attributes(job: child, trigger_kind: "stack_rebase")
    expect(workflow.artifact("repair_action")).to eq("restack_epic")
    expect(workflow.artifact(StackRebasePlan::STACK_ARTIFACT).map { |entry| entry["job_id"] }).to eq([ child.id ])
    expect(WorkUnits::Launcher).to have_received(:start!).with(workflow)
  end

  it "does not apply or attribute a cancelled restack_epic pending action" do
    allow(AppEvents).to receive(:broadcast)
    epic = Factories.epic(user: admin, repository: repository)
    root = Factories.job_record(user: admin, repository: repository, epic: epic, issue_number: 43, state: "approved", branch_name: "syrus/root", pr_number: 43, commits_behind_base: 0, mergeability_base_ref: repository.default_branch)
    child = Factories.job_record(user: admin, repository: repository, epic: epic, issue_number: 44, state: "approved", branch_name: "syrus/child", pr_number: 44, commits_behind_base: 0, mergeability_base_ref: root.branch_name)
    JobDependency.create!(job: child, depends_on_job: root, source: "manual")
    allow(WorkUnits::Launcher).to receive(:start!)

    response = call_tool(admin_session, "restack_epic", { epic_id: epic.id, reason: "Repair stale stack topology." })
    action = ChatPendingAction.find(payload_for(response).fetch(:pending_action_id))

    expect {
      expect(action.cancel!).to be true
    }.not_to change { Workflow.count }

    expect(child.reload.parent_job).to be_nil
    expect(WorkUnits::Launcher).not_to have_received(:start!)
    expect(AdminAction.where(action: "repair_restack_epic")).to be_empty
    message = admin_session.messages.where(role: "system").last
    expect(message.content["outcome"]).to eq("cancelled")
    expect(message.content["text"]).to include("cancelled").and include("was not applied")
  end

  it "confirms force_landing_recheck through the recheck service" do
    job = Factories.job_record(user: admin, repository: repository, state: "approved", pr_number: 42)
    result = LandingQueueRecheck::Result.new(
      job: job,
      pr_refreshed: true,
      checks_refreshed: true,
      commits_behind_refreshed: true,
      queue_entry: nil,
      warnings: []
    )
    allow(LandingQueueRecheck).to receive(:call).with(job).and_return(result)

    response = call_tool(admin_session, "force_landing_recheck", { job_id: job.id, reason: "Refresh stale metadata." })
    action = ChatPendingAction.find(payload_for(response).fetch(:pending_action_id))

    expect(action.confirm!).to be true
    expect(LandingQueueRecheck).to have_received(:call).with(job)
    expect(action.reload.before_snapshot).to include("jobs")
    expect(action.after_snapshot).to include("jobs")
    expect(action.payload["refreshed_state"]).to eq(result.refreshed_state.deep_stringify_keys)
  end

  it "confirms override_landing_blocker_once only for the observed blocker" do
    job = Factories.job_record(user: admin, repository: repository, state: "implemented", pr_number: 42)
    job.approve!(via: "operator")
    job.update!(auto_merge_enabled: true)
    admin.update!(landing_paused: true)

    response = call_tool(
      admin_session,
      "override_landing_blocker_once",
      { job_id: job.id, blocker_key: "landing_paused", reason: "Verified queue pause was stale." }
    )
    action = ChatPendingAction.find(payload_for(response).fetch(:pending_action_id))

    expect {
      expect(action.confirm!).to be true
    }.to have_enqueued_job(LandingQueueProcessorJob)

    expect(job.reload).to have_attributes(
      landing_blocker_override_key: "landing_paused",
      landing_blocker_override_reason: "Verified queue pause was stale.",
      landing_blocker_override_requested_by_user_id: admin.id,
      landing_blocker_override_used_at: nil
    )
  end

  it "rejects override_landing_blocker_once when the current blocker changed before confirmation" do
    job = Factories.job_record(user: admin, repository: repository, state: "implemented", pr_number: 42)
    job.approve!(via: "operator")
    job.update!(auto_merge_enabled: true)
    admin.update!(landing_paused: true)

    action = ChatPendingAction.create!(
      chat_session: admin_session,
      user: admin,
      repository: repository,
      action: "override_landing_blocker_once",
      payload: { "job_id" => job.id, "blocker_key" => "landing_paused" },
      reason: "Verified queue pause was stale.",
      requested_by: "agent",
      state: "pending"
    )
    admin.update!(landing_paused: false)

    expect { action.confirm! }.to raise_error(ArgumentError, /Current blocker is none/)
    expect(job.reload.landing_blocker_override_key).to be_nil
  end

  it "rejects missing process and user targets gracefully" do
    process_response = call_tool(admin_session, "admin_kill_process", { process_id: 999_999 })
    user_response = call_tool(admin_session, "admin_pause_user_scheduling", { user_id: 999_999 })

    expect(process_response.dig(:result, :isError)).to be(true)
    expect(error_text(process_response)).to include("process not found: 999999")
    expect(user_response.dig(:result, :isError)).to be(true)
    expect(error_text(user_response)).to include("user not found: 999999")
    expect(ChatPendingAction.where(action: %w[admin_kill_process admin_pause_user_scheduling])).to be_empty
  end

  describe "conditional-tier bulk apply" do
    it "creates a grouped pending action for force_fail_job job_ids sharing one reason" do
      job_one = Factories.job_record(user: admin, repository: repository, state: "running")
      job_two = Factories.job_record(user: admin, repository: repository, issue_number: 43, state: "running")

      response = call_tool(
        admin_session,
        "force_fail_job",
        { job_ids: [ job_one.id, job_two.id ], reason: "Both jobs were stuck behind the same dead worker." }
      )
      body = payload_for(response)
      group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

      expect(response.dig(:result, :isError)).to be_falsey
      expect(body).to include(state: "pending", member_count: 2, message: "Force fail 2 Jobs?")
      expect(group.reason).to eq("Both jobs were stuck behind the same dead worker.")
      expect(group.chat_pending_actions.pluck(:reason).uniq).to eq([ "Both jobs were stuck behind the same dead worker." ])
      expect(group.chat_pending_actions.map { |a| a.payload["job_id"] }).to contain_exactly(job_one.id, job_two.id)

      result = group.confirm_all!(user: admin)

      expect(result).to be_all_succeeded
      expect(job_one.reload).to be_failed
      expect(job_two.reload).to be_failed
    end

    it "rejects force_fail_job job_ids with a blank reason" do
      job = Factories.job_record(user: admin, repository: repository, state: "running")

      response = call_tool(admin_session, "force_fail_job", { job_ids: [ job.id ], reason: "  " })

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("reason is required")
      expect(PendingActionGroup.count).to eq(0)
    end

    it "creates a grouped pending action for admin_retry_step workflow_ids sharing one step_slug/reason" do
      workflow_one = Factories.job(user: admin, repository: repository).initial_run.step.workflow
      workflow_two = Factories.job(user: admin, repository: repository, issue_number: 44).initial_run.step.workflow
      workflow_one.steps.find_by!(kind: "implement").update!(state: "failed")
      workflow_two.steps.find_by!(kind: "implement").update!(state: "failed")

      response = call_tool(
        admin_session,
        "admin_retry_step",
        { workflow_ids: [ workflow_one.id, workflow_two.id ], step_slug: "implement", reason: "Provider outage repaired for both." }
      )
      body = payload_for(response)
      group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

      expect(response.dig(:result, :isError)).to be_falsey
      expect(body).to include(state: "pending", member_count: 2)
      expect(group.reason).to eq("Provider outage repaired for both.")
      expect(group.chat_pending_actions.map { |a| a.payload["workflow_id"] }).to contain_exactly(workflow_one.id, workflow_two.id)
      expect(group.chat_pending_actions.map { |a| a.payload["step_slug"] }.uniq).to eq([ "implement" ])
    end

    it "rejects admin_retry_step workflow_ids with a blank reason" do
      workflow = Factories.job(user: admin, repository: repository).initial_run.step.workflow
      workflow.steps.find_by!(kind: "implement").update!(state: "failed")

      response = call_tool(
        admin_session,
        "admin_retry_step",
        { workflow_ids: [ workflow.id ], step_slug: "implement", reason: "  " }
      )

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("reason is required")
      expect(PendingActionGroup.count).to eq(0)
    end

    it "rejects a non-resumable admin_retry_step before creating a confirmation" do
      job = Factories.job_record(user: admin, repository: repository, state: "failed")
      workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed",
        started_at: 10.minutes.ago, finished_at: 1.minute.ago)
      step = workflow.steps.create!(kind: "pr_open", state: "failed", position: 1)
      run = step.runs.create!(job:, trigger_kind: "initial", state: "failed",
        started_at: 5.minutes.ago, finished_at: 1.minute.ago)
      run.create_run_failure_classification!(classification: "git_state_corrupt", retryable: true,
        confidence: 1.0, classified_at: Time.current)
      states = [ job.state, workflow.state, step.state, run.state ]

      response = call_tool(admin_session, "admin_retry_step",
        { workflow_id: workflow.id, step_slug: "pr_open", reason: "Retry publication." })

      expect(response.dig(:result, :isError)).to be(true)
      expect(error_text(response)).to include(workflow.slug, "cannot be resumed in place", "mode: implementation")
      expect(admin_session.pending_actions.where(action: "admin_retry_step")).to be_empty
      expect(PendingActionGroup.count).to eq(0)
      expect([ job.reload.state, workflow.reload.state, step.reload.state, run.reload.state ]).to eq(states)
    end

    it "rejects an admin_retry_step group atomically when one Workflow is non-resumable" do
      resumable_job = Factories.job_record(user: admin, repository: repository, state: "failed")
      resumable = Workflow.create!(job: resumable_job, trigger_kind: "initial", state: "failed")
      resumable.steps.create!(kind: "pr_open", state: "failed", position: 1)
      blocked_job = Factories.job_record(user: admin, repository: repository, state: "failed", issue_number: 46)
      blocked = Workflow.create!(job: blocked_job, trigger_kind: "initial", state: "failed")
      blocked_step = blocked.steps.create!(kind: "pr_open", state: "failed", position: 1)
      blocked_run = blocked_step.runs.create!(job: blocked_job, trigger_kind: "initial", state: "failed")
      blocked_run.create_run_failure_classification!(classification: "git_state_corrupt", retryable: true,
        confidence: 1.0, classified_at: Time.current)

      response = call_tool(admin_session, "admin_retry_step",
        { workflow_ids: [ resumable.id, blocked.id ], step_slug: "pr_open", reason: "Retry publication." })

      expect(response.dig(:result, :isError)).to be(true)
      expect(error_text(response)).to include(blocked.slug, "cannot be resumed in place")
      expect(admin_session.pending_actions.where(action: "admin_retry_step")).to be_empty
      expect(PendingActionGroup.count).to eq(0)
    end

    it "creates a grouped pending action for reconcile_job_state job_ids in auto mode sharing one reason" do
      job_one = Factories.job_record(user: admin, repository: repository, state: "running")
      job_two = Factories.job_record(user: admin, repository: repository, issue_number: 45, state: "running")
      Workflow.create!(job: job_one, trigger_kind: "initial", agent_provider: "claude", state: "failed", finished_at: 1.minute.ago)
      Workflow.create!(job: job_two, trigger_kind: "initial", agent_provider: "claude", state: "failed", finished_at: 1.minute.ago)

      response = call_tool(
        admin_session,
        "reconcile_job_state",
        { job_ids: [ job_one.id, job_two.id ], mode: "auto", reason: "Both jobs share the same reconciler drift." }
      )
      body = payload_for(response)
      group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

      expect(response.dig(:result, :isError)).to be_falsey
      expect(body).to include(state: "pending", member_count: 2)
      expect(group.reason).to eq("Both jobs share the same reconciler drift.")
      expect(group.chat_pending_actions.map { |a| a.payload["mode"] }.uniq).to eq([ "auto" ])
      expect(group.chat_pending_actions.map { |a| a.payload["job_id"] }).to contain_exactly(job_one.id, job_two.id)

      allow(JobStateRepair).to receive(:reconcile!) { |job:, **| JobStateRepair::Result.new(job: job, message: "inspected") }
      result = group.confirm_all!(user: admin)

      expect(result).to be_all_succeeded
      expect(JobStateRepair).to have_received(:reconcile!).with(job: job_one, mode: "auto", reason: "Both jobs share the same reconciler drift.")
      expect(JobStateRepair).to have_received(:reconcile!).with(job: job_two, mode: "auto", reason: "Both jobs share the same reconciler drift.")
    end

    it "rejects reconcile_job_state job_ids when mode is not auto" do
      job_one = Factories.job_record(user: admin, repository: repository, state: "open")
      job_two = Factories.job_record(user: admin, repository: repository, issue_number: 46, state: "open")

      response = call_tool(
        admin_session,
        "reconcile_job_state",
        { job_ids: [ job_one.id, job_two.id ], mode: "mark_failed", reason: "Should be rejected." }
      )

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("mode: auto")
      expect(PendingActionGroup.count).to eq(0)
      expect(ChatPendingAction.where(action: "reconcile_job_state")).to be_empty
    end

    it "rejects reconcile_job_state job_ids with a blank reason even in auto mode" do
      job_one = Factories.job_record(user: admin, repository: repository, state: "open")
      job_two = Factories.job_record(user: admin, repository: repository, issue_number: 145, state: "open")

      response = call_tool(
        admin_session,
        "reconcile_job_state",
        { job_ids: [ job_one.id, job_two.id ], mode: "auto", reason: "   " }
      )

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("reason is required")
      expect(PendingActionGroup.count).to eq(0)
      expect(ChatPendingAction.where(action: "reconcile_job_state")).to be_empty
    end

    it "creates a grouped pending action for clear_provider_circuit user_ids sharing one provider/reason" do
      user_one = Factories.user(email_address: "one@example.com")
      user_two = Factories.user(email_address: "two@example.com")

      response = call_tool(
        admin_session,
        "clear_provider_circuit",
        {
          user_ids: [ user_one.id, user_two.id ],
          provider: "codex",
          positive_evidence: "Provider incident resolved upstream.",
          reason: "Shared provider incident resolved for both accounts."
        }
      )
      body = payload_for(response)
      group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

      expect(response.dig(:result, :isError)).to be_falsey
      expect(body).to include(state: "pending", member_count: 2)
      expect(group.reason).to eq("Shared provider incident resolved for both accounts.")
      expect(group.chat_pending_actions.map { |a| a.payload["user_id"] }).to contain_exactly(user_one.id, user_two.id)
      expect(group.chat_pending_actions.map { |a| a.payload["provider"] }.uniq).to eq([ "codex" ])
    end

    it "rejects clear_provider_circuit user_ids with a blank reason" do
      user_one = Factories.user(email_address: "blank-one@example.com")
      user_two = Factories.user(email_address: "blank-two@example.com")

      response = call_tool(
        admin_session,
        "clear_provider_circuit",
        {
          user_ids: [ user_one.id, user_two.id ],
          provider: "codex",
          positive_evidence: "Provider incident resolved upstream.",
          reason: ""
        }
      )

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("reason is required")
      expect(PendingActionGroup.count).to eq(0)
      expect(ChatPendingAction.where(action: "clear_provider_circuit")).to be_empty
    end

    it "creates a grouped pending action for repair_provider_circuit_evidence evidence_ids sharing one repair_status/reason" do
      job = Factories.job(user: admin, repository: repository, agent_provider: "codex")
      run = job.initial_run
      classification_one = run.create_run_failure_classification!(
        classification: "provider_usage_limit", confidence: 0.9, retryable: false, reason: "bad evidence one", classified_at: Time.current
      )
      other_job = Factories.job(user: admin, repository: repository, agent_provider: "codex", issue_number: 47)
      classification_two = other_job.initial_run.create_run_failure_classification!(
        classification: "provider_usage_limit", confidence: 0.9, retryable: false, reason: "bad evidence two", classified_at: Time.current
      )

      response = call_tool(
        admin_session,
        "repair_provider_circuit_evidence",
        {
          evidence_type: "run_failure_classification",
          evidence_ids: [ classification_one.id, classification_two.id ],
          repair_status: "false_positive",
          reason: "Both classifications share the same misclassification root cause."
        }
      )
      body = payload_for(response)
      group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

      expect(response.dig(:result, :isError)).to be_falsey
      expect(body).to include(
        state: "pending",
        member_count: 2,
        observed: contain_exactly(
          include(evidence_id: classification_one.id, status: "provider_usage_limit", source: "run_failure_classification", observed_at: classification_one.classified_at.iso8601),
          include(evidence_id: classification_two.id, status: "provider_usage_limit", source: "run_failure_classification", observed_at: classification_two.classified_at.iso8601)
        )
      )
      expect(group.reason).to eq("Both classifications share the same misclassification root cause.")
      expect(group.chat_pending_actions.map { |a| a.payload["evidence_id"] }).to contain_exactly(classification_one.id, classification_two.id)
    end

    it "carries reclassify_as into the repair_provider_circuit_evidence pending action and refuses unknown codes" do
      job = Factories.job(user: admin, repository: repository, agent_provider: "codex")
      classification = job.initial_run.create_run_failure_classification!(
        classification: "provider_usage_limit", confidence: 0.9, retryable: false, reason: "bad", classified_at: Time.current
      )
      args = { evidence_type: "run_failure_classification", evidence_id: classification.id, repair_status: "false_positive", reason: "False usage limit." }

      response = call_tool(admin_session, "repair_provider_circuit_evidence", args.merge(reclassify_as: "provider_transient"))
      expect(response.dig(:result, :isError)).to be_falsey
      expect(ChatPendingAction.where(action: "repair_provider_circuit_evidence").last.payload["reclassify_as"]).to eq("provider_transient")

      bad = call_tool(admin_session, "repair_provider_circuit_evidence", args.merge(reclassify_as: "no_such_code"))
      expect(error_text(bad)).to include("not a known failure code")
    end

    it "rejects repair_provider_circuit_evidence evidence_ids with a blank reason" do
      job = Factories.job(user: admin, repository: repository, agent_provider: "codex")
      classification = job.initial_run.create_run_failure_classification!(
        classification: "provider_usage_limit", confidence: 0.9, retryable: false, reason: "bad evidence", classified_at: Time.current
      )

      response = call_tool(
        admin_session,
        "repair_provider_circuit_evidence",
        {
          evidence_type: "run_failure_classification",
          evidence_ids: [ classification.id ],
          repair_status: "false_positive",
          reason: "   "
        }
      )

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("reason is required")
      expect(PendingActionGroup.count).to eq(0)
      expect(ChatPendingAction.where(action: "repair_provider_circuit_evidence")).to be_empty
    end

    it "creates a grouped pending action for force_rebase job_ids sharing one reason" do
      job_one = Factories.job_record(user: admin, repository: repository, state: "approved", branch_name: "syrus/direct-201", pr_number: 201)
      job_two = Factories.job_record(user: admin, repository: repository, issue_number: 48, state: "approved", branch_name: "syrus/direct-202", pr_number: 202)

      response = call_tool(
        admin_session,
        "force_rebase",
        { job_ids: [ job_one.id, job_two.id ], reason: "Both branches drifted behind the same base rewrite." }
      )
      body = payload_for(response)
      group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

      expect(response.dig(:result, :isError)).to be_falsey
      expect(body).to include(state: "pending", member_count: 2, message: "Force rebase for 2 Jobs? Active workflows on those branches may be cancelled.")
      expect(body.fetch(:reason)).to eq("Both branches drifted behind the same base rewrite.")
      expect(body.fetch(:plans).map { |plan| plan.fetch(:job_id) }).to contain_exactly(job_one.id, job_two.id)
      expect(group.reason).to eq("Both branches drifted behind the same base rewrite.")
      expect(group.chat_pending_actions.map { |a| a.payload["job_id"] }).to contain_exactly(job_one.id, job_two.id)
    end

    it "rejects force_rebase dry_run combined with job_ids" do
      job_one = Factories.job_record(user: admin, repository: repository, state: "approved", branch_name: "syrus/direct-203", pr_number: 203)
      job_two = Factories.job_record(user: admin, repository: repository, issue_number: 49, state: "approved", branch_name: "syrus/direct-204", pr_number: 204)

      response = call_tool(admin_session, "force_rebase", { job_ids: [ job_one.id, job_two.id ], dry_run: true })

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("dry_run is only supported for a single job_id")
      expect(PendingActionGroup.count).to eq(0)
    end

    it "creates a grouped pending action for admin_pause_user_scheduling user_ids requiring a shared reason" do
      user_one = Factories.user(email_address: "pause-one@example.com")
      user_two = Factories.user(email_address: "pause-two@example.com")

      response = call_tool(
        admin_session,
        "admin_pause_user_scheduling",
        { user_ids: [ user_one.id, user_two.id ], reason: "Both accounts hit the same runaway schedule." }
      )
      body = payload_for(response)
      group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

      expect(response.dig(:result, :isError)).to be_falsey
      expect(body).to include(state: "pending", member_count: 2)
      expect(group.reason).to eq("Both accounts hit the same runaway schedule.")
      expect(group.chat_pending_actions.map { |a| a.payload["user_id"] }).to contain_exactly(user_one.id, user_two.id)

      result = group.confirm_all!(user: admin)

      expect(result).to be_all_succeeded
      expect(user_one.reload.scheduling_paused).to be true
      expect(user_two.reload.scheduling_paused).to be true
    end

    it "rejects admin_pause_user_scheduling user_ids without a reason" do
      user_one = Factories.user(email_address: "no-reason-one@example.com")
      user_two = Factories.user(email_address: "no-reason-two@example.com")

      response = call_tool(admin_session, "admin_pause_user_scheduling", { user_ids: [ user_one.id, user_two.id ] })

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("reason is required for user_ids")
      expect(PendingActionGroup.count).to eq(0)
    end

    it "creates a grouped pending action for admin_unpause_user_scheduling user_ids requiring a shared reason" do
      user_one = Factories.user(email_address: "unpause-one@example.com")
      user_two = Factories.user(email_address: "unpause-two@example.com")

      response = call_tool(
        admin_session,
        "admin_unpause_user_scheduling",
        { user_ids: [ user_one.id, user_two.id ], reason: "Both accounts cleared the same incident." }
      )
      body = payload_for(response)
      group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

      expect(response.dig(:result, :isError)).to be_falsey
      expect(body).to include(state: "pending", member_count: 2)
      expect(group.reason).to eq("Both accounts cleared the same incident.")
      expect(group.chat_pending_actions.map { |a| a.payload["user_id"] }).to contain_exactly(user_one.id, user_two.id)
    end

    it "rejects admin_unpause_user_scheduling user_ids without a reason" do
      user_one = Factories.user(email_address: "no-reason-three@example.com")
      user_two = Factories.user(email_address: "no-reason-four@example.com")

      response = call_tool(admin_session, "admin_unpause_user_scheduling", { user_ids: [ user_one.id, user_two.id ] })

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("reason is required for user_ids")
      expect(PendingActionGroup.count).to eq(0)
    end
  end

  it "returns the admin overview data shape" do
    running_workflows_before = Workflow.where(state: "running").count
    Factories.repository(user: admin)
    open_job = Factories.job(user: admin, repository: repository, issue_title: "Open job")
    workflow = open_job.initial_run.step.workflow
    workflow.update_columns(state: "running", started_at: 1.minute.ago)
    open_job.initial_run.update_columns(state: "running", started_at: 1.minute.ago)

    response = call_tool(admin_session, "admin_overview")
    payload = payload_for(response)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(payload).to include(
      :total_users,
      :active_repositories,
      :open_jobs,
      :running_workflows,
      :queue_summary,
      :overview
    )
    expect(payload[:total_users]).to be >= 1
    expect(payload[:active_repositories]).to be >= 1
    expect(payload[:open_jobs]).to be >= 1
    expect(payload[:running_workflows]).to eq(running_workflows_before + 1)
    expect(payload[:queue_summary]).to include(:active, :pending, :failed)
    expect(payload.dig(:overview, :worker_health)).to include(:current, :hosts)
    expect(payload.dig(:overview, :resource_admission)).to include(
      :active_consumers,
      :recent_top_consumers,
      :delayed_work,
      :low_confidence_profiles,
      :admission_overrides
    )
  end

  it "returns stuck Jobs with Job, Workflow, and Run state" do
    job = Factories.job(user: admin, repository: repository, issue_title: "Silent run")
    run = job.initial_run
    workflow = run.step.workflow
    workflow.update_columns(state: "running", started_at: 10.minutes.ago)
    run.update_columns(state: "running", started_at: 10.minutes.ago, last_heartbeat_at: 10.minutes.ago)

    response = call_tool(admin_session, "admin_stuck_jobs")
    payload = payload_for(response)
    item = payload.fetch(:items).find { |candidate| candidate[:id] == job.id }

    expect(item).to include(
      id: job.id,
      title: "Silent run",
      state: job.reload.state,
      kind: "running_run_without_live_worker_evidence",
      attention_state: "auto_repairable",
      last_heartbeat_at: run.reload.last_heartbeat_at.iso8601,
      workflow_state: "running",
      run_state: "running",
      workflow_id: workflow.id,
      run_id: run.id
    )
    repair_plan = item.fetch(:repair_plan)
    expect(repair_plan).to include(target_type: "Run", target_id: run.id)
    expect(repair_plan.fetch(:action)).to match(/\Amark_worker_died/)
    expect(payload.fetch(:pagination)).to include(
      page: 1,
      per: 50,
      total_pages: 1,
      has_next_page: false,
      has_previous_page: false
    )
    expect(payload.dig(:pagination, :total_items)).to be >= 1
  end

  it "paginates stuck Jobs with bounded inputs and stable ordering" do
    items = 205.times.map do |index|
      {
        "kind" => "kind_#{index % 3}",
        "job_id" => index + 1,
        "workflow_id" => nil,
        "run_id" => nil,
        "detail" => "item #{index + 1}"
      }
    end.reverse
    snapshot = Admin::StuckItemsCache::Snapshot.new(items: items, captured_at: Time.current)
    allow(Admin::StuckItemsCache).to receive(:read).and_return(snapshot)
    expect(Admin::StuckItems).not_to receive(:all)

    first = payload_for(call_tool(admin_session, "admin_stuck_jobs", { per: 1_000 }))
    second = payload_for(call_tool(admin_session, "admin_stuck_jobs", { page: 2, per: 100 }))

    expect(first.fetch(:items).size).to eq(100)
    expect(first.fetch(:pagination)).to include(
      page: 1,
      per: 100,
      total_items: 205,
      total_pages: 3,
      has_next_page: true,
      has_previous_page: false
    )
    expect(second.fetch(:pagination)).to include(page: 2, has_next_page: true, has_previous_page: true)
    expect(first.fetch(:items).map { |item| item.fetch(:job_id) } & second.fetch(:items).map { |item| item.fetch(:job_id) }).to be_empty
    expect(first.fetch(:items).map { |item| [ item.fetch(:kind), item.fetch(:job_id) ] }).to eq(
      first.fetch(:items).map { |item| [ item.fetch(:kind), item.fetch(:job_id) ] }.sort
    )
  end

  it "returns bounded metadata for empty and out-of-range stuck Job pages" do
    allow(Admin::StuckItemsCache).to receive(:read).and_return(
      Admin::StuckItemsCache::Snapshot.new(items: [], captured_at: Time.current)
    )

    empty = payload_for(call_tool(admin_session, "admin_stuck_jobs", { page: 999, per: 0 }))

    expect(empty.fetch(:items)).to be_empty
    expect(empty.fetch(:pagination)).to eq(
      page: 1,
      per: 1,
      total_items: 0,
      total_pages: 1,
      has_next_page: false,
      has_previous_page: false
    )

    allow(Admin::StuckItemsCache).to receive(:read).and_return(
      Admin::StuckItemsCache::Snapshot.new(
        items: 2.times.map { |index| { "kind" => "stuck", "job_id" => index + 1 } },
        captured_at: Time.current
      )
    )
    out_of_range = payload_for(call_tool(admin_session, "admin_stuck_jobs", { page: 999, per: 1 }))
    expect(out_of_range.fetch(:items).map { |item| item.fetch(:job_id) }).to eq([ 2 ])
    expect(out_of_range.fetch(:pagination)).to include(page: 2, total_pages: 2, has_previous_page: true)
  end

  it "keeps a large stuck set response below the subprocess output-line limit" do
    large_detail = "x" * 2_000
    items = 1_000.times.map do |index|
      { "kind" => "large_set", "job_id" => index + 1, "detail" => large_detail }
    end
    allow(Admin::StuckItemsCache).to receive(:read).and_return(
      Admin::StuckItemsCache::Snapshot.new(items: items, captured_at: Time.current)
    )

    response = call_tool(admin_session, "admin_stuck_jobs", { per: 100 })

    expect(response.to_json.bytesize).to be < ProcessRunner::MAX_OUTPUT_LINE_BYTES
    expect(payload_for(response).fetch(:pagination)).to include(total_items: 1_000, total_pages: 10)
  end

  it "advertises bounded stuck Job pagination inputs" do
    schema = Mcp::Tools::AdminStuckJobsTool.input_schema.instance_variable_get(:@schema)

    expect(schema.dig(:properties, :page)).to include(type: "integer")
    expect(schema.dig(:properties, :per)).to include(type: "integer")
  end

  it "returns the GitHub App installation diagnostic for admins" do
    AppSetting.current.update!(
      github_app_id: 42,
      github_app_slug: "operator-syrus",
      github_app_private_key_pem: OpenSSL::PKey::RSA.generate(2048).to_pem
    )

    response = call_tool(admin_session, "admin_github_app_installation_diagnostic", { repository: repository.slug })
    payload = payload_for(response)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(payload.fetch(:global)).to include(jwt_usable: true)
    expect(payload.fetch(:repositories).first).to include(slug: repository.slug)
  end

  it "returns queue detail for a valid tab and an error for invalid tabs" do
    solid_queue_job(class_name: "RunJob", queue_name: "runs")

    response = call_tool(admin_session, "admin_queue_detail", { tab: "pending" })
    payload = payload_for(response)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(payload).to include(
      tab: "pending",
      jobs: array_including(hash_including(class_name: "RunJob")),
      total: 1
    )

    invalid = call_tool(admin_session, "admin_queue_detail", { tab: "missing" })
    expect(invalid.dig(:result, :isError)).to be(true)
    expect(error_text(invalid)).to include("tab must be one of active, pending, failed, recurring, workers")
  end

  it "returns failed queue detail without loading failures through job-id allowlists" do
    3.times do |i|
      failed_job = solid_queue_job(class_name: "RunJob", queue_name: "runs")
      SolidQueue::FailedExecution.create!(job: failed_job, created_at: i.minutes.ago, error: { "message" => "boom #{i}" })
    end

    response = nil
    queries = capture_sql { response = call_tool(admin_session, "admin_queue_detail", { tab: "failed" }) }
    payload = payload_for(response)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(payload.fetch(:failures).size).to eq(3)
    expect(queries).not_to include_failed_execution_job_id_in_query
  end

  it "returns SpawnedProcess rows with operational fields" do
    process = SpawnedProcess.create!(
      kind: "agent",
      command: "codex exec",
      hostname: "worker-a",
      pid: 123,
      started_at: 2.minutes.ago,
      last_chunk_at: 1.minute.ago
    )

    response = call_tool(admin_session, "admin_list_processes", { state: "running", limit: 5 })
    payload = payload_for(response)

    expect(payload.fetch(:processes).first).to include(
      id: process.id,
      kind: "agent",
      hostname: "worker-a",
      pid: 123,
      state: "running",
      last_heartbeat_at: process.last_chunk_at.iso8601
    )
  end

  it "returns Run rows with cross-Job metadata" do
    job = Factories.job(user: admin, repository: repository)
    run = job.initial_run
    run.update_columns(
      state: "succeeded",
      started_at: 3.minutes.ago,
      finished_at: 1.minute.ago,
      cost_usd: BigDecimal("0.120000")
    )

    response = call_tool(admin_session, "admin_list_runs", { state: "succeeded", job_id: job.id, limit: 5 })
    payload = payload_for(response)

    expect(payload.fetch(:runs).first).to include(
      id: run.id,
      job_id: job.id,
      workflow_id: run.step.workflow_id,
      state: "succeeded",
      trigger_kind: "initial",
      cost_usd: "0.12"
    )
  end

  it "lists Runs without a COALESCE effective timestamp scan" do
    job = Factories.job(user: admin, repository: repository)
    run = job.initial_run
    run.update_columns(
      state: "succeeded",
      started_at: 3.minutes.ago,
      finished_at: 1.minute.ago,
      updated_at: 1.minute.ago
    )

    queries = capture_sql do
      response = call_tool(
        admin_session,
        "admin_list_runs",
        { since: 2.minutes.ago.iso8601, limit: 5 }
      )
      expect(payload_for(response).fetch(:runs).map { |row| row.fetch(:id) }).to include(run.id)
    end

    run_queries = queries.select { |sql| sql.squish.downcase.include?("from \"runs\"") }
    expect(run_queries.join("\n")).not_to match(/coalesce/i)
    expect(run_queries.join("\n")).to match(/order by "?runs"?\."?effective_at"? desc/i)
  end

  it "keeps since filtering on finished, started, or created time even when updated_at is stale" do
    job = Factories.job(user: admin, repository: repository)
    run = job.initial_run
    run.update_columns(
      state: "cancelled",
      started_at: 10.minutes.ago,
      finished_at: 1.minute.ago,
      updated_at: 1.day.ago
    )

    response = call_tool(admin_session, "admin_list_runs", { since: 2.minutes.ago.iso8601, limit: 5 })

    expect(payload_for(response).fetch(:runs).map { |row| row.fetch(:id) }).to include(run.id)
  end

  it "returns users with account flags and Job counts" do
    Factories.job(user: admin, repository: repository)
    user.update!(scheduling_paused: true)

    response = call_tool(admin_session, "admin_list_users")
    payload = payload_for(response)

    admin_row = payload.fetch(:users).find { |row| row[:id] == admin.id }
    user_row = payload.fetch(:users).find { |row| row[:id] == user.id }
    expect(admin_row).to include(
      email: "admin@example.com",
      admin: true,
      agent_provider: admin.agent_provider,
      scheduling_paused: false,
      job_count: 1
    )
    expect(user_row).to include(email: "user@example.com", admin: false, scheduling_paused: true, job_count: 0)
  end

  it "respects an explicit limit parameter" do
    3.times { |i| Factories.user(email_address: "extra-#{i}@example.com") }

    response = call_tool(admin_session, "admin_list_users", { limit: 1 })

    expect(payload_for(response).fetch(:users).size).to eq(1)
  end

  it "defaults and caps its limit consistently with admin_list_processes/admin_list_runs" do
    expect(Mcp::Tools::AdminListUsersTool::DEFAULT_LIMIT).to eq(Mcp::Tools::AdminListProcessesTool::DEFAULT_LIMIT)
    expect(Mcp::Tools::AdminListUsersTool::MAX_LIMIT).to eq(Mcp::Tools::AdminListProcessesTool::MAX_LIMIT)
    expect(Mcp::Tools::AdminListUsersTool::DEFAULT_LIMIT).to eq(Mcp::Tools::AdminListRunsTool::DEFAULT_LIMIT)
    expect(Mcp::Tools::AdminListUsersTool::MAX_LIMIT).to eq(Mcp::Tools::AdminListRunsTool::MAX_LIMIT)

    expect(Mcp::Tools::AdminListUsersTool.send(:normalize_limit, nil)).to eq(1)
    expect(Mcp::Tools::AdminListUsersTool.send(:normalize_limit, 1_000)).to eq(Mcp::Tools::AdminListUsersTool::MAX_LIMIT)
  end

  it "returns live instance versions" do
    instance = InstanceVersion.create!(
      hostname: "syrus-worker-a",
      role: "worker",
      version: "abc123",
      started_at: 5.minutes.ago,
      last_heartbeat_at: 10.seconds.ago,
      capabilities: { "os" => [ "linux" ] },
      capability_diagnostics: { "docker" => true }
    )

    response = call_tool(admin_session, "admin_version")
    payload = payload_for(response)

    expect(payload).to include(:request_handler, :instances)
    expect(payload).not_to have_key(:worker_health)
    expect(payload.fetch(:instances).first).to include(
      id: instance.id,
      hostname: "syrus-worker-a",
      role: "worker",
      version: "abc123",
      started_at: instance.started_at.iso8601,
      last_heartbeat_at: instance.last_heartbeat_at.iso8601,
      data_root_usage: nil
    )
    expect(payload.fetch(:instances).first).not_to have_key(:capabilities)
    expect(payload.fetch(:instances).first).not_to have_key(:capability_diagnostics)
  end

  it "keeps admin_version compact even when health and capability diagnostics are large" do
    12.times do |i|
      hostname = "syrus-worker-#{i}"
      InstanceVersion.create!(
        hostname: hostname,
        role: "worker",
        version: "abc123",
        started_at: 5.minutes.ago,
        last_heartbeat_at: 10.seconds.ago,
        capabilities: { "os" => [ "linux" ], "large" => Array.new(50) { |j| "capability-#{i}-#{j}" } },
        capability_diagnostics: { "probe_output" => "x" * 4_000 }
      )
      WorkerHostHealthSample.create!(
        hostname: hostname,
        role: "worker",
        version: "abc123",
        observed_at: 1.minute.ago,
        cpu_used_percent: 25,
        memory_used_percent: 40,
        data_root_used_percent: 50,
        capabilities: { "large" => Array.new(50) { |j| "sample-capability-#{i}-#{j}" } },
        capability_diagnostics: { "sample_probe_output" => "y" * 4_000 }
      )
    end

    response = call_tool(admin_session, "admin_version")
    payload = payload_for(response)

    expect(payload).not_to have_key(:worker_health)
    expect(payload.fetch(:instances).size).to eq(12)
    expect(JSON.generate(payload).bytesize).to be < 12.kilobytes
  end

  it "returns worker health for admins with hostname filtering" do
    InstanceVersion.create!(
      hostname: "syrus-worker-a",
      role: "worker",
      version: "abc123",
      started_at: 5.minutes.ago,
      last_heartbeat_at: 10.seconds.ago,
      capabilities: { "os" => [ "linux" ] },
      capability_diagnostics: { "docker" => false }
    )
    WorkerHostHealthSample.create!(
      hostname: "syrus-worker-a",
      role: "worker",
      version: "abc123",
      observed_at: 1.minute.ago,
      cpu_used_percent: 99,
      memory_used_percent: 70,
      data_root_used_percent: 60,
      capabilities: { "os" => [ "linux" ] },
      capability_diagnostics: { "docker" => false }
    )

    response = call_tool(admin_session, "read_worker_health", { hostname: "syrus-worker-a", sample_limit_per_host: 1 })
    payload = payload_for(response)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(payload.fetch(:current).first).to include(
      hostname: "syrus-worker-a",
      capabilities: { os: [ "linux" ] },
      health: include(level: "critical")
    )
    expect(payload.dig(:hosts, 0, :recent_samples, 0, :capabilities)).to include(os: [ "linux" ])
    expect(payload.dig(:hosts, 0, :recent_samples).length).to eq(1)
  end

  it "returns bounded minute worker health buckets through the MCP tool" do
    travel_to Time.zone.parse("2026-07-31 12:30:30 UTC") do
      InstanceVersion.create!(
        hostname: "syrus-worker-a",
        role: "worker",
        version: "abc123",
        started_at: 5.minutes.ago,
        last_heartbeat_at: 10.seconds.ago
      )
      WorkerHostHealthSample.create!(
        hostname: "syrus-worker-a",
        role: "worker",
        version: "abc123",
        observed_at: Time.zone.parse("2026-07-31 12:30:05 UTC"),
        cpu_used_percent: 40,
        load_1m: 1.0,
        memory_used_percent: 50,
        data_root_used_percent: 60,
        cpu_pressure_some: 7,
        io_pressure_some: 8
      )

      response = call_tool(admin_session, "read_worker_health", {
                             hostname: "syrus-worker-a",
                             minute_bucket_window_minutes: 2,
                             sample_limit_per_host: 0
                           })
      payload = payload_for(response)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload.fetch(:minute_bucket)).to include(
        granularity_seconds: 60,
        window_minutes: 2,
        max_window_minutes: 1440
      )
      expect(payload.dig(:hosts, 0, :recent_samples)).to eq([])
      buckets = payload.dig(:hosts, 0, :minute_buckets)
      expect(buckets.map { |bucket| bucket[:minute] }).to eq(
        [
          "2026-07-31T12:29:00Z",
          "2026-07-31T12:30:00Z"
        ]
      )
      expect(buckets.last).to include(
        sample_count: 1,
        cpu_used_percent: { avg: 40.0, max: 40.0 },
        memory_used_percent: { avg: 50.0, max: 50.0 },
        data_root_used_percent: { avg: 60.0, max: 60.0 },
        cpu_pressure_some: { avg: 7.0, max: 7.0 },
        io_pressure_some: { avg: 8.0, max: 8.0 }
      )
    end
  end

  it "redacts secrets from nested worker health metrics" do
    secret = "ghp_recognizableWorkerHealthSecret123456"
    InstanceVersion.create!(
      hostname: "syrus-worker-secret",
      role: "worker",
      version: "abc123",
      started_at: 5.minutes.ago,
      last_heartbeat_at: 10.seconds.ago
    )
    WorkerHostHealthSample.create!(
      hostname: "syrus-worker-secret",
      role: "worker",
      version: "abc123",
      observed_at: 1.minute.ago,
      raw_metrics: { "probe_command" => "authorization=#{secret}", "nested" => { "output" => secret } }
    )

    response = call_tool(admin_session, "read_worker_health", { hostname: "syrus-worker-secret", sample_limit_per_host: 1 })
    serialized = JSON.generate(payload_for(response))

    expect(serialized).to include(CommandRedactor::REDACTED)
    expect(serialized).not_to include(secret)
  end

  def solid_queue_job(class_name:, queue_name:)
    SolidQueue::Job.create!(
      class_name: class_name,
      queue_name: queue_name,
      priority: 0,
      arguments: { "arguments" => [] },
      created_at: Time.current,
      updated_at: Time.current
    )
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

  RSpec::Matchers.define :include_failed_execution_job_id_in_query do
    match do |queries|
      queries.any? do |sql|
        normalized = sql.squish.downcase
        normalized.include?("from \"solid_queue_failed_executions\"") &&
          normalized.match?(/\bjob_id\b.*\bin\s*\(\s*(?:\?|\d|'|")/)
      end
    end
  end
end
