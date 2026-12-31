require "rails_helper"

RSpec.describe Coworkers::SpawnChatTool do
  include ActiveJob::TestHelper

  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let_it_be(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-spawn",
      workspace_repo: repository.remote_url)
  end
  let_it_be(:chat) { ChatSession.create!(user: owner, repository: repository, title: "Maya") }
  let_it_be(:message) { chat.messages.create!(role: "user", content: { "text" => "Split this out" }, skip_turn_trigger: true) }
  let(:context) { { chat_session: chat, current_message: message } }
  let(:scope) { Syrus::EffectScope.new(label: "spawn chat spec") }

  before do
    PluginRecord.find_or_create_by!(name: "coworkers").update!(enabled: true, disableable: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    Coworkers::ChatExtension.install_into(scope)
    allow(ChatSessions::Creator).to receive(:enqueue_turn)
  end
  after { scope.dispose }

  def payload(response) = JSON.parse(response.content.first.fetch(:text))
  def error_text(response) = response.content.first.fetch(:text)

  it "is requestable without a legacy grant" do
    definitions = Coworkers::ChatToolSet.tool_definitions(tier: :essential)
    expect(definitions.find { |definition| definition[:name] == "spawn_coworker_chat" }).to include(
      capability: "coworker.spawn_chat", mutation: true
    )

    response = described_class.call(prompt: "Investigate", server_context: context)
    expect(response).not_to be_error
    expect(payload(response)).to include("approval_policy" => "queue")
    expect(chat.pending_actions.last).to be_authorization_request
  end

  it "executes an approved unified request as a side chat of the same coworker" do
    response = described_class.call(prompt: "Investigate the flaky test", title: "Flake", server_context: context)
    action = chat.pending_actions.find(payload(response).fetch("pending_action_id"))

    expect(action.payload).to include("tool_name" => "spawn_coworker_chat", "approval_policy" => "queue")
    operation = action.authorization_items.find_by!(kind: "operation")
    Permissions::CoworkerAuthorizationDecision.new(request: action, item: operation, user: owner)
      .call(decision: "approved")
    clear_enqueued_jobs
    expect { action.execute_confirmation!(raise_on_error: true) }
      .to change(Coworkers::Chat.where(coworker:, role: "side"), :count).by(1)
    spawned = coworker.coworker_chats.find_by!(role: "side").chat_session
    expect(spawned.messages.first.content.fetch("text")).to eq("Investigate the flaky test")
    expect(ChatSessions::Creator).to have_received(:enqueue_turn).with(spawned, spawned.messages.first)
  end

  it "does not spawn a side chat after the coworker is archived" do
    coworker.update!(state: "archived")

    expect {
      Coworkers::SpawnChat.call(coworker:, prompt: "Investigate", server_context: context)
    }.to raise_error(ArgumentError)
    expect(coworker.coworker_chats.where(role: "side")).to be_empty
  end

  it "queues normal title generation when the coworker does not provide a title" do
    allow(Syrus::Host::ChatTitles).to receive(:enqueue)
    response = described_class.call(prompt: "Investigate the flaky test", server_context: context)
    action = chat.pending_actions.find(payload(response).fetch("pending_action_id"))
    operation = action.authorization_items.find_by!(kind: "operation")
    Permissions::CoworkerAuthorizationDecision.new(request: action, item: operation, user: owner)
      .call(decision: "approved")
    clear_enqueued_jobs

    action.execute_confirmation!(raise_on_error: true)

    spawned = coworker.coworker_chats.find_by!(role: "side").chat_session
    expect(spawned.title).to be_nil
    expect(Syrus::Host::ChatTitles).to have_received(:enqueue).with(chat_id: spawned.id, message_id: spawned.messages.first.id)
  end

  it "refuses another coworker handle" do
    coworker.permission_rules.update!(capability: "coworker.spawn_chat", approval_policy: "confirm", actor: owner)
    response = described_class.call(prompt: "Nope", handle: "someone-else", server_context: context)
    expect(response).to be_error
    expect(error_text(response)).to include("only spawn a side chat of itself")
    expect(chat.pending_actions).to be_empty
  end

  it "queues the pending action from an unattended run" do
    coworker.permission_rules.update!(capability: "coworker.spawn_chat", approval_policy: "confirm", actor: owner)
    run = Factories.run(user: owner, repository: repository)
    run_context = McpToolContext.new(surface: :run, role: AgentRole::COWORKER, user: owner, run:, chat_session: chat,
      granted_capabilities: [ "coworker.spawn_chat" ],
      agent_actor: coworker)
    # Other catalog plugins build their own tool contexts while it resolves.
    allow(McpToolContext).to receive(:from_server_context).and_call_original
    allow(McpToolContext).to receive(:from_server_context).with({ run: run }).and_return(run_context)

    response = described_class.call(prompt: "Follow up", server_context: { run: run })
    action = chat.pending_actions.find(payload(response).fetch("pending_action_id"))
    expect(action.payload).to include("approval_policy" => "queue", "approval_inbox" => true, "run_id" => run.id)
  end

  it "enforces configurable per-run and per-day caps with pending requests reserving capacity" do
    coworker.permission_rules.update!(capability: "coworker.spawn_chat", approval_policy: "confirm", actor: owner,
      constraints: { "max_spawns_per_run" => 1, "max_spawns_per_day" => 2 })

    expect(described_class.call(prompt: "One", server_context: context)).not_to be_error
    per_run = described_class.call(prompt: "Two", server_context: context)
    expect(error_text(per_run)).to include("at most 1 per run")

    second_message = chat.messages.create!(role: "user", content: { "text" => "Again" }, skip_turn_trigger: true)
    expect(described_class.call(prompt: "Two", server_context: { chat_session: chat, current_message: second_message })).not_to be_error
    third_message = chat.messages.create!(role: "user", content: { "text" => "Again" }, skip_turn_trigger: true)
    per_day = described_class.call(prompt: "Three", server_context: { chat_session: chat, current_message: third_message })
    expect(error_text(per_day)).to include("at most 2 per day")
  end

  it "serializes the cap check and pending-action reservation on the coworker" do
    coworker.permission_rules.update!(capability: "coworker.spawn_chat", approval_policy: "confirm", actor: owner,
      constraints: { "max_spawns_per_run" => 1, "max_spawns_per_day" => 1 })
    tool_context = McpToolContext.from_server_context(context)
    actor = tool_context.agent_actor
    lock_held = false
    # Other catalog plugins build their own tool contexts while it resolves.
    allow(McpToolContext).to receive(:from_server_context).and_call_original
    allow(McpToolContext).to receive(:from_server_context).with(context).and_return(tool_context)

    allow(actor).to receive(:with_lock).and_wrap_original do |original, &block|
      original.call do
        lock_held = true
        block.call
      ensure
        lock_held = false
      end
    end
    allow(Mcp::Tools::AuthorizationSupport).to receive(:pending_coworker_plugin_approval).and_wrap_original do |original, *args, **kwargs|
      expect(lock_held).to eq(true)
      original.call(*args, **kwargs)
    end

    expect(described_class.call(prompt: "Reserve the last slot", server_context: context)).not_to be_error
    expect(actor).to have_received(:with_lock).once
    expect(chat.pending_actions.where(action: "spawn_coworker_chat")).to contain_exactly(an_object_having_attributes(state: "pending"))
  end

  # NY12 (decided A): approval_effect is honoured because this tool's card is
  # a registered pending action, named after the tool.
  it "creates its card as its own registered pending action" do
    expect(PendingActions.for("spawn_coworker_chat")).to be < PendingActions::AuthorizedToolCall

    response = described_class.call(prompt: "Investigate", server_context: context)
    action = chat.pending_actions.find(payload(response).fetch("pending_action_id"))

    expect(action.action).to eq("spawn_coworker_chat")
    expect(action.payload).to include("tool_name" => "spawn_coworker_chat")
  end
end
