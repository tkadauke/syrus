require "rails_helper"

RSpec.describe "Coworker background runs" do
  include ActiveJob::TestHelper

  let(:owner) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }
  let(:coworker) do
    Coworkers::Coworker.create!(
      owner_user: owner, name: "Maya", handle: "maya-background",
      workspace_repo: repository.remote_url
    )
  end
  let(:main_chat) { ChatSession.create!(user: owner, repository: repository, title: "Maya") }
  let(:lifecycle) { instance_double(Coworkers::ChatWorkspaceLifecycle, finalize_background!: :merged) }
  let(:job) do
    Job.create!(
      user: owner, repository: repository, kind: "coworker_task", priority: "low",
      origin: "coworkers", origin_id: coworker.id.to_s,
      issue_title: "Review the calendar", issue_body: "Review tomorrow's calendar."
    )
  end

  before do
    PluginRecord.find_or_create_by!(name: "coworkers").update!(enabled: true, disableable: true)
    Coworkers::Chat.create!(coworker: coworker, chat_session: main_chat, role: "main")
    allow(Coworkers::ChatWorkspaceLifecycle).to receive(:new).with(main_chat).and_return(lifecycle)
  end

  after { Syrus::PluginRegistry.reset! }

  # Cross-chat reads and proposals are descriptor-gated; explicit owner rules
  # (allow or ask) sit above those defaults.
  def rule_for(tool_class, policy)
    descriptor = McpToolRegistry.entries(surface: :coworker).find { |entry| entry.tool == tool_class }.descriptor
    PermissionRule.create!(
      owner_user: owner, created_by_user: owner, updated_by_user: owner,
      subject_selector_type: "agent", subject_selector_id: coworker.id.to_s,
      subject_role_keys: [], capability: descriptor.capability, operation: descriptor.operation,
      resource_type: descriptor.resource_scope.type.to_s, resource_scope: {}, constraints: {},
      policy: policy.to_s, policy_layer: "agent", source: "operator", provenance: {}
    )
  end

  def allow_chat_reads
    [ Mcp::Tools::ListChatsTool, Mcp::Tools::SearchChatsTool, Mcp::Tools::ReadChatMessagesTool ].each { |tool| rule_for(tool, :allow) }
  end

  it "builds prepare, agent, post, and close steps on the coworker's home branch" do
    workflow = Coworkers::Workflow.instantiate(job: job)

    expect(workflow.steps.order(:position).pluck(:kind)).to eq(%w[prepare coworker_run post_to_chat auto_close])
    expect(workflow.artifact(WorkflowWorkspace::REQUIRED_BRANCH_ARTIFACT)).to eq("coworkers/maya-background")
  end

  it "leaves confinement routing to turn admission for privileged scheduled runs" do
    task = instance_double(ScheduledTasks::Task, coworker_id: coworker.id, user_id: owner.id, repository: repository,
      user: owner, id: 42, name: "Confined task", prompt: "Inspect production safely.")
    handler = Coworkers::ScheduledTaskFireHandler.new(task)
    allow(WorkUnits::Launcher).to receive(:start!)
    allow(Coworkers::PrivilegedGrantGate).to receive(:confinement_required?).with(coworker).and_return(true)

    created = handler.fire!(now: Time.current)

    expect(created.planned_execution_capabilities).to eq("os" => [ "linux" ])
    expect(created.planned_execution_source).to eq("defaulted")
  end

  it "keeps unprivileged scheduled runs on the ordinary Linux worker pool" do
    task = instance_double(ScheduledTasks::Task, coworker_id: coworker.id, user_id: owner.id, repository: repository,
      user: owner, id: 43, name: "Ordinary task", prompt: "Summarize the workspace.")
    allow(WorkUnits::Launcher).to receive(:start!)
    expect(Coworkers::OperationLock).to receive(:with).with(coworker, wait: 30).and_call_original

    created = Coworkers::ScheduledTaskFireHandler.new(task).fire!(now: Time.current)

    expect(created.planned_execution_capabilities).to eq("os" => [ "linux" ])
    expect(created.planned_execution_source).to eq("defaulted")
  end

  it "runs prepare through a workspace pinned to the coworker's home branch" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    step = workflow.steps.find_by!(kind: "prepare")
    run = step.runs.create!(job: job, trigger_kind: workflow.trigger_kind)
    workspace = instance_double(WorkflowWorkspace, setup: nil, path: Pathname.new(Dir.mktmpdir("coworker-prepare")))
    handler = Steps::Prepare.new(run)
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(WorkerCapabilities).to receive(:environment_fingerprint_metadata).and_return({})

    expect { handler.call }.not_to raise_error
    expect(workspace).to have_received(:setup)
    expect(workflow.reload.artifact(WorkflowWorkspace::REQUIRED_BRANCH_ARTIFACT)).to eq("coworkers/maya-background")
  ensure
    FileUtils.rm_rf(workspace.path) if workspace
  end

  it "uses a coworker mutex without taking the repository mutex" do
    definition = Coworkers::WorkDefinition.new

    expect(definition.lock_keys_for(job: job, member_jobs: [ job ])).to contain_exactly(
      "job:#{job.id}", "coworker:#{coworker.id}"
    )
  end

  it "defers the agent phase while the main chat has a turn in flight" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    unit = instance_double(WorkUnit, workflow: workflow, member_jobs: [ job ])
    step = workflow.steps.find_by!(kind: "coworker_run")
    owner_message = main_chat.messages.create!(role: "user", content: { "text" => "Meanwhile" }, skip_turn_trigger: true)
    main_chat.update!(turn_in_flight: true, current_turn_message_id: owner_message.id)

    blocked = Coworkers::TurnAvailabilityGate.call(unit, step: step)
    expect(blocked).to be_blocked
    expect(blocked.reason).to eq("coworker_turn_in_flight")
    expect(blocked.details).to include("coworker_id" => coworker.id, "chat_session_id" => main_chat.id)

    main_chat.update!(turn_in_flight: false)
    expect(Coworkers::TurnAvailabilityGate.call(unit, step: step)).to be_pass
  end

  it "blocks the agent phase while the coworker is inactive" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    unit = instance_double(WorkUnit, workflow: workflow, member_jobs: [ job ])
    step = workflow.steps.find_by!(kind: "coworker_run")
    coworker.update!(state: "archived")

    blocked = Coworkers::TurnAvailabilityGate.call(unit, step: step)

    expect(blocked).to be_blocked
    expect(blocked.reason).to eq("coworker_inactive")
    expect(blocked.details).to eq("coworker_id" => coworker.id, "state" => "archived")
  end

  it "defers a one-off run against its recorded side chat, not the main chat" do
    side_chat = ChatSession.create!(user: owner, repository:, title: "Maya side")
    Coworkers::Chat.create!(coworker:, chat_session: side_chat, role: "side")
    workflow = Coworkers::Workflow.instantiate(job:, artifacts: {
      Coworkers::BackgroundRunDestination::ARTIFACT => side_chat.id
    })
    unit = instance_double(WorkUnit, workflow:, member_jobs: [ job ])
    step = workflow.steps.find_by!(kind: "coworker_run")
    side_chat.update!(turn_in_flight: true)

    blocked = Coworkers::TurnAvailabilityGate.call(unit, step:)

    expect(blocked).to be_blocked
    expect(blocked.details).to include("chat_session_id" => side_chat.id)
    expect(main_chat.reload).not_to be_turn_in_flight
  end

  it "starts and reuses an attached product runtime through the one-off background run context" do
    enable_coding_mode!
    register_stub_runtime_provider!
    rule_for(Mcp::Tools::RuntimeStartTool, :allow)
    rule_for(Mcp::Tools::RuntimeStatusTool, :allow)
    product_repository = Factories.repository(user: owner, owner: "acme", name: "product")
    unattached_repository = Factories.repository(user: owner, owner: "acme", name: "unattached")
    side_chat = ChatSession.create!(user: owner, repository:, title: "Maya product QA")
    side_chat.chat_attachments.create!(attachable: product_repository)
    Coworkers::Chat.create!(coworker:, chat_session: side_chat, role: "side")
    workflow = Coworkers::Workflow.instantiate(job:, artifacts: {
      Coworkers::BackgroundRunDestination::ARTIFACT => side_chat.id
    })
    run = Run.create!(
      job:, user: owner, step: workflow.steps.find_by!(kind: "coworker_run"),
      trigger_kind: "coworker_run", agent_provider: "codex"
    )
    server_context = { run_id: run.id }
    workspace = Pathname.new(Dir.mktmpdir("coworker-product-runtime"))
    FileUtils.mkdir_p(workspace.join(".git"))
    allow(ChatWorkspace).to receive(:materialize_repository!).with(side_chat, product_repository).and_return(workspace)
    allow(ChatWorkspace).to receive(:repo_path_for).with(side_chat, product_repository).and_return(workspace)
    allow(ChatWorkspace).to receive(:runtime_workspace_path_for).with(side_chat, product_repository, ownership_scope: job).and_return(workspace)
    allow(ChatWorkspace).to receive(:refresh_runtime_source!).with(side_chat, product_repository, ownership_scope: job).and_return(
      workspace_path: workspace.to_s, source_revision: "product-sha",
      source_target_ref: "main", source_target_revision: "product-sha"
    )
    interactive = RuntimeSession.create!(
      repository: product_repository, chat_session: side_chat, workspace_ref: workspace.to_s,
      provider_key: "stub", display_name: "Interactive acceptance", state: "running", primary: true
    )

    by_slug = Mcp::Tools::RuntimeStartTool.call(
      provider: "stub", repository_slug: product_repository.slug, server_context:
    )
    slug_payload = JSON.parse(by_slug.content.first.fetch(:text))
    RuntimeControlLease.acquire!(
      runtime_session: RuntimeSession.find(slug_payload.fetch("id")), owner: "agent",
      owner_ref: "job:#{job.id}", mode: "lifecycle", reason: "revalidate"
    )
    by_id = Mcp::Tools::RuntimeStartTool.call(
      provider: "stub", repository_id: product_repository.id, server_context:
    )
    id_payload = JSON.parse(by_id.content.first.fetch(:text))

    expect(by_slug).not_to be_error
    expect(by_id).not_to be_error, by_id.content.first.fetch(:text)
    status = Mcp::Tools::RuntimeStatusTool.call(session_id: slug_payload.fetch("id"), server_context:)
    expect(id_payload.fetch("id")).to eq(slug_payload.fetch("id"))
    expect(JSON.parse(status.content.first.fetch(:text))).to include(
      "id" => slug_payload.fetch("id"), "state" => "running", "workspace_ref" => workspace.to_s,
      "metadata" => include(
        "source_revision" => "product-sha", "source_target_ref" => "main",
        "source_target_revision" => "product-sha"
      )
    )
    session = RuntimeSession.find(slug_payload.fetch("id"))
    expect(session).to have_attributes(
      chat_session: side_chat, job:, workflow:, run:, repository: product_repository
    )
    expect(session).not_to eq(interactive)
    expect(interactive.reload).to have_attributes(state: "running", display_name: "Interactive acceptance")
    concurrent_job = Job.create!(
      user: owner, repository:, kind: "coworker_task", priority: "low",
      origin: "coworkers", origin_id: coworker.id.to_s,
      issue_title: "Concurrent acceptance", issue_body: "Use an isolated Runtime."
    )
    concurrent_workflow = Coworkers::Workflow.instantiate(job: concurrent_job, artifacts: {
      Coworkers::BackgroundRunDestination::ARTIFACT => side_chat.id
    })
    concurrent_run = Run.create!(
      job: concurrent_job, user: owner, step: concurrent_workflow.steps.find_by!(kind: "coworker_run"),
      trigger_kind: "coworker_run", agent_provider: "codex"
    )
    concurrent_session = RuntimeSession.create!(
      repository: product_repository, chat_session: side_chat, job: concurrent_job,
      workflow: concurrent_workflow, run: concurrent_run, workspace_ref: workspace.to_s,
      provider_key: "stub", display_name: "Concurrent Job", state: "running"
    )
    worker_list = Mcp::Tools::RuntimeListSessionsTool.call(server_context:)
    concurrent_list = Mcp::Tools::RuntimeListSessionsTool.call(server_context: { run_id: concurrent_run.id })
    chat_list = Mcp::Tools::RuntimeListSessionsTool.call(server_context: { chat_session: side_chat })
    expect(JSON.parse(worker_list.content.first.fetch(:text)).fetch("sessions").pluck("id")).to eq([ session.id ])
    expect(JSON.parse(concurrent_list.content.first.fetch(:text)).fetch("sessions").pluck("id")).to eq([ concurrent_session.id ])
    expect(JSON.parse(chat_list.content.first.fetch(:text)).fetch("sessions").pluck("id")).to eq([ interactive.id ])
    expect(side_chat.runtime_sessions.count).to eq(3)
    expect(main_chat.runtime_sessions).to be_empty

    ambiguous = Mcp::Tools::RuntimeStartTool.call(provider: "stub", server_context:)
    unattached = Mcp::Tools::RuntimeStartTool.call(
      provider: "stub", repository_id: unattached_repository.id, server_context:
    )
    expect(ambiguous).to be_error
    expect(ambiguous.content.first.fetch(:text)).to include("multiple repositories are attached")
    expect(unattached).to be_error
    expect(unattached.content.first.fetch(:text)).to include("not attached")
  ensure
    FileUtils.rm_rf(workspace) if workspace
  end

  it "continues a slow attached-product Runtime startup from the same background Job" do
    enable_coding_mode!
    register_stub_runtime_provider!
    rule_for(Mcp::Tools::RuntimeStartTool, :allow)
    rule_for(Mcp::Tools::RuntimeStatusTool, :allow)
    rule_for(Mcp::Tools::RuntimeSnapshotTool, :allow)
    stub_const("RuntimeSessions::Operation::DEFAULT_TIMEOUT", 0.01.seconds)
    product_repository = Factories.repository(user: owner, owner: "acme", name: "slow-product")
    side_chat = ChatSession.create!(user: owner, repository:, title: "Maya slow product QA")
    side_chat.chat_attachments.create!(attachable: product_repository)
    Coworkers::Chat.create!(coworker:, chat_session: side_chat, role: "side")
    workflow = Coworkers::Workflow.instantiate(job:, artifacts: {
      Coworkers::BackgroundRunDestination::ARTIFACT => side_chat.id
    })
    run = Run.create!(
      job:, user: owner, step: workflow.steps.find_by!(kind: "coworker_run"),
      trigger_kind: "coworker_run", agent_provider: "codex"
    )
    server_context = { run_id: run.id }
    workspace = Pathname.new(Dir.mktmpdir("coworker-slow-product-runtime"))
    FileUtils.mkdir_p(workspace.join(".git"))
    allow(ChatWorkspace).to receive(:materialize_repository!).with(side_chat, product_repository).and_return(workspace)
    allow(ChatWorkspace).to receive(:repo_path_for).with(side_chat, product_repository).and_return(workspace)
    allow(ChatWorkspace).to receive(:runtime_workspace_path_for)
      .with(side_chat, product_repository, ownership_scope: job).and_return(workspace)
    allow(ChatWorkspace).to receive(:refresh_runtime_source!)
      .with(side_chat, product_repository, ownership_scope: job).and_return(
        workspace_path: workspace.to_s, source_revision: "slow-product-sha",
        source_target_ref: "main", source_target_revision: "slow-product-sha"
      )
    release = Queue.new
    allow_any_instance_of(stub_runtime_provider_class).to receive(:start_session) do
      release.pop
      { workspace_ref: workspace.to_s, pid: 456, port: 4001 }
    end

    started = Mcp::Tools::RuntimeStartTool.call(
      provider: "stub", repository_slug: product_repository.slug, server_context:
    )
    started_payload = JSON.parse(started.content.first.fetch(:text))

    expect(started).not_to be_error
    expect(started_payload).to include(
      "state" => "starting",
      "operation" => include("kind" => "startup", "state" => "active", "outcome" => "provider_still_running"),
      "next_action" => include(
        "tool" => "runtime_status",
        "arguments" => { "session_id" => started_payload.fetch("id") }
      )
    )

    retry_response = Mcp::Tools::RuntimeStartTool.call(
      provider: "stub", repository_slug: product_repository.slug, server_context:
    )
    expect(retry_response).not_to be_error
    expect(JSON.parse(retry_response.content.first.fetch(:text))).to include("id" => started_payload.fetch("id"))

    release << true
    session = RuntimeSession.find(started_payload.fetch("id"))
    Timeout.timeout(2) { sleep 0.01 until session.reload.state == "running" }

    status = Mcp::Tools::RuntimeStatusTool.call(session_id: session.id, server_context:)
    snapshot = Mcp::Tools::RuntimeSnapshotTool.call(
      session_id: session.id, options: { target: "acceptance" }, server_context:
    )
    expect(status).not_to be_error
    expect(JSON.parse(status.content.first.fetch(:text))).to include(
      "id" => session.id,
      "state" => "running",
      "operation" => include("state" => "completed", "outcome" => "late_succeeded")
    )
    expect(snapshot).not_to be_error
    expect(JSON.parse(snapshot.content.first.fetch(:text))).to eq(
      "snapshot" => true, "options" => { "target" => "acceptance" }
    )
    expect(session).to have_attributes(job:, workflow:, run:, chat_session: side_chat, repository: product_repository)
  ensure
    FileUtils.rm_rf(workspace) if workspace
  end

  it "returns background workspace preparation failures with the origin chat context" do
    enable_coding_mode!
    register_stub_runtime_provider!
    rule_for(Mcp::Tools::RuntimeStartTool, :allow)
    product_repository = Factories.repository(user: owner, owner: "acme", name: "broken-product")
    side_chat = ChatSession.create!(user: owner, repository:, title: "Maya broken QA")
    side_chat.chat_attachments.create!(attachable: product_repository)
    Coworkers::Chat.create!(coworker:, chat_session: side_chat, role: "side")
    workflow = Coworkers::Workflow.instantiate(job:, artifacts: {
      Coworkers::BackgroundRunDestination::ARTIFACT => side_chat.id
    })
    run = Run.create!(job:, user: owner, step: workflow.steps.find_by!(kind: "coworker_run"),
      trigger_kind: "coworker_run", agent_provider: "codex")
    allow(ChatWorkspace).to receive(:materialize_repository!).with(side_chat, product_repository)
      .and_raise(RuntimeSessionProviders::ConfigurationError, "clone failed for attached product")

    response = Mcp::Tools::RuntimeStartTool.call(
      provider: "stub", repository_slug: product_repository.slug, server_context: { run_id: run.id }
    )

    expect(response).to be_error
    expect(response.content.first.fetch(:text)).to include(
      "failed to prepare repository workspace for runtime", "clone failed for attached product"
    )
  end

  it "defaults a one-off background runtime to its sole attached repository" do
    enable_coding_mode!
    register_stub_runtime_provider!
    rule_for(Mcp::Tools::RuntimeStartTool, :allow)
    side_chat = ChatSession.create!(user: owner, repository:, title: "Maya single-repository QA")
    Coworkers::Chat.create!(coworker:, chat_session: side_chat, role: "side")
    workflow = Coworkers::Workflow.instantiate(job:, artifacts: {
      Coworkers::BackgroundRunDestination::ARTIFACT => side_chat.id
    })
    run = Run.create!(job:, user: owner, step: workflow.steps.find_by!(kind: "coworker_run"),
      trigger_kind: "coworker_run", agent_provider: "codex")
    workspace = Pathname.new(Dir.mktmpdir("coworker-single-runtime"))
    FileUtils.mkdir_p(workspace.join(".git"))
    allow(ChatWorkspace).to receive(:materialize_repository!).with(side_chat, repository).and_return(workspace)
    allow(ChatWorkspace).to receive(:repo_path_for).with(side_chat, repository).and_return(workspace)
    allow(ChatWorkspace).to receive(:runtime_workspace_path_for).with(side_chat, repository, ownership_scope: job).and_return(workspace)
    allow(ChatWorkspace).to receive(:refresh_runtime_source!).with(side_chat, repository, ownership_scope: job).and_return(
      workspace_path: workspace.to_s, source_revision: "primary-sha",
      source_target_ref: "main", source_target_revision: "primary-sha"
    )

    response = Mcp::Tools::RuntimeStartTool.call(provider: "stub", server_context: { run_id: run.id })

    expect(response).not_to be_error
    session = RuntimeSession.find(JSON.parse(response.content.first.fetch(:text)).fetch("id"))
    expect(session).to have_attributes(chat_session: side_chat, job:, workflow:, run:, repository:, state: "running")
  ensure
    FileUtils.rm_rf(workspace) if workspace
  end

  it "blocks a one-off run explicitly when its recorded destination is invalid" do
    workflow = Coworkers::Workflow.instantiate(job:, artifacts: {
      Coworkers::BackgroundRunDestination::ARTIFACT => main_chat.id
    })
    unit = instance_double(WorkUnit, workflow:, member_jobs: [ job ])
    main_chat.soft_delete_by!(owner)

    blocked = Coworkers::TurnAvailabilityGate.call(unit, step: workflow.steps.find_by!(kind: "coworker_run"))

    expect(blocked).to be_blocked
    expect(blocked.reason).to eq("coworker_destination_invalid")
    expect(blocked.details).to include("message" => "the destination chat no longer exists")
  end

  it "gives the run eligible coworker tools, queues live confirmations, and omits interactive tools" do
    coworker.permission_rules.update!(capability: "syrus.read_jobs", approval_policy: "confirm", actor: owner)
    coworker.permission_rules.update!(capability: "chat.message_owner", approval_policy: "auto", actor: owner)
    workflow = Coworkers::Workflow.instantiate(job: job)
    step = workflow.steps.find_by!(kind: "coworker_run")
    run = Run.new(job: job, user: owner, step: step, trigger_kind: "coworker_run", agent_provider: "codex")

    context = McpToolContext.from_run(run)
    names = McpToolPolicy.for(context).map { |tool| McpToolRegistry.tool_name_for(tool) }

    expect(context).to have_attributes(role: AgentRole::COWORKER, interactive: false)
    expect(context.agent_actor).to eq(coworker)
    expect(context.capability_scopes).to include("syrus.read_jobs" => nil)
    expect(names).to include("list_jobs", "search_jobs", "read_job")
    expect(names).not_to include("ask_user_question", "suggest_next_step", "run_command")
    expect(Mcp::Tools::ReadJobTool.call(job_id: job.id, server_context: { run: run })).not_to be_error
  end

  it "reads native and shared chats without exposing unshared or foreign chats from a run context" do
    SearchRecord.connection.execute("DROP TABLE IF EXISTS chat_message_fts")
    SearchRecord.connection.execute(<<~SQL)
      CREATE VIRTUAL TABLE chat_message_fts
      USING fts5(content, user_id UNINDEXED, chat_session_id UNINDEXED, chat_message_id UNINDEXED, role UNINDEXED, created_at UNINDEXED, tokenize = 'porter unicode61')
    SQL
    SearchRecord.connection.execute("CREATE TABLE IF NOT EXISTS chat_search_metadata (key TEXT PRIMARY KEY, value TEXT)")
    coworker.grants.create!(capability: "chats.read_shared", approval_policy: "auto")
    allow_chat_reads
    shared_chat = ChatSession.create!(user: owner, title: "Shared feedback")
    owner_chat = ChatSession.create!(user: owner, title: "Owner planning")
    inaccessible_chat = ChatSession.create!(user: Factories.user, title: "Private elsewhere")
    ChatShare.create!(chat_session: shared_chat, target: coworker, shared_by_user: owner)
    own_message = main_chat.messages.create!(role: "user", content: { "text" => "background-own-needle" })
    shared_message = shared_chat.messages.create!(role: "user", content: { "text" => "background-shared-needle" })
    owner_message = owner_chat.messages.create!(role: "user", content: { "text" => "background-owner-needle" })
    inaccessible_message = inaccessible_chat.messages.create!(role: "user", content: { "text" => "background-foreign-needle" })
    [ own_message, shared_message, owner_message, inaccessible_message ].each do |message|
      ChatMessageSearchIndex.insert(message)
    end
    workflow = Coworkers::Workflow.instantiate(job: job)
    run = Run.create!(job: job, user: owner, step: workflow.steps.find_by!(kind: "coworker_run"),
      trigger_kind: "coworker_run", agent_provider: "codex")
    context = { run: run }

    listed = JSON.parse(Mcp::Tools::ListChatsTool.call(server_context: context).content.first[:text]).fetch("chats")
    expect(listed.pluck("id")).to contain_exactly(main_chat.id, shared_chat.id)

    searched = JSON.parse(
      Mcp::Tools::SearchChatsTool.call(server_context: context, query: "background").content.first[:text]
    ).fetch("results")
    expect(searched.pluck("chat_session_id")).to contain_exactly(main_chat.id, shared_chat.id)

    expect(Mcp::Tools::ReadChatMessagesTool.call(server_context: context, chat_session_id: main_chat.id)).not_to be_error
    expect(Mcp::Tools::ReadChatMessagesTool.call(server_context: context, chat_session_id: shared_chat.id)).not_to be_error
    # An unshared owner chat is outside this coworker's scope; unscoped allow
    # rules do not cover the scoped chat grant, so the read waits for the owner.
    owner_read = Mcp::Tools::ReadChatMessagesTool.call(server_context: context, chat_session_id: owner_chat.id)
    expect(JSON.parse(owner_read.content.first[:text])).to include("approval_policy" => "queue").and(satisfy { |payload| !payload.key?("messages") })
    expect(Mcp::Tools::ReadChatMessagesTool.call(server_context: context, chat_session_id: inaccessible_chat.id)).to be_error
  end

  it "calls representative tools exposed to an unattended coworker without raising from run-only context" do
    SearchRecord.connection.execute("DROP TABLE IF EXISTS chat_message_fts")
    SearchRecord.connection.execute(<<~SQL)
      CREATE VIRTUAL TABLE chat_message_fts
      USING fts5(content, user_id UNINDEXED, chat_session_id UNINDEXED, chat_message_id UNINDEXED, role UNINDEXED, created_at UNINDEXED, tokenize = 'porter unicode61')
    SQL
    SearchRecord.connection.execute("CREATE TABLE IF NOT EXISTS chat_search_metadata (key TEXT PRIMARY KEY, value TEXT)")
    McpToolRegistry.entries(surface: :coworker).map(&:capability).compact.uniq.each do |capability|
      attributes = { capability: capability, approval_policy: "queue" }
      attributes[:scope] = [ repository.id ] if capability.to_s == "code.read"
      coworker.grants.create!(attributes)
    end
    workflow = Coworkers::Workflow.instantiate(job: job)
    run = Run.create!(job: job, user: owner, step: workflow.steps.find_by!(kind: "coworker_run"),
      trigger_kind: "coworker_run", agent_provider: "codex")
    arguments = {
      "search_jobs" => { query: "nothing" },
      "read_job" => { job_id: job.id },
      "propose_job" => { repo: repository.slug, title: "Audit proposal", description: "Audit only." },
      "propose_epic_with_jobs" => { epic: { slug: "audit-epic", title: "Audit", description: "Audit only." }, jobs: [] },
      "search_chats" => { query: "nothing" },
      "read_chat_messages" => { chat_session_id: main_chat.id }
    }

    context = McpToolContext.from_run(run)
    exposed = McpToolPolicy.for(context).select do |tool|
      arguments.key?(McpToolRegistry.tool_name_for(tool))
    end
    expect(exposed).not_to be_empty
    exposed.each do |tool|
      name = McpToolRegistry.tool_name_for(tool)
      expect { tool.call(server_context: { run: run }, **arguments.fetch(name, {})) }.not_to raise_error
    end
  end

  it "dispatches chat listing and search through the scheduled-run authorization boundary" do
    coworker.grants.create!(capability: "chats.read_shared", approval_policy: "auto")
    allow_chat_reads
    own_side_chat = ChatSession.create!(user: owner, title: "Coworker side chat")
    Coworkers::Chat.create!(coworker: coworker, chat_session: own_side_chat, role: "side")
    shared_chat = ChatSession.create!(user: owner, title: "Shared owner chat")
    ChatShare.create!(chat_session: shared_chat, target: coworker, shared_by_user: owner)
    owner_chat = ChatSession.create!(user: owner, title: "Unshared owner chat")
    other_coworker = Coworkers::Coworker.create!(
      owner_user: owner, name: "Other", handle: "other-background",
      workspace_repo: repository.remote_url
    )
    other_chat = ChatSession.create!(user: owner, title: "Other coworker chat")
    Coworkers::Chat.create!(coworker: other_coworker, chat_session: other_chat, role: "main")
    SearchRecord.connection.execute("DROP TABLE IF EXISTS chat_message_fts")
    SearchRecord.connection.execute("DROP TABLE IF EXISTS chat_search_metadata")
    SearchRecord.connection.execute(<<~SQL)
      CREATE VIRTUAL TABLE chat_message_fts
      USING fts5(content, user_id UNINDEXED, chat_session_id UNINDEXED, chat_message_id UNINDEXED, role UNINDEXED, created_at UNINDEXED)
    SQL
    SearchRecord.connection.execute("CREATE TABLE chat_search_metadata (key TEXT PRIMARY KEY, value TEXT)")
    [ main_chat, own_side_chat, shared_chat, owner_chat, other_chat ].each do |session|
      message = session.messages.create!(role: "user", content: { "text" => "scheduled needle" })
      ChatMessageSearchIndex.insert(message)
    end
    workflow = Coworkers::Workflow.instantiate(job: job)
    run = Run.create!(
      job: job, user: owner, step: workflow.steps.find_by!(kind: "coworker_run"),
      trigger_kind: "coworker_run", agent_provider: "codex"
    )
    worker_id = "coworker-worker"
    token = McpInvocationContext.issue_for_run(run, worker_id: worker_id, provider: "codex")
    raw_context = {
      identity: { worker_id: worker_id }, workflow_role: AgentRole::COWORKER,
      _meta: { PersistentMcpDaemon::INVOCATION_CONTEXT_META_KEY => token }
    }

    list_tool = PersistentMcpDaemon::WorkflowToolDispatch.wrap(Mcp::Tools::ListChatsTool)
    list_response = list_tool.call(server_context: raw_context, page: 1, per_page: 10)
    listed_ids = JSON.parse(list_response.content.first[:text]).fetch("chats").pluck("id")
    expect(list_response).not_to be_error
    expect(listed_ids).to contain_exactly(main_chat.id, own_side_chat.id, shared_chat.id)

    # Workflow Runs may execute on compute workers that intentionally do not
    # mount the home worker's local SQLite search index. Reproduce that topology
    # instead of creating a small FTS query that already passes on the old path.
    SearchRecord.connection.execute("DROP TABLE chat_message_fts")

    search_tool = PersistentMcpDaemon::WorkflowToolDispatch.wrap(Mcp::Tools::SearchChatsTool)
    query_only_response = search_tool.call(server_context: raw_context, query: "needle")
    expect(query_only_response).not_to be_error
    expect(JSON.parse(query_only_response.content.first[:text]).fetch("results").pluck("chat_session_id"))
      .to match_array(listed_ids)

    search_response = search_tool.call(server_context: raw_context, query: "needle", limit: 2)

    expect(search_response).not_to be_error
    expect(JSON.parse(search_response.content.first[:text]).fetch("results").size).to eq(2)

    coworker_response = search_tool.call(server_context: raw_context, query: "needle", coworker_id: coworker.id)
    expect(coworker_response).not_to be_error
    expect(JSON.parse(coworker_response.content.first[:text]).fetch("results").pluck("chat_session_id"))
      .to contain_exactly(main_chat.id, own_side_chat.id)

    empty_response = search_tool.call(server_context: raw_context, query: "missing", limit: 7)
    expect(JSON.parse(empty_response.content.first[:text])).to eq(
      "results" => [], "message" => "No matching messages found."
    )
  end

  it "does not put a generic gate in front of proposal confirmation cards from unattended runs" do
    coworker.grants.create!(capability: "syrus.propose_job", approval_policy: "confirm")
    rule_for(Mcp::Tools::ProposeJobTool, :ask)
    workflow = Coworkers::Workflow.instantiate(job: job)
    step = workflow.steps.find_by!(kind: "coworker_run")
    run = Run.create!(job: job, user: owner, step: step, trigger_kind: "coworker_run", agent_provider: "codex")
    arguments = {
      repo: repository.slug, title: "Prepare the report", description: "Create the requested report.",
      planned_execution: { capabilities: { os: [ "linux" ] } }
    }

    expect {
      expect(Mcp::Tools::AuthorizationSupport.pending_coworker_approval(
        Mcp::Tools::ProposeJobTool, { run: run }, arguments
      )).to be_nil
    }.not_to change { main_chat.pending_actions.where(action: "coworker_tool_call").count }

    coworker.grants.find_by!(capability: "syrus.propose_job").update!(approval_policy: "queue")
    expect {
      expect(Mcp::Tools::AuthorizationSupport.pending_coworker_approval(
        Mcp::Tools::ProposeJobTool, { run: run }, arguments.merge(title: "Queue the report")
      )).to be_nil
    }.not_to change { main_chat.pending_actions.where(action: "coworker_tool_call").count }
  end

  it "posts a completed result to the main chat without triggering a turn" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    source_step = workflow.steps.find_by!(kind: "coworker_run")
    source_run = Run.create!(job: job, user: owner, step: source_step, trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "succeeded", agent_summary: "Calendar reviewed.", finished_at: Time.current)
    post_step = workflow.steps.find_by!(kind: "post_to_chat")
    post_run = Run.new(job: job, user: owner, step: post_step, trigger_kind: "coworker_run", agent_provider: "codex")

    expect { Coworkers::PostToChat.new(post_run).call }.to change(main_chat.messages, :count).by(1)
    message = main_chat.messages.order(:id).last
    expect(message).to have_attributes(role: "assistant")
    expect(message.content).to include("text" => "Calendar reviewed.")
    expect(message.content.fetch("background_run")).to include("run_id" => source_run.id, "state" => "succeeded")
    expect(main_chat.reload).not_to be_turn_in_flight
  end

  it "posts the card and wakes the coworker for one full unattended chat turn" do
    task = ScheduledTasks::Task.create!(
      user: owner, repository: repository, coworker_id: coworker.id, name: "Daily review",
      prompt: "Review today's calendar.", kind: "cron", schedule_input: "Every day at 9:00 AM",
      pr_pileup_policy: "skip", after_run: "wake"
    )
    job.update!(scheduled_task_id: task.id)
    coworker.grants.create!(capability: "syrus.propose_job", approval_policy: "confirm")
    workflow = Coworkers::Workflow.instantiate(job: job)
    source_run = Run.create!(job: job, user: owner, step: workflow.steps.find_by!(kind: "coworker_run"), trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "succeeded", agent_summary: "Calendar reviewed.", started_at: 5.seconds.ago, finished_at: Time.current, cost_usd: 0.25)
    post_run = Run.new(job: job, user: owner, step: workflow.steps.find_by!(kind: "post_to_chat"), trigger_kind: "coworker_run", agent_provider: "codex")

    expect { Coworkers::PostToChat.new(post_run).call }
      .to change(main_chat.messages, :count).by(2)
      .and have_enqueued_job(ChatTurnJob)

    wake = main_chat.messages.order(:id).last
    expect(wake).to have_attributes(role: "system")
    expect(wake.content.fetch("internal_prompt")).to include(
      "follow-up to your scheduled run", "Daily review", "Review today's calendar.",
      "Calendar reviewed.", "Run ID: #{source_run.id}", "Duration: 5.0 seconds", "Cost: $0.25",
      "Do not repeat the whole background-run card", "Do not start or fire another scheduled run"
    )
    expect(main_chat.reload).to be_turn_in_flight
    expect(McpToolContext.from_chat_session(main_chat)).to have_attributes(role: AgentRole::COWORKER_CHAT, interactive: false)
    expect(McpToolPolicy.for(McpToolContext.from_chat_session(main_chat)).map { |tool| McpToolRegistry.tool_name_for(tool) }).to include("propose_job")
  end

  it "posts only the card when the schedule is quiet" do
    task = ScheduledTasks::Task.create!(
      user: owner, repository: repository, coworker_id: coworker.id, name: "Quiet review",
      prompt: "Review quietly.", kind: "cron", schedule_input: "Every day at 9:00 AM",
      pr_pileup_policy: "skip", after_run: "quiet"
    )
    job.update!(scheduled_task_id: task.id)
    workflow = Coworkers::Workflow.instantiate(job: job)
    source_run = Run.create!(job: job, user: owner, step: workflow.steps.find_by!(kind: "coworker_run"), trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "succeeded", agent_summary: "Done.", finished_at: Time.current)
    post_run = Run.new(job: job, user: owner, step: workflow.steps.find_by!(kind: "post_to_chat"), trigger_kind: "coworker_run", agent_provider: "codex")

    expect { Coworkers::PostToChat.new(post_run).call }.to change(main_chat.messages, :count).by(1)
    expect(main_chat.chat_queued_messages).to be_empty
    expect(main_chat.reload).not_to be_turn_in_flight
  end

  it "persists a successful journal without posting a card or waking the chat" do
    task = Coworkers::SystemSchedules.reconcile!(coworker)
    job.update!(scheduled_task_id: task.id, issue_title: "Scheduled coworker task: Journaling for 2026-11-03")
    workflow = Coworkers::Workflow.instantiate(job: job)
    workflow.set_artifact!("journaling_target_on", "2026-11-03")
    source_run = Run.create!(job: job, user: owner, step: workflow.steps.find_by!(kind: "coworker_run"), trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "succeeded", agent_summary: "Journal updated.", finished_at: Time.current)
    post_run = Run.new(job: job, user: owner, step: workflow.steps.find_by!(kind: "post_to_chat"), trigger_kind: "coworker_run", agent_provider: "codex")

    expect { Coworkers::PostToChat.new(post_run).call }.not_to change(main_chat.messages, :count)

    expect(lifecycle).to have_received(:finalize_background!).once
    expect(main_chat.chat_queued_messages).to be_empty
    expect(task.reload).to have_attributes(
      last_journaled_on: Date.new(2026, 11, 3), last_system_result: "journaled", last_system_result_reason: nil
    )
  end

  it "continues a bounded journal catch-up after the current workflow releases" do
    task = Coworkers::SystemSchedules.reconcile!(coworker)
    job.update!(scheduled_task_id: task.id)
    workflow = Coworkers::Workflow.instantiate(job: job)
    workflow.set_artifact!("journaling_target_on", "2026-11-03")
    workflow.set_artifact!("journaling_catch_up_remaining", 3)

    expect { Coworkers::Workflow.after_success(workflow) }
      .to have_enqueued_job(Coworkers::JournalingCatchUpJob).with(task.id, "2026-11-03", 3)
  end

  it "queues one wake per run while another turn is in flight" do
    task = ScheduledTasks::Task.create!(
      user: owner, repository: repository, coworker_id: coworker.id, name: "Busy review",
      prompt: "Review it.", kind: "cron", schedule_input: "Every day at 9:00 AM",
      pr_pileup_policy: "skip", after_run: "wake"
    )
    job.update!(scheduled_task_id: task.id)
    workflow = Coworkers::Workflow.instantiate(job: job)
    source_run = Run.create!(job: job, user: owner, step: workflow.steps.find_by!(kind: "coworker_run"), trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "succeeded", agent_summary: "Done.", finished_at: Time.current)
    post_run = Run.new(job: job, user: owner, step: workflow.steps.find_by!(kind: "post_to_chat"), trigger_kind: "coworker_run", agent_provider: "codex")
    owner_message = main_chat.messages.create!(role: "user", content: { "text" => "Meanwhile" }, skip_turn_trigger: true)
    main_chat.update!(turn_in_flight: true, current_turn_message_id: owner_message.id)

    2.times { Coworkers::PostToChat.new(post_run).call }

    expect(main_chat.chat_queued_messages.pending.count).to eq(1)
    expect(main_chat.messages.where(role: "system")).to be_empty
    expect(source_run.reload.coworker_wake_enqueued_at).to be_present
  end

  it "resumes wake delivery when the result card was recorded before the wake was queued" do
    task = ScheduledTasks::Task.create!(
      user: owner, repository: repository, coworker_id: coworker.id, name: "Resumable review",
      prompt: "Review it.", kind: "cron", schedule_input: "Every day at 9:00 AM",
      pr_pileup_policy: "skip", after_run: "wake"
    )
    job.update!(scheduled_task_id: task.id)
    workflow = Coworkers::Workflow.instantiate(job: job)
    source_run = Run.create!(job: job, user: owner, step: workflow.steps.find_by!(kind: "coworker_run"), trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "succeeded", agent_summary: "Done.", finished_at: Time.current)
    result = main_chat.messages.create!(role: "assistant", content: { "text" => "Done." }, skip_turn_trigger: true)
    workflow.set_artifact!(Coworkers::PostToChat::MESSAGE_ARTIFACT, result.id)
    workflow.set_artifact!(Coworkers::PostToChat::MERGE_ARTIFACT, "merged")
    post_run = Run.new(job: job, user: owner, step: workflow.steps.find_by!(kind: "post_to_chat"), trigger_kind: "coworker_run", agent_provider: "codex")

    expect { Coworkers::PostToChat.new(post_run).call }
      .to change(main_chat.messages, :count).by(1)
      .and have_enqueued_job(ChatTurnJob)

    expect(main_chat.messages.where(role: "assistant").count).to eq(1)
    expect(source_run.reload.coworker_wake_enqueued_at).to be_present
    expect(lifecycle).not_to have_received(:finalize_background!)
  end

  it "stores the agent's final text as the background run summary" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    step = workflow.steps.find_by!(kind: "coworker_run")
    run = Run.create!(job: job, user: owner, step:, trigger_kind: "coworker_run", agent_provider: "codex")
    handler = Coworkers::RunStep.new(run)
    workspace = instance_double(WorkflowWorkspace, setup: nil, path: Pathname.new(Dir.tmpdir))
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:run_agent).and_return(instance_double(AgentInvocation::Result, final_text: "## Verdict\n\nAll clear."))

    handler.call

    expect(run.reload.agent_summary).to eq("## Verdict\n\nAll clear.")
    expect(run.prompt.index("Owner-first instruction precedence")).to be < run.prompt.index("unattended background task")
    expect(run.prompt).to end_with(Coworkers::PromptProtocol::CHECKLIST)
    # nil with containment off: a background run is confined on the same
    # operator switch as any other chat turn, not by virtue of being a coworker.
    expect(handler).to have_received(:run_agent).with(prompt: run.prompt, workload_policy: nil)
    expect(lifecycle).to have_received(:finalize_background!).with(path: workspace.path, workflow: workflow)
    expect(workflow.reload.artifact(Coworkers::PostToChat::MERGE_ARTIFACT)).to eq("merged")
  end

  it "rechecks coworker state under the operation lock before invoking a background agent" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    step = workflow.steps.find_by!(kind: "coworker_run")
    run = Run.create!(job: job, user: owner, step:, trigger_kind: "coworker_run", agent_provider: "codex")
    handler = Coworkers::RunStep.new(run)
    allow(Coworkers::OperationLock).to receive(:with).with(coworker, wait: 30.minutes.to_i) do |_record, wait:, &block|
      coworker.update!(state: "archived")
      block.call
    end
    expect(handler).not_to receive(:run_agent)

    expect { handler.call }
      .to raise_error(Steps::Base::StepSkipped, "coworker is archived") { |error| expect(error.reason).to eq("coworker_inactive") }
  end

  it "writes coworker file-tool changes into the same checkout that the run persists" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    step = workflow.steps.find_by!(kind: "coworker_run")
    run = Run.create!(job: job, user: owner, step:, trigger_kind: "coworker_run", agent_provider: "codex")
    workflow_root = Pathname(Dir.mktmpdir("coworker-run-tools-"))
    chat_root = Pathname(Dir.mktmpdir("coworker-chat-tools-"))
    FileUtils.mkdir_p(workflow_root.join(".git"))
    FileUtils.mkdir_p(chat_root.join(".git"))
    allow(StepWorkspace).to receive(:for).with(step, run: run).and_return(instance_double(WorkflowWorkspace, path: workflow_root))
    allow(ChatWorkspace).to receive(:repo_path_for).with(main_chat, repository).and_return(chat_root)

    response = Coworkers::WorkspaceFileTools::Write.call(
      path: "memory/daily/today.md", content: "remembered\n", server_context: { chat_session: main_chat, run: run }
    )

    expect(response).not_to be_error
    expect(workflow_root.join("memory/daily/today.md").read).to eq("remembered\n")
    expect(chat_root.join("memory/daily/today.md")).not_to exist
  ensure
    FileUtils.rm_rf(workflow_root) if workflow_root
    FileUtils.rm_rf(chat_root) if chat_root
  end

  it "fails with a card-ready warning when the summary claims a path absent from the persisted tree" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    step = workflow.steps.find_by!(kind: "coworker_run")
    run = Run.create!(job: job, user: owner, step:, trigger_kind: "coworker_run", agent_provider: "codex")
    workspace = instance_double(WorkflowWorkspace, setup: nil, path: Pathname.new(Dir.tmpdir))
    handler = Coworkers::RunStep.new(run)
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:run_agent).and_return(
      instance_double(AgentInvocation::Result, final_text: "Wrote `memory/daily/today.md`.")
    )
    stub_written(handler, [ "SOUL.md" ])

    expect { handler.call }.to raise_error(Coworkers::RunStep::PersistenceFailed, /claimed to write memory\/daily\/today\.md/) { |error|
      expect(error.problem.code).to eq("coworker_memory_persistence_failed")
    }
    expect(run.reload.agent_summary).to include("marked failed instead of reporting a false success")
    expect(workflow.reload.artifact(Coworkers::PostToChat::MERGE_ARTIFACT)).to eq("failed")

    run.update_columns(state: "failed", finished_at: Time.current)
    step.update_columns(state: "failed")
    Coworkers::PostToChat.post_failure!(workflow)
    expect(main_chat.messages.last.content.fetch("background_run")).to include(
      "state" => "failed", "summary" => include("Workspace persistence warning")
    )
  end

  # Regression: a failed attempt recorded the workflow's merge state as
  # "failed", and finalize_once! returns a recorded state without merging.
  # The automatic fresh-session retry therefore reported "Workspace
  # persistence failed" every time, whatever the new run wrote.
  it "finalizes a retried run's workspace instead of replaying the failed attempt's merge state" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    step = workflow.steps.find_by!(kind: "coworker_run")
    workspace = instance_double(WorkflowWorkspace, setup: nil, path: Pathname.new(Dir.tmpdir))
    first = Run.create!(job: job, user: owner, step:, trigger_kind: "coworker_run", agent_provider: "codex")
    first_handler = Coworkers::RunStep.new(first)
    allow(first_handler).to receive(:workspace).and_return(workspace)
    allow(first_handler).to receive(:run_agent).and_return(
      instance_double(AgentInvocation::Result, final_text: "Saved to memory.")
    )
    allow(Coworkers::ClaimedWorkspacePaths).to receive(:unsupported_from).and_call_original
    allow(Coworkers::ClaimedWorkspacePaths).to receive(:unsupported_from).with("Saved to memory.").and_return([ "memory" ])
    stub_written(first_handler, [])
    expect { first_handler.call }.to raise_error(Coworkers::RunStep::PersistenceFailed, /unsupported persistence claim/)
    first.update_columns(state: "failed", finished_at: Time.current)

    retry_run = Run.create!(job: job, user: owner, step:, trigger_kind: "coworker_run", agent_provider: "codex")
    retry_handler = Coworkers::RunStep.new(retry_run)
    allow(retry_handler).to receive(:workspace).and_return(workspace)
    allow(retry_handler).to receive(:run_agent).and_return(
      instance_double(AgentInvocation::Result, final_text: "Journal written.")
    )

    expect { retry_handler.call }.not_to raise_error
    expect(lifecycle).to have_received(:finalize_background!).twice
    expect(workflow.reload.artifact(Coworkers::PostToChat::MERGE_ARTIFACT)).to eq("merged")
  end

  def stub_written(handler, paths)
    allow(handler).to receive(:workspace_head).and_return("base")
    allow(handler).to receive(:written_paths).and_return(paths.to_set)
  end

  def run_with_summary(text, tree)
    workflow = Coworkers::Workflow.instantiate(job: job)
    step = workflow.steps.find_by!(kind: "coworker_run")
    run = Run.create!(job: job, user: owner, step:, trigger_kind: "coworker_run", agent_provider: "codex")
    workspace = instance_double(WorkflowWorkspace, setup: nil, path: Pathname.new(Dir.tmpdir))
    handler = Coworkers::RunStep.new(run)
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:run_agent).and_return(instance_double(AgentInvocation::Result, final_text: text))
    stub_written(handler, tree.lines.map(&:strip))
    [ handler, run ]
  end

  it "accepts one exact claimed file that was persisted" do
    handler, = run_with_summary("Saved `memory/diary/2026-11-23.md`.", "memory/diary/2026-11-23.md\n")
    expect { handler.call }.not_to raise_error
  end

  it "accepts multiple exact claimed files that were persisted" do
    handler, = run_with_summary(
      "Wrote `memory/people/ann.md` and `memory/repos/acme.md`.", "memory/people/ann.md\nmemory/repos/acme.md\n"
    )
    expect { handler.call }.not_to raise_error
  end

  it "rejects a directory claim when only one child file was written, naming observed paths" do
    handler, run = run_with_summary("Saved notes to `memory/`.", "memory/diary/2026-11-23.md\n")
    expect { handler.call }.to raise_error(Coworkers::RunStep::PersistenceFailed, /memory\/.*memory\/diary\/2026-11-23\.md/m)
    expect(run.reload.agent_summary).to include("unsupported persistence claim")
  end

  it "rejects a claimed file that was not written" do
    handler, = run_with_summary("Saved `memory/people/ann.md`.", "memory/diary/2026-11-23.md\n")
    expect { handler.call }.to raise_error(Coworkers::RunStep::PersistenceFailed, /memory\/people\/ann\.md/)
  end

  it "rejects a success claim after a workspace tool failure left nothing persisted" do
    handler, run = run_with_summary(
      "The write_coworker_file call failed, but I saved `memory/people/ann.md` anyway.", "SOUL.md\n"
    )
    expect { handler.call }.to raise_error(Coworkers::RunStep::PersistenceFailed, /not created or edited/)
    expect(run.reload.agent_summary).to include("SOUL.md")
  end

  it "rejects a claim about a pre-existing file this run did not write" do
    handler, run = run_with_summary("Saved `memory/people/ann.md`.", "memory/diary/2026-11-23.md\n")
    expect { handler.call }.to raise_error(Coworkers::RunStep::PersistenceFailed, /not created or edited/)
    expect(run.reload.agent_summary).to include("Paths written by this run: memory/diary/2026-11-23.md")
  end

  it "accepts an exact extensionless file written by the run" do
    handler, = run_with_summary("Saved `memory/tasks`.", "memory/tasks\n")
    expect { handler.call }.not_to raise_error
  end

  it "fails before the successor step can clean uncommitted workspace output" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    step = workflow.steps.find_by!(kind: "coworker_run")
    run = Run.create!(job: job, user: owner, step:, trigger_kind: "coworker_run", agent_provider: "codex")
    workspace = instance_double(WorkflowWorkspace, setup: nil, path: Pathname.new(Dir.tmpdir))
    handler = Coworkers::RunStep.new(run)
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:run_agent).and_return(instance_double(AgentInvocation::Result, final_text: "Memory updated."))
    allow(lifecycle).to receive(:finalize_background!).and_return(:conflict)

    expect { handler.call }.to raise_error(Coworkers::RunStep::PersistenceFailed, /remains recoverable/)
    expect(run.reload.agent_summary).to include("Workspace persistence conflict")
    expect(workflow.reload.artifact(Coworkers::PostToChat::MERGE_ARTIFACT)).to eq("failed")

    run.update_columns(state: "failed", finished_at: Time.current)
    step.update_columns(state: "failed")
    expect { Coworkers::PostToChat.post_failure!(workflow) }.to change(main_chat.messages, :count).by(1)
    expect(main_chat.messages.last.content.fetch("background_run")).to include(
      "state" => "failed", "summary" => include("resolve the workspace conflict")
    )
  end

  it "keeps a recoverable background conflict silent for the successor turn" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    step = workflow.steps.find_by!(kind: "coworker_run")
    run = Run.create!(job: job, user: owner, step:, trigger_kind: "coworker_run", agent_provider: "codex")
    workspace = instance_double(WorkflowWorkspace, setup: nil, path: Pathname.new(Dir.tmpdir))
    handler = Coworkers::RunStep.new(run)
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:run_agent).and_return(instance_double(AgentInvocation::Result, final_text: "Memory updated."))
    allow(lifecycle).to receive(:finalize_background!).and_return(:pending_resolution)

    expect { handler.call }.not_to change(main_chat.messages, :count)
    expect(run.reload.agent_summary).to eq("Memory updated.")
    expect(workflow.reload.artifact(Coworkers::PostToChat::MERGE_ARTIFACT)).to eq("pending_resolution")

    run.update_columns(state: "succeeded", finished_at: Time.current)
    post_run = Run.new(job: job, user: owner, step: workflow.steps.find_by!(kind: "post_to_chat"),
      trigger_kind: "coworker_run", agent_provider: "codex")
    expect { Coworkers::PostToChat.new(post_run).call }.not_to change(main_chat.messages, :count)
    expect(main_chat.chat_queued_messages).to be_empty
  end

  it "uses the final top-level assistant transcript when the stored summary is blank" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    source_step = workflow.steps.find_by!(kind: "coworker_run")
    source_run = Run.create!(job: job, user: owner, step: source_step, trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "succeeded", finished_at: Time.current)
    source_run.create_provider_session!(provider: "codex", session_id: "background-session", normalized_messages: [
      { "role" => "assistant", "content" => "intermediate" },
      { "role" => "assistant", "content" => "nested", "sidechain" => true },
      { "role" => "assistant", "content" => "## Final verdict\n\nShip it." }
    ])
    post_run = Run.new(job: job, user: owner, step: workflow.steps.find_by!(kind: "post_to_chat"), trigger_kind: "coworker_run")

    Coworkers::PostToChat.new(post_run).call

    expect(main_chat.messages.last.content.fetch("background_run").fetch("summary")).to eq("## Final verdict\n\nShip it.")
  end

  it "uses fallback text only when the run produced no assistant text" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    source_step = workflow.steps.find_by!(kind: "coworker_run")
    source_run = Run.create!(job: job, user: owner, step: source_step, trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "succeeded", finished_at: Time.current)
    post_run = Run.new(job: job, user: owner, step: workflow.steps.find_by!(kind: "post_to_chat"), trigger_kind: "coworker_run")

    Coworkers::PostToChat.new(post_run).call

    expect(main_chat.messages.last.content.fetch("background_run").fetch("summary")).to eq("Background task completed.")
  end

  it "posts exactly one result when the post step is retried after delivery" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    source_step = workflow.steps.find_by!(kind: "coworker_run")
    source_run = Run.create!(job: job, user: owner, step: source_step, trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "succeeded", agent_summary: "Calendar reviewed.", finished_at: Time.current)
    post_run = Run.new(job: job, user: owner, step: workflow.steps.find_by!(kind: "post_to_chat"), trigger_kind: "coworker_run")

    2.times { Coworkers::PostToChat.new(post_run).call }

    expect(main_chat.messages.count).to eq(1)
    expect(workflow.reload.artifact(Coworkers::PostToChat::MESSAGE_ARTIFACT)).to eq(main_chat.messages.first.id)
    expect(lifecycle).to have_received(:finalize_background!).once
  end

  it "reuses the checkpointed merge outcome when delivery fails after finalization" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    source_step = workflow.steps.find_by!(kind: "coworker_run")
    source_run = Run.create!(job: job, user: owner, step: source_step, trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "succeeded", agent_summary: "Calendar reviewed.", finished_at: Time.current)
    post_run = Run.new(job: job, user: owner, step: workflow.steps.find_by!(kind: "post_to_chat"), trigger_kind: "coworker_run")
    attempts = 0
    allow(Coworkers::PostToChat).to receive(:post_once!).and_wrap_original do |method, **arguments|
      attempts += 1
      raise "delivery interrupted" if attempts == 1

      method.call(**arguments)
    end

    expect { Coworkers::PostToChat.new(post_run).call }.to raise_error("delivery interrupted")
    Coworkers::PostToChat.new(post_run).call

    expect(workflow.reload.artifact(Coworkers::PostToChat::MERGE_ARTIFACT)).to eq("merged")
    expect(main_chat.messages.count).to eq(1)
    expect(lifecycle).to have_received(:finalize_background!).once
  end


  it "posts a result without clearing an owner turn that started while the run was finishing" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    source_step = workflow.steps.find_by!(kind: "coworker_run")
    source_run = Run.create!(job: job, user: owner, step: source_step, trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "succeeded", started_at: 5.seconds.ago, finished_at: Time.current, cost_usd: 0.25)
    owner_message = main_chat.messages.create!(role: "user", content: { "text" => "Meanwhile" }, skip_turn_trigger: true)
    main_chat.update_columns(turn_in_flight: true, current_turn_message_id: owner_message.id)
    post_run = Run.new(job: job, user: owner, step: workflow.steps.find_by!(kind: "post_to_chat"), trigger_kind: "coworker_run", agent_provider: "codex")

    Coworkers::PostToChat.new(post_run).call

    expect(main_chat.reload).to be_turn_in_flight
    expect(main_chat.messages.last.content.fetch("background_run")).to include(
      "duration_seconds" => 5.0, "cost_usd" => "0.25", "merge_state" => "merged"
    )
  end

  it "posts a failure and closes the infrastructure Job when the agent step fails" do
    task = ScheduledTasks::Task.create!(
      user: owner, repository: repository, coworker_id: coworker.id, name: "Failing review",
      prompt: "Review it.", kind: "cron", schedule_input: "Every day at 9:00 AM",
      pr_pileup_policy: "skip", after_run: "wake"
    )
    job.update!(scheduled_task_id: task.id)
    workflow = Coworkers::Workflow.instantiate(job: job)
    source_step = workflow.steps.find_by!(kind: "coworker_run")
    source_step.update_columns(state: "failed")
    source_run = Run.create!(job: job, user: owner, step: source_step, trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "failed", finished_at: Time.current)

    expect { Coworkers::Workflow.after_fail(workflow) }
      .to change(main_chat.messages, :count).by(2)
      .and have_enqueued_job(ChatTurnJob)

    expect(main_chat.messages.order(:id).second_to_last.content.fetch("background_run")).to include(
      "run_id" => source_run.id, "state" => "failed", "merge_state" => "merged"
    )
    followup = main_chat.messages.order(:id).last.content.fetch("internal_prompt")
    expect(followup).to include("Result: failed", "Background task failed.", "Owner-first instruction precedence")
    expect(followup.index("Owner-first instruction precedence")).to be < followup.index("Scheduled instructions")
    expect(followup).to end_with(Coworkers::PromptProtocol::CHECKLIST)
    expect(lifecycle).to have_received(:finalize_background!).with(
      path: StepWorkspace.for(source_step, run: source_run).path,
      workflow: workflow
    )
    expect(job.reload).to have_attributes(state: "closed", closure_reason: "coworker_task")
  end

  it "wakes once after three journaling failures for the same structured target date" do
    task = Coworkers::SystemSchedules.reconcile!(coworker)
    job.update!(scheduled_task_id: task.id)
    workflow = Coworkers::Workflow.instantiate(job: job)
    workflow.set_artifact!("journaling_target_on", "2026-11-03")
    source_step = workflow.steps.find_by!(kind: "coworker_run")
    source_step.update_columns(state: "failed")
    source_run = Run.create!(job: job, user: owner, step: source_step, trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "failed", agent_summary: "Diary persistence failed.", finished_at: Time.current)

    3.times { Coworkers::Workflow.after_fail(workflow) }
    first_count = main_chat.messages.count
    Coworkers::Workflow.after_fail(workflow)

    expect(first_count).to eq(2)
    expect(main_chat.messages.count).to eq(2)
    expect(task.reload.system_result_history).to include(
      include("date" => "2026-11-03", "result" => "failed", "reason" => workflow.failure_reason)
    )
  end

  it "posts exactly one failure card when failure handling is retried" do
    workflow = Coworkers::Workflow.instantiate(job: job)
    source_step = workflow.steps.find_by!(kind: "coworker_run")
    source_run = Run.create!(job: job, user: owner, step: source_step, trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "failed", agent_summary: "The calendar API failed.", finished_at: Time.current)

    2.times { Coworkers::PostToChat.post_failure!(workflow) }

    expect(main_chat.messages.count).to eq(1)
    expect(main_chat.messages.first.content.fetch("background_run")).to include(
      "state" => "failed", "summary" => "The calendar API failed."
    )
    expect(lifecycle).to have_received(:finalize_background!).once
  end

  it "auto-pauses the originating schedule after consecutive failures" do
    task = ScheduledTasks::Task.create!(
      user: owner, repository: repository, name: "Daily review", prompt: "Review it.",
      kind: "cron", cron_expression: "0 9 * * *", minute_offset: 5, pr_pileup_policy: "skip"
    )
    task.update_columns(consecutive_failure_count: AppSetting.max_job_failures - 1)
    job.update!(scheduled_task_id: task.id)
    workflow = Coworkers::Workflow.instantiate(job: job)
    workflow.steps.find_by!(kind: "coworker_run").update_columns(state: "failed")

    Coworkers::Workflow.after_fail(workflow)

    expect(task.reload).to be_auto_paused
  end
end
