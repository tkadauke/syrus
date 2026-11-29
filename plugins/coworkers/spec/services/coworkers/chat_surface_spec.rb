require "rails_helper"

RSpec.describe "Coworker chat surface" do
  include ActiveJob::TestHelper

  let(:owner) { Factories.user(admin: true) }
  let(:repository) { Factories.repository(user: owner) }
  let(:coworker) do
    Coworkers::Coworker.create!(
      owner_user: owner, name: "Maya", handle: "maya",
      workspace_repo: repository.remote_url
    )
  end
  let(:chat) { ChatSession.create!(user: owner, repository: repository, title: "Maya") }
  let(:scope) { Syrus::EffectScope.new(label: "coworker surface spec") }

  before do
    Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")
    Coworkers::ChatExtension.install_into(scope)
    PluginRecord.find_by!(name: "coworkers").update!(enabled: false)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    surface_provider = Syrus::Plugin::CapabilityProvider.new(
      plugin_name: "coworkers", family: :surface, capability: :filter_chips,
      provider_name: "Coworkers::Surface", key: nil, priority: 0
    )
    allow(Syrus::PluginRegistry).to receive(:capability_providers).and_call_original
    allow(Syrus::PluginRegistry).to receive(:capability_providers)
      .with(:surface, :filter_chips).and_return([ surface_provider ])
    assigned_coworker = coworker
    chat.define_singleton_method(:coworker) { assigned_coworker }
    Filters.subject(:chat_message)
    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions).and_call_original
    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions).with(:turn_lifecycles)
      .and_return([ Coworkers::ChatTurnLifecycle ])
  end

  after { scope.dispose }

  def names(tier: :essential)
    McpToolRegistry.tools_for_context(McpToolContext.from_chat_session(chat.reload), tier: tier)
      .map { |tool| McpToolRegistry.tool_name_for(tool) }
  end

  def coworker_tool(name, tier: :essential)
    Mcp::Sidecar.chat_tools(chat.reload, tier: tier)
      .find { |tool| McpToolRegistry.tool_name_for(tool) == name }
  end

  def response_payload(response)
    JSON.parse(response.content.first.fetch(:text))
  end

  def allow_tool(tool_class, resource_scope: {})
    descriptor = McpToolRegistry.entries(surface: :coworker).find { |entry| entry.tool == tool_class }.descriptor
    PermissionRule.create!(
      owner_user: owner, created_by_user: owner, updated_by_user: owner,
      subject_selector_type: "agent", subject_selector_id: coworker.id.to_s,
      subject_role_keys: [], capability: descriptor.capability, operation: descriptor.operation,
      resource_type: descriptor.resource_scope.type.to_s, resource_scope:, constraints: {},
      policy: "allow", policy_layer: "agent", source: "operator", provenance: {}
    )
  end

  it "gives an admin-owned coworker admin tools but never coding or local checkout tools" do
    coworker.grants.create!(capability: "syrus.read_jobs", approval_policy: "auto")

    expect(names).to include("list_jobs", "search_jobs", "read_job", "propose_job", "propose_epic_with_jobs")
    # Admin tools follow `user.admin?`; checkout-bound tools need a checkout.
    expect(names).to include("admin_overview", "force_fail_job")
    expect(names).not_to include("run_command", "write_file", "submit_coding_changes")
  end

  it "lets a coworker drive runtime sessions directly when Runtime Sessions are enabled" do
    enable_coding_mode!

    expect(names).to include("runtime_start", "runtime_status", "runtime_input", "runtime_stop")
  end

  it "finishes a turn with a clear confinement outcome when no capable worker is available" do
    message = chat.messages.create!(role: "user", content: { "text" => "Inspect production" })
    allow(Coworkers::PrivilegedGrantGate).to receive(:turn_admission).with(coworker)
      .and_return(outcome: "confinement_unavailable")

    ChatTurnJob.perform_now(chat.id, message.id)

    expect(chat.reload).not_to be_turn_in_flight
    expect(chat.messages.last.content).to include(
      "agent_outcome" => "confinement_unavailable",
      "text" => I18n.t("coworkers.confinement_unavailable", locale: owner.locale)
    )
  end

  it "requeues a privileged turn onto a capable worker's affinity queue" do
    message = chat.messages.create!(role: "user", content: { "text" => "Inspect production" })
    allow(Coworkers::PrivilegedGrantGate).to receive(:turn_admission).with(coworker)
      .and_return(queue: "resume-confined-worker")

    expect { ChatTurnJob.perform_now(chat.id, message.id) }
      .to have_enqueued_job(ChatTurnJob).with(chat.id, message.id).on_queue("resume-confined-worker")
    expect(chat.reload).to be_turn_in_flight
  end

  it "advertises eligible tools independently of legacy grants and keeps discovery ungated" do
    entries = McpToolRegistry.entries(surface: :coworker)
    expect(entries).to all(have_attributes(capability: be_present))

    expect(names).to include("list_jobs", "read_job", "approve_job", "close_job")
    expect(names(tier: :deferred)).to include(
      "list_job_workflows", "read_workflow", "read_run_transcript", "send_chat_message"
    )

    coworker.grants.delete_all
    expect(names(tier: :deferred)).to include("discover_coworker_capabilities")
  end

  it "inspects a readable Job's failed Workflow and pages through its Run transcript" do
    allow_tool(Mcp::Tools::ReadRunTranscriptTool)
    job = Factories.job(repository: repository)
    workflow = job.latest_workflow
    run = job.initial_run
    workflow.update_columns(state: "failed", finished_at: Time.current)
    run.update_columns(state: "failed", agent_outcome: "failure", finished_at: Time.current)
    run.job_logs.create!(sequence: 0, kind: "stdout", chunk: "first diagnostic")
    run.job_logs.create!(sequence: 1, kind: "stderr", chunk: "second diagnostic")
    context = { chat_session: chat, agent_actor: coworker }

    workflows = response_payload(coworker_tool("list_job_workflows", tier: :deferred).call(
      job_id: job.id, server_context: context
    ))
    inspected = response_payload(coworker_tool("read_workflow", tier: :deferred).call(
      workflow_id: workflow.id, server_context: context
    ))
    first_page = response_payload(coworker_tool("read_run_transcript", tier: :deferred).call(
      run_id: run.id, page: 1, per: 1, server_context: context
    ))
    second_page = response_payload(coworker_tool("read_run_transcript", tier: :deferred).call(
      run_id: run.id, page: 2, per: 1, server_context: context
    ))

    expect(workflows.fetch("workflows").map { |entry| entry.fetch("id") }).to include(workflow.id)
    expect(inspected.dig("workflow", "steps").flat_map { |step| step.fetch("runs") }.map { |entry| entry.fetch("id") })
      .to include(run.id)
    expect(first_page).to include("run_id" => run.id, "page" => 1, "total_pages" => 2)
    expect(first_page.fetch("chunks").sole.fetch("chunk")).to eq("first diagnostic")
    expect(second_page.fetch("chunks").sole.fetch("chunk")).to eq("second diagnostic")
  end

  it "exposes both proposal tools without treating a legacy grant as authority" do
    expect(names).to include("propose_job", "propose_epic_with_jobs")

    coworker.grants.create!(capability: "syrus.propose_job", approval_policy: "auto")

    expect(names).to include("propose_job", "propose_epic_with_jobs")
    expect(names).to include("list_proposals", "delete_proposal")
    expect(names).not_to include("confirm_proposal")
  end

  it "creates ordinary pending Job proposal cards with coworker provenance" do
    allow_tool(Mcp::Tools::ProposeJobTool)

    response = coworker_tool("propose_job").call(
      repo: repository.slug,
      title: "Improve release notes",
      description: "Make the release summary clearer.",
      planned_execution: { capabilities: { os: [ "linux" ] } },
      server_context: { chat_session: chat }
    )

    expect(response).not_to be_error
    proposal = chat.proposals.find_by!(slug: response_payload(response).fetch("slug"))
    expect(proposal).to have_attributes(chat_session: chat, proposer: coworker, state: "proposed")
    expect(response_payload(response).fetch("proposer")).to eq(
      "type" => "coworker", "id" => coworker.id, "label" => "Maya", "handle" => "maya"
    )
    expect(App::ChatMessagePayload.proposal(proposal, chat_session: chat, repository: repository).fetch(:proposer)).to eq(
      type: "coworker", id: coworker.id, label: "Maya", handle: "maya"
    )
    expect(proposal.messages).to contain_exactly(have_attributes(role: "assistant"))
    expect(Job.where(issue_title: "Improve release notes")).to be_empty
    expect(chat.pending_actions.where(action: "coworker_tool_call")).to be_empty
  end

  it "autonomously files a Job with coworker ownership under the repository rule" do
    coworker.permission_rules.update!(
      capability: "coworker.jobs.propose", approval_policy: "auto", scope: repository.id, actor: owner, constraints: { "mode" => "enabled" }
    )

    response = coworker_tool("propose_job").call(
      repo: repository.slug,
      title: "Improve release notes autonomously",
      description: "Make the release summary clearer.",
      planned_execution: { capabilities: { os: [ "linux" ] } },
      server_context: { chat_session: chat }
    )

    expect(response).not_to be_error
    payload = response_payload(response)
    job = Job.find(payload.fetch("job_id"))
    expect(job).to have_attributes(filed_by_coworker_id: coworker.id, issue_title: "Improve release notes autonomously")
    expect(chat.proposals.find_by!(slug: payload.fetch("slug"))).to be_confirmed
    expect(Permissions::CoworkerAudit.events_for(coworker).last.params).to include(
      "job_id" => job.id, "autonomous_action" => "propose_job"
    )
  end

  # The autonomy gate authorized filing against the chat's repository, but
  # propose_job files into its repo: argument -- any repository the owner can
  # write to. A rule scoped to one repository let the coworker file into
  # another without confirmation, charged to the first one's budget (F164).
  it "does not file autonomously into a repository outside the rule's scope" do
    other = Factories.repository(user: owner, name: "elsewhere-#{SecureRandom.hex(3)}")
    coworker.permission_rules.update!(
      capability: "coworker.jobs.propose", approval_policy: "auto", scope: repository.id, actor: owner, constraints: { "mode" => "enabled" }
    )

    coworker_tool("propose_job").call(
      repo: other.slug,
      title: "File elsewhere autonomously",
      description: "This repository is outside the autonomy rule.",
      planned_execution: { capabilities: { os: [ "linux" ] } },
      server_context: { chat_session: chat }
    )

    expect(Job.where(issue_title: "File elsewhere autonomously")).to be_empty
  end

  it "rolls back autonomous Job filing when coworker ownership cannot be recorded" do
    coworker.permission_rules.update!(
      capability: "coworker.jobs.propose", approval_policy: "auto", scope: repository.id, actor: owner, constraints: { "mode" => "enabled" }
    )
    allow_any_instance_of(Job).to receive(:update!).and_wrap_original do |method, attributes|
      raise ArgumentError, "ownership could not be recorded" if attributes.key?(:filed_by_coworker_id)

      method.call(attributes)
    end

    response = coworker_tool("propose_job").call(
      repo: repository.slug,
      title: "Rollback incomplete filing",
      description: "This Job must not survive without ownership.",
      planned_execution: { capabilities: { os: [ "linux" ] } },
      server_context: { chat_session: chat }
    )

    expect(response).to be_error
    expect(Job.where(issue_title: "Rollback incomplete filing")).to be_empty
    expect(chat.proposals.find_by!(slug: "job-rollback-incomplete-filing")).to be_proposed
  end

  it "submits targeted Job feedback through the shared confirmation and records coworker provenance" do
    allow_tool(Mcp::Tools::SubmitChatFeedbackTool)
    job = Factories.job_record(user: owner, repository: repository, state: "implemented")

    response = coworker_tool("submit_chat_feedback").call(
      job_id: job.id,
      feedback: "Cover the broader retry path before landing.",
      server_context: { chat_session: chat }
    )

    expect(response).not_to be_error
    action = chat.pending_actions.find(response_payload(response).fetch("pending_action_id"))
    expect(action).to have_attributes(action: "submit_chat_feedback", state: "pending", origin: chat)
    expect(action.payload.fetch("feedback_source")).to eq(
      "type" => "coworker",
      "coworker_id" => coworker.id,
      "coworker_handle" => "maya",
      "coworker_name" => "Maya",
      "chat_session_id" => chat.id,
      "agent_provider" => chat.effective_chat_provider
    )
    expect(chat.pending_actions.where(action: "coworker_tool_call")).to be_empty

    expect { action.confirm!(user: owner) }.to have_enqueued_job(RunJob)
    workflow = action.reload.result
    expect(workflow).to have_attributes(job: job, trigger_kind: "chat_feedback")
    expect(workflow.artifact("chat_feedback")).to eq("Cover the broader retry path before landing.")
    expect(workflow.artifact("feedback_source")).to eq(action.payload.fetch("feedback_source"))

    history = App::JobDetailPayload.build(job: job.reload, user: owner).fetch(:feedback_history).sole
    expect(history).to include(
      kind: "chat_feedback",
      body: "Cover the broader retry path before landing.",
      workflow_id: workflow.id,
      feedback_source: action.payload.fetch("feedback_source")
    )
  end

  it "preserves a lifecycle tool's mandatory pending action after permission allows the call" do
    allow_tool(Mcp::Tools::CloseJobTool)
    job = Factories.job(repository: repository)

    response = coworker_tool("close_job").call(
      job_id: job.id, reason: "not_needed", server_context: { chat_session: chat }
    )

    expect(response).not_to be_error
    action = chat.pending_actions.find(response_payload(response).fetch("pending_action_id"))
    expect(action).to have_attributes(action: "close_job", state: "pending", requested_by: "agent")
    expect(action.payload).to include("job_id" => job.id, "closure_reason" => "not_needed")
    expect(job.reload).to be_open
  end

  it "creates an ordinary pending Epic card and child cards with coworker provenance" do
    allow_tool(Mcp::Tools::ProposeEpicWithJobsTool)

    response = coworker_tool("propose_epic_with_jobs").call(
      epic: {
        slug: "release-readiness",
        title: "Release readiness",
        description: "Prepare the release.",
        target_repo: repository.slug
      },
      jobs: [ {
        slug: "prepare-release",
        title: "Prepare release",
        description: "Build the release artifacts.",
        planned_execution: { capabilities: { os: [ "linux" ] } }
      } ],
      server_context: { chat_session: chat }
    )

    expect(response).not_to be_error
    proposal = chat.proposals.find_by!(slug: response_payload(response).fetch("slug"))
    expect(proposal).to have_attributes(chat_session: chat, proposer: coworker, state: "proposed")
    expect(response_payload(response).fetch("proposer")).to eq(
      "type" => "coworker", "id" => coworker.id, "label" => "Maya", "handle" => "maya"
    )
    expect(proposal.child_proposals.sole).to have_attributes(proposer: coworker, state: "proposed")
    expect(proposal.messages).to contain_exactly(have_attributes(role: "assistant"))
    expect(Epic.where(title: "Release readiness")).to be_empty
    expect(Job.where(issue_title: "Prepare release")).to be_empty
    expect(chat.pending_actions.where(action: "coworker_tool_call")).to be_empty

    result = ChatEpicProposalMaterializer.new(user: owner).file!(proposal)
    expect(result.epic).to have_attributes(proposer: coworker)
    expect(result.jobs.sole).to have_attributes(proposer: coworker)
  end

  it "preserves proposal validation and repository visibility for coworkers" do
    allow_tool(Mcp::Tools::ProposeJobTool)
    inaccessible = Factories.repository(user: Factories.user, owner: "private", name: "repo")

    missing_placement = coworker_tool("propose_job").call(
      repo: repository.slug, title: "Unplaced work", description: "Missing placement.",
      server_context: { chat_session: chat }
    )
    inaccessible_target = coworker_tool("propose_job").call(
      repo: inaccessible.slug,
      title: "Private work",
      description: "Must remain invisible.",
      planned_execution: { capabilities: { os: [ "linux" ] } },
      server_context: { chat_session: chat }
    )

    expect(missing_placement).to be_error
    expect(missing_placement.content.first.fetch(:text)).to include("planned_execution.capabilities is required")
    expect(inaccessible_target).to be_error
    expect(inaccessible_target.content.first.fetch(:text)).to include("repository not found")
    expect(chat.proposals).to be_empty
  end

  it "ignores legacy grant policy: propose_job defaults to allow but only creates a pending proposal" do
    coworker.grants.create!(capability: "syrus.propose_job", approval_policy: "confirm")

    response = coworker_tool("propose_job").call(
      repo: repository.slug,
      title: "Confirm first",
      description: "The owner must still confirm this draft.",
      planned_execution: { capabilities: { os: [ "linux" ] } },
      server_context: { chat_session: chat }
    )

    expect(response).not_to be_error
    payload = response_payload(response)
    expect(payload).to include("state" => "proposed", "slug" => "job-confirm-first")
    expect(payload).not_to have_key("approval_policy")
    expect(chat.pending_actions.where(action: "coworker_tool_call")).to be_empty
    # The draft stays pending: no Job exists until an operator confirms it.
    expect(chat.proposals.map(&:state)).to eq([ "proposed" ])
    expect(Job.count).to eq(0)
  end

  # Drafting a proposal only creates the owner's confirmation card, which is
  # the decision that creates real work, so a deny rule cannot block it.
  it "drafts a proposal for the owner to confirm even under an explicit deny rule" do
    descriptor = McpToolRegistry.entries(surface: :coworker).find { |entry| entry.tool == Mcp::Tools::ProposeJobTool }.descriptor
    PermissionRule.create!(
      owner_user: owner, created_by_user: owner, updated_by_user: owner,
      subject_selector_type: "agent", subject_selector_id: coworker.id.to_s,
      subject_role_keys: [], capability: descriptor.capability, operation: descriptor.operation,
      resource_type: descriptor.resource_scope.type.to_s, resource_scope: {}, constraints: {},
      policy: "deny", policy_layer: "agent", source: "operator", provenance: {}
    )

    response = coworker_tool("propose_job").call(
      repo: repository.slug, title: "Drafted", description: "The owner decides on the card.",
      planned_execution: { capabilities: { os: [ "linux" ] } }, server_context: { chat_session: chat }
    )

    expect(response).not_to be_error
    expect(chat.proposals.count).to eq(1)
  end

  it "uses descriptor defaults for read-only core tools despite legacy policy changes" do
    grant = coworker.grants.create!(capability: "syrus.read_jobs", approval_policy: "confirm")

    confirmed = coworker_tool("list_jobs").call(server_context: { chat_session: chat })
    expect(response_payload(confirmed)).to have_key("jobs")

    grant.update!(approval_policy: "queue")
    queued = coworker_tool("list_jobs").call(server_context: { chat_session: chat })
    expect(response_payload(queued)).to have_key("jobs")

    grant.update!(approval_policy: "auto")
    expect(coworker_tool("list_jobs").call(server_context: { chat_session: chat })).not_to be_error

    grant.destroy!
    expect(names).to include("list_jobs")
  end

  it "applies every policy and replays confirmed plugin calls exactly once" do
    PluginRecord.find_by!(name: "coworkers").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    allow(Coworkers::MessageCoworkerTool).to receive(:call)
      .and_return(Mcp::Tools.success(delivered: true, receipt: "stored result"))

    arguments = { handle: "gilfoyle", text: "Hello from the stored call" }
    message = coworker_tool("message_coworker").call(**arguments, server_context: { chat_session: chat })
    schedule = coworker_tool("manage_coworker_schedule").call(action: "list", server_context: { chat_session: chat })
    expect(response_payload(message)).to include("approval_policy" => "queue")
    expect(response_payload(schedule)).to include("approval_policy" => "queue")
    expect(Coworkers::MessageCoworkerTool).not_to have_received(:call)

    action = chat.pending_actions.find(response_payload(message).fetch("pending_action_id"))
    expect(action.subject).to eq(coworker)
    operation = action.authorization_items.find_by!(kind: "operation")
    decision = Permissions::CoworkerAuthorizationDecision.new(request: action, item: operation, user: owner)
      .call(decision: "approved")
    expect(decision.execution_enqueued).to be(true)
    clear_enqueued_jobs
    expect { action.execute_confirmation!(raise_on_error: true) }
      .to change { chat.messages.where(role: "system").count }.by(1)
      .and have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer)).once
    expect(Coworkers::MessageCoworkerTool).to have_received(:call)
      .with(**arguments, server_context: include(chat_session: chat)).once
    expect(action.reload.payload.fetch("tool_result")).to include("stored result")
    expect(chat.messages.where(role: "system").order(:id).last.content.fetch("text"))
      .to include("Coworker tool approved and executed", "stored result")
    repeated = Permissions::CoworkerAuthorizationDecision.new(request: action, item: operation, user: owner)
      .call(decision: "approved")
    expect(repeated.execution_enqueued).to be(false)
    expect(Coworkers::MessageCoworkerTool).to have_received(:call).once

    retried = coworker_tool("message_coworker").call(**arguments, server_context: { chat_session: chat })
    expect(response_payload(retried)).to include("delivered" => true, "receipt" => "stored result")

    other_arguments = arguments.merge(text: "A different message")
    queued = coworker_tool("message_coworker").call(**other_arguments, server_context: { chat_session: chat })
    expect(response_payload(queued)).to include("approval_policy" => "queue")
    expect(chat.pending_actions.last.payload).to include("approval_inbox" => true, "arguments" => other_arguments.stringify_keys)
    expect(Coworkers::MessageCoworkerTool).to have_received(:call).once

    expect(Mcp::Sidecar.chat_tool_names(chat.reload, tier: :essential)).to include("message_coworker")
  end

  it "applies ask, allow, and deny policies to one-off runs with main and side chat parity" do
    PluginRecord.find_by!(name: "coworkers").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    side_chat = ChatSession.create!(user: owner, repository:, title: "Maya side")
    Coworkers::Chat.create!(coworker:, chat_session: side_chat, role: "side")
    allow(Syrus::Host::WorkLauncher).to receive(:start!)

    [ chat, side_chat ].each do |destination|
      expect(Mcp::Sidecar.chat_tool_names(destination, tier: :essential)).to include("run_coworker_job")
    end

    run_tool = coworker_tool("run_coworker_job")
    asked = run_tool.call(prompt: "Ask first", server_context: { chat_session: chat })
    expect(response_payload(asked)).to include("approval_policy" => "queue")
    expect(chat.pending_actions.last).to be_authorization_request
    expect(Job.where(kind: "coworker_task")).to be_empty

    coworker.permission_rules.update!(capability: "coworker.run_job", approval_policy: "auto", actor: owner)
    allowed = run_tool.call(prompt: "Run now", server_context: { chat_session: chat })
    expect(response_payload(allowed)).to include("chat_session_id" => chat.id)
    expect(Job.where(kind: "coworker_task").count).to eq(1)

    coworker.permission_rules.update!(capability: "coworker.run_job", approval_policy: "off", actor: owner)
    denied = run_tool.call(prompt: "Do not run", server_context: { chat_session: side_chat })
    expect(response_payload(denied)).to include(
      "approval_policy" => "queue",
      "message" => "Waiting for the owner to decide the required permissions."
    )
    expect(side_chat.pending_actions.last).to be_authorization_request
    expect(Job.where(kind: "coworker_task").count).to eq(1)
  end

  it "advertises workspace tools without treating legacy grants as authority" do
    PluginRecord.find_by!(name: "coworkers").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    allow(Coworkers::WorkspaceFileTools::Write).to receive(:call)
      .and_return(Mcp::Tools.success(path: "notes.txt"))
    arguments = { path: "notes.txt", content: "Remember this" }

    expect(Mcp::Sidecar.chat_tool_names(chat, tier: :essential)).to include("write_coworker_file")
    grant = coworker.grants.create!(capability: "workspace.files", approval_policy: "confirm")
    expect(Mcp::Sidecar.chat_tool_names(chat.reload, tier: :essential)).to include(
      "write_coworker_file", "edit_coworker_file", "move_coworker_file", "delete_coworker_file"
    )
    expect(response_payload(coworker_tool("write_coworker_file").call(**arguments, server_context: { chat_session: chat })))
      .to include("path" => "notes.txt")
    grant.update!(approval_policy: "queue")
    expect(response_payload(coworker_tool("write_coworker_file").call(**arguments, server_context: { chat_session: chat })))
      .to include("path" => "notes.txt")
    grant.update!(approval_policy: "auto")
    expect(response_payload(coworker_tool("write_coworker_file").call(**arguments, server_context: { chat_session: chat })))
      .to include("path" => "notes.txt")
    expect(Coworkers::WorkspaceFileTools::Write).to have_received(:call).exactly(3).times
    grant.destroy!
    expect(Mcp::Sidecar.chat_tool_names(chat.reload, tier: :essential)).to include("write_coworker_file")
  end

  it "requires confirmation for protected workspace paths even with automatic file access" do
    PluginRecord.find_by!(name: "coworkers").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    coworker.permission_rules.update!(capability: "workspace.files", approval_policy: "auto", actor: owner,
      constraints: { "confirm_paths" => [ "./SOUL.md" ] })

    response = coworker_tool("write_coworker_file").call(
      path: "memory/../SOUL.md", content: "changed", server_context: { chat_session: chat }
    )

    expect(response_payload(response)).to include("approval_policy" => "queue")
    expect(chat.pending_actions.last).to have_attributes(action: "coworker_tool_call", state: "pending")
    expect(chat.pending_actions.last.payload).to include("approval_policy" => "queue")
  end

  it "offers interactive-only tools only for an interactive turn" do
    coworker.grants.create!(capability: "chat.message_owner", approval_policy: "auto")
    expect(names).not_to include("ask_user_question", "suggest_next_step")

    message = chat.messages.create!(role: "user", content: { "text" => "Hello" })
    chat.update_columns(current_turn_message_id: message.id, turn_in_flight: true)

    expect(names).to include("ask_user_question", "suggest_next_step")
  end

  it "scopes chat discovery and uses one permanent grant for another coworker's listing and transcript" do
    AppSetting.current.update!(permissions_enforced: true)
    expect(Permissions::Enforcement).to be_enforced
    owner_chat = ChatSession.create!(user: owner, title: "Owner chat")
    other_coworker = Coworkers::Coworker.create!(
      owner_user: owner, name: "Robin", handle: "robin-chat-reader",
      workspace_repo: repository.remote_url
    )
    other_coworker_chat = ChatSession.create!(user: owner, title: "Robin")
    Coworkers::Chat.create!(coworker: other_coworker, chat_session: other_coworker_chat, role: "main")
    other_coworker_side_chat = ChatSession.create!(user: owner, title: "Robin side", mode: "coding")
    Coworkers::Chat.create!(coworker: other_coworker, chat_session: other_coworker_side_chat, role: "side")
    other_coworker_chat.messages.create!(role: "user", content: { "text" => "Robin transcript" })
    third_coworker = Coworkers::Coworker.create!(
      owner_user: owner, name: "Sam", handle: "sam-chat-reader",
      workspace_repo: repository.remote_url
    )
    third_coworker_chat = ChatSession.create!(user: owner, title: "Sam")
    Coworkers::Chat.create!(coworker: third_coworker, chat_session: third_coworker_chat, role: "main")
    other_user = Factories.user
    owner_accessible_chat = ChatSession.create!(user: other_user, title: "Shared with owner")
    ChatShare.create!(chat_session: owner_accessible_chat, target: owner, shared_by_user: other_user)
    inaccessible_chat = ChatSession.create!(user: other_user, title: "Other user private")

    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions).with(:identity_providers)
      .and_return([ Coworkers::ChatIdentityProvider ])

    context = { chat_session: chat }
    list_chats = coworker_tool("list_chats", tier: :deferred)
    read_messages = coworker_tool("read_chat_messages", tier: :deferred)
    own = response_payload(list_chats.call(server_context: context))
    expect(own).to include("scope" => "Maya")
    expect(own.fetch("chats").pluck("id")).to contain_exactly(chat.id)

    server = MCP::Server.new(name: "coworker-chat-spec", tools: [ Mcp::Tools::ListChatsTool ], server_context: context)
    raw_denied = server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call",
      params: { name: "list_chats", arguments: { scope: "Robin" } } }.to_json)
    denied = JSON.parse(JSON.parse(raw_denied).dig("result", "content", 0, "text"))
    expect(denied).to include("approval_policy" => "queue")
    transcript_denied = response_payload(Mcp::Tools::ReadChatMessagesTool.call(
      server_context: context, chat_session_id: other_coworker_chat.id
    ))
    expect(transcript_denied).to include("approval_policy" => "queue")
    expect(chat.pending_actions.order(:id).last.payload.fetch("arguments"))
      .to eq("chat_session_id" => other_coworker_chat.id)

    # Both tools deliberately share one operation identifier, so this durable
    # rule authorizes discovery and the transcript exposed by that discovery.
    allow_tool(Mcp::Tools::ListChatsTool, resource_scope: { "scope" => "coworker:#{other_coworker.id}" })
    first_page = response_payload(list_chats.call(
      server_context: context, scope: "robin", mode: "planning", page: 1, per_page: 1
    ))
    expect(first_page).to include("scope" => "Robin")
    expect(first_page.fetch("chats").pluck("id")).to eq([ other_coworker_chat.id ])
    expect(first_page.fetch("pagination")).to include("total_count" => 1, "page" => 1, "per_page" => 1)

    transcript = response_payload(read_messages.call(
      server_context: context, chat_session_id: other_coworker_chat.id
    ))
    expect(transcript.fetch("messages").first.dig("content", "text")).to eq("Robin transcript")
    owner_denied = response_payload(Mcp::Tools::ReadChatMessagesTool.call(
      server_context: context, chat_session_id: owner_chat.id
    ))
    shared_denied = response_payload(Mcp::Tools::ReadChatMessagesTool.call(
      server_context: context, chat_session_id: owner_accessible_chat.id
    ))
    other_coworker_denied = response_payload(Mcp::Tools::ReadChatMessagesTool.call(
      server_context: context, chat_session_id: third_coworker_chat.id
    ))
    expect(owner_denied).to include("approval_policy" => "queue")
    expect(shared_denied).to include("approval_policy" => "queue")
    expect(other_coworker_denied).to include("approval_policy" => "queue")

    allow_tool(Mcp::Tools::ListChatsTool, resource_scope: { "scope" => "global" })
    global = response_payload(list_chats.call(server_context: context, scope: "global"))
    expect(global.fetch("chats").pluck("id")).to include(owner_chat.id, owner_accessible_chat.id)
    expect(global.fetch("chats").pluck("id")).not_to include(chat.id, other_coworker_chat.id, other_coworker_side_chat.id)

    Mcp::Tools::AuthorizationSupport.with_server_context(context) do
      expect(Mcp::Tools::SearchChatsTool.send(:searchable_chat_session_ids))
        .to match_array([ chat.id ])
    end

    expect(Mcp::Tools::ReadChatMessagesTool.call(server_context: context, chat_session_id: inaccessible_chat.id)).to be_error
    expect(names(tier: :deferred)).to include("send_chat_message")
  end

  it "filters agent chat search by coworker and returns the coworker name" do
    SearchRecord.connection.execute("DROP TABLE IF EXISTS chat_message_fts")
    SearchRecord.connection.execute(<<~SQL)
      CREATE VIRTUAL TABLE chat_message_fts
      USING fts5(content, user_id UNINDEXED, chat_session_id UNINDEXED, chat_message_id UNINDEXED, role UNINDEXED, created_at UNINDEXED, tokenize = 'porter unicode61')
    SQL
    SearchRecord.connection.execute("CREATE TABLE IF NOT EXISTS chat_search_metadata (key TEXT PRIMARY KEY, value TEXT)")
    coworker.grants.create!(capability: "chats.read_shared", approval_policy: "auto")
    allow_tool(Mcp::Tools::SearchChatsTool)
    Syrus::PluginRegistry.register_direct(:chat_identity_provider, Coworkers::ChatIdentityProvider)
    indexed = chat.messages.create!(role: "user", content: { "text" => "calendar needle" })
    ChatMessageSearchIndex.insert(indexed)
    context = { chat_session: chat }

    response = Mcp::Tools::SearchChatsTool.call(server_context: context, query: "calendar", coworker_id: coworker.id)
    result = JSON.parse(response.content.first[:text]).fetch("results").first

    expect(result).to include("chat_session_id" => chat.id, "coworker_name" => "Maya")
  end

  it "runs interactive question and suggestion helpers without grant-policy approval" do
    message = chat.messages.create!(role: "user", content: { "text" => "Hello" })
    chat.update_columns(current_turn_message_id: message.id, turn_in_flight: true)
    context = { chat_session: chat, current_message: message }
    questions = [ { question: "Proceed?" } ]

    coworker.grants.create!(capability: "chat.message_owner", approval_policy: "confirm")
    question_tool = coworker_tool("ask_user_question")
    suggestion_tool = coworker_tool("suggest_next_step")
    helper_entries = McpToolRegistry.entries(surface: :coworker).select do |entry|
      entry.tool.in?([ question_tool, suggestion_tool ])
    end

    expect(helper_entries).to all(have_attributes(mutation: true, read_only?: false, interactive_only: true))

    question_response = nil
    expect { question_response = question_tool.call(server_context: context, questions: questions) }
      .to change(chat.agent_questions, :count).by(1)
    expect(response_payload(question_response)).to include("question_id" => chat.agent_questions.last.id)
    expect(chat.pending_actions.where(action: "coworker_tool_call")).to be_empty

    response = suggestion_tool.call(server_context: context, text: "Draft the follow-up")

    expect(response_payload(response)).to include("suggested_next_step" => "Draft the follow-up")
    expect(chat.pending_actions.where(action: "coworker_tool_call")).to be_empty
    expect(chat.reload.suggested_next_step).to eq("Draft the follow-up")

    chat.messages.create!(role: "assistant", content: { "text" => "Done" })
    expect(chat.reload.suggested_next_step).to eq("Draft the follow-up")

    chat.messages.create!(role: "user", content: { "text" => "Draft the follow-up" })
    expect(chat.reload.suggested_next_step).to be_nil
  end

  it "registers ordinary memory tools while leaving mutations gated without a grant" do
    allow(AgentMemory).to receive(:enabled?).and_return(true)

    essential_names = Mcp::Sidecar.chat_tool_names(chat, tier: :essential)
    expect(essential_names).to include("read_memory")
    deferred_names = Mcp::Sidecar.chat_tool_names(chat, tier: :deferred)
    expect(deferred_names).to include("search_memories", "list_memories")
    expect(essential_names + deferred_names).to include(
      "write_memory", "delete_memory", "publish_memory", "unpublish_memory"
    )
    expect(essential_names + deferred_names).not_to include("update_memory")

    report = Coworkers::ToolDefaultPolicyReport.new(chat_session: chat)
    mutations = %w[write_memory delete_memory publish_memory unpublish_memory]
    expect(report.grouped.fetch(:ask).map(&:tool)).to include(*mutations)
  end

  it "gives memory reads exactly the owner's visibility across repositories and scopes" do
    other_repository = Factories.repository(user: owner)
    inaccessible_repository = Factories.repository(user: Factories.user)
    other_user = Factories.user
    owner_global = AgentMemory::Entry.create!(user: owner, kind: "user_pref", scope: "global", content: "owner global needle")
    owner_instance = AgentMemory::Entry.create!(user: owner, kind: "reference", scope: "instance", content: "owner instance needle")
    owner_team = AgentMemory::Entry.create!(user: owner, kind: "reference", scope: "team", scope_id: 123, content: "owner team needle")
    owner_repository = AgentMemory::Entry.create!(user: owner, kind: "project_fact", scope: "repository", scope_id: other_repository.id, content: "owner repository needle")
    published_repository = AgentMemory::Entry.create!(user: other_user, kind: "reference", scope: "repository", scope_id: other_repository.id, content: "published repository needle", published: true)
    unpublished_repository = AgentMemory::Entry.create!(user: other_user, kind: "reference", scope: "repository", scope_id: other_repository.id, content: "unpublished repository needle")
    private_other_user = AgentMemory::Entry.create!(user: other_user, kind: "user_pref", scope: "global", content: "private other user needle")
    inaccessible_published = AgentMemory::Entry.create!(user: other_user, kind: "reference", scope: "repository", scope_id: inaccessible_repository.id, content: "inaccessible published needle", published: true)
    context = { chat_session: chat }

    list_response = AgentMemory::Tools::ListMemoriesTool.call(server_context: context, limit: 100)
    listed_ids = JSON.parse(list_response.content.first[:text]).fetch("memories").pluck("id")
    expect(listed_ids).to include(owner_global.id, owner_instance.id, owner_repository.id, published_repository.id)
    expect(listed_ids).not_to include(owner_team.id, unpublished_repository.id, private_other_user.id, inaccessible_published.id)

    search_response = AgentMemory::Tools::SearchMemoriesTool.call(query: "needle", server_context: context, limit: 50)
    searched_ids = JSON.parse(search_response.content.first[:text]).fetch("memories").pluck("id")
    expect(searched_ids).to match_array(listed_ids)

    expect(AgentMemory::Tools::ReadMemoryTool.call(id: owner_repository.id, server_context: context)).not_to be_error
    expect(AgentMemory::Tools::ReadMemoryTool.call(id: published_repository.id, server_context: context)).not_to be_error
    expect(AgentMemory::Tools::ReadMemoryTool.call(id: owner_team.id, server_context: context)).to be_error
    expect(AgentMemory::Tools::ReadMemoryTool.call(id: unpublished_repository.id, server_context: context)).to be_error
    expect(AgentMemory::Tools::ReadMemoryTool.call(id: private_other_user.id, server_context: context)).to be_error
    expect(AgentMemory::Tools::ReadMemoryTool.call(id: inaccessible_published.id, server_context: context)).to be_error
  end

  it "offers coworker messaging for unified dispatch without a legacy grant" do
    PluginRecord.find_by!(name: "coworkers").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!

    expect(Mcp::Sidecar.chat_tool_names(chat, tier: :essential)).to include("message_coworker")

    coworker.grants.create!(capability: "coworker.message", approval_policy: "auto")

    expect(Mcp::Sidecar.chat_tool_names(chat.reload, tier: :essential)).to include("message_coworker")
  end

  it "offers all workspace mutations on eligible coworker turns" do
    PluginRecord.find_by!(name: "coworkers").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    tool_names = %w[write_coworker_file edit_coworker_file move_coworker_file delete_coworker_file]

    expect(Mcp::Sidecar.chat_tool_names(chat, tier: :essential)).to include(*tool_names)
    coworker.grants.create!(capability: "workspace.files", approval_policy: "auto")

    expect(Mcp::Sidecar.chat_tool_names(chat.reload, tier: :essential)).to include(*tool_names)
  end

  it "turns revoked workspace grants into provider-native denials" do
    coworker.permission_rules.update!(capability: "workspace.files", approval_policy: "auto", actor: owner)
    coworker.permission_rules.update!(capability: "workspace.shell", approval_policy: "auto", actor: owner)
    claude = ChatProviders::Claude.new(chat: chat)

    expect(claude.send(:disallowed_tools)).to include(*ChatProviders::Claude::COWORKER_FILE_TOOLS)
    expect(claude.send(:disallowed_tools)).not_to include("Bash")
    coworker.permission_rules.update!(capability: "workspace.shell", approval_policy: "off", actor: owner)
    expect(claude.send(:disallowed_tools)).to include("Bash")
    coworker.permission_rules.update!(capability: "workspace.files", approval_policy: "off", actor: owner)
    expect(claude.send(:disallowed_tools)).to include(*ChatProviders::Claude::COWORKER_FILE_TOOLS)

    codex = ChatProviders::Codex.new(chat: chat)
    expect { codex.send(:require_full_coworker_workspace_access!) }
      .to raise_error(ArgumentError, /cannot safely run/)
  end

  it "uses the coworker chat branch lifecycle and withholds owner invocation credentials" do
    job = ChatTurnJob.new
    job.instance_variable_set(:@chat, chat)
    message = chat.messages.create!(role: "user", content: { "text" => "Hello" })
    job.instance_variable_set(:@user_message, message)
    job.instance_variable_set(:@turn_lifecycle,
      Coworkers::ChatTurnLifecycle.new(chat_session: chat, user_message: message))
    allow(ChatWorkspace).to receive(:ensure_root!).with(chat).and_return(Pathname("/tmp/coworker-root"))
    lifecycle = class_double(Coworkers::ChatWorkspaceLifecycle, applies_to?: true)
    allow(lifecycle).to receive(:prepare!).with(chat_session: chat).and_return(Pathname("/tmp/coworker-chat"))
    allow(lifecycle).to receive(:finalize!).with(chat_session: chat)
    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions).with(:workspace_lifecycles).and_return([ lifecycle ])

    expect(job.send(:ensure_workspace!)).to eq(Pathname("/tmp/coworker-chat"))
    job.send(:finalize_plugin_workspace!)
    expect(lifecycle).to have_received(:finalize!).with(chat_session: chat)
    expect(job.send(:cli_invocation_env, double(provider: "claude"))).to eq({})
    expect(GithubClient).not_to receive(:for)
    yielded = nil
    job.send(:with_git_askpass_env) { |env| yielded = env }
    expect(yielded).to eq("GIT_TERMINAL_PROMPT" => "0")
  end

  # Containment is an operator switch that applies to every chat agent alike,
  # so a coworker chat requests it exactly when the instance has asked for it
  # and not otherwise. Requesting it unconditionally is what took every
  # coworker chat turn down on an instance where the backend plugin was off.
  it "requests no containment when the instance has not opted in" do
    AppSetting.current.update!(contained_chat_execution: "off")
    job = ChatTurnJob.new
    job.instance_variable_set(:@chat, chat)
    job.instance_variable_set(:@agent_chat, chat)

    expect(job.send(:execution_workload_options)).to eq({})
  end

  it "requests containment that tolerates an unavailable backend when preferred" do
    AppSetting.current.update!(contained_chat_execution: "preferred")
    job = ChatTurnJob.new
    job.instance_variable_set(:@chat, chat)
    job.instance_variable_set(:@agent_chat, chat)

    policy = job.send(:execution_workload_options).fetch(:workload_policy)

    expect(policy).to be_a(Execution::ChatWorkloadPolicy)
    expect(policy).not_to be_fail_closed
  end

  it "requests fail-closed containment when required" do
    AppSetting.current.update!(contained_chat_execution: "required")
    job = ChatTurnJob.new
    job.instance_variable_set(:@chat, chat)
    job.instance_variable_set(:@agent_chat, chat)

    policy = job.send(:execution_workload_options).fetch(:workload_policy)

    expect(policy).to be_a(Execution::ChatWorkloadPolicy)
    expect(policy).to be_fail_closed
  end

  it "runs home-branch persistence before releasing the turn lock" do
    message = chat.messages.create!(role: "user", content: { "text" => "Remember this" })
    job = ChatTurnJob.new
    job.instance_variable_set(:@chat, chat)
    job.instance_variable_set(:@user_message, message)
    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions).and_call_original
    job.instance_variable_set(:@turn_completed_successfully, true)
    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions).with(:turn_finalizers).and_return([ Coworkers::HomeBranchPersistence ])
    allow(Coworkers::HomeBranchPersistence).to receive(:after_chat_turn)

    job.send(:finalize_plugin_turns!)

    expect(Coworkers::HomeBranchPersistence).to have_received(:after_chat_turn).with(
      chat_session: chat,
      user_message: message,
      turn_succeeded: true
    )
  end

  it "keeps failed persistence recoverable and posts an actionable error" do
    job = ChatTurnJob.new
    job.instance_variable_set(:@chat, chat)
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    following_provider = class_double(Coworkers::MessageReply)
    allow(following_provider).to receive(:after_chat_turn)
    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions).with(:turn_finalizers)
      .and_return([ Coworkers::HomeBranchPersistence, following_provider ])
    allow(Coworkers::HomeBranchPersistence).to receive(:after_chat_turn).and_raise("push conflict")

    expect { job.send(:finalize_plugin_turns!) }.to change(chat.messages.where(role: "system"), :count).by(1)
    expect(chat.messages.order(:id).last.content.fetch("text")).to include("still recoverable locally", "push conflict")
    expect(following_provider).to have_received(:after_chat_turn)
  end
end
