require "rails_helper"

RSpec.describe Coworkers::ChatToolSet do
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let_it_be(:chat) { ChatSession.create!(user: owner, repository: repository, title: "Maya") }

  before { PluginRecord.find_by!(name: "coworkers").update!(enabled: true) }

  it "advertises messaging, owner-thread replies, scheduling, and workspace tools only on the essential coworker surface" do
    expect(chat_tool_sets).to include(described_class)
    expect(Mcp::ChatToolParity.provider_exceptions(described_class))
      .to contain_exactly(have_attributes(reason_code: "coworker_identity_lifecycle", owner: "coworkers"))
    expect(described_class.chat_parity_participant).to eq(Coworkers::ChatParity)
    expect(described_class.available_for?(chat, tier: :essential)).to be(false)
    expect(described_class.available_for_coworker?(chat, tier: :essential)).to be(true)
    expect(described_class.available_for_coworker?(chat, tier: :deferred)).to be(false)

    expect(described_class.tool_definitions(tier: :deferred).pluck(:name)).to include(
      "list_coworkers", "list_coworker_grants", "read_coworker", "propose_coworker", "propose_coworker_grants"
    )

    definitions = described_class.tool_definitions(tier: :essential)
    expect(definitions).to include(
      include(name: "message_coworker", coworker_safe: true, capability: "coworker.message", mutation: true),
      include(name: "reply_in_chat_thread", coworker_safe: true, capability: "chat.reply_owner_thread", ungated: true, mutation: true),
      include(name: "run_coworker_job", coworker_safe: true, capability: "coworker.run_job", mutation: true),
      include(name: "manage_coworker_schedule", coworker_safe: true, capability: "schedule.manage_self", mutation: true),
      include(name: "write_coworker_file", coworker_safe: true, capability: "workspace.files", ungated: false, mutation: true),
      include(name: "edit_coworker_file", coworker_safe: true, capability: "workspace.files", mutation: true),
      include(name: "move_coworker_file", coworker_safe: true, capability: "workspace.files", mutation: true),
      include(name: "delete_coworker_file", coworker_safe: true, capability: "workspace.files", mutation: true),
      include(name: "inspect_coworker_environment", coworker_safe: true,
                capability: Coworkers::EnvironmentPermissionProvider::CAPABILITY, mutation: false),
      include(name: "request_coworker_environment_build", coworker_safe: true,
              capability: Coworkers::EnvironmentPermissionProvider::CAPABILITY, mutation: true),
      include(name: "request_coworker_environment_publication", coworker_safe: true,
              capability: Coworkers::EnvironmentPermissionProvider::CAPABILITY, mutation: true),
      include(name: "request_coworker_environment_rollback", coworker_safe: true,
              capability: Coworkers::EnvironmentPermissionProvider::CAPABILITY, mutation: true)
    )
    expect(described_class.tool_definitions(tier: :deferred).pluck(:name)).not_to include("message_coworker")
  end

  def link_chat
    sender = Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya", workspace_repo: repository.remote_url)
    Coworkers::Chat.create!(coworker: sender, chat_session: chat, role: "main")
    sender
  end

  it "dispatches reply_in_chat_thread through the reply-only tool" do
    link_chat
    origin = ChatSession.create!(user: owner)
    thread = ChatBridgeThread.create!(origin_chat_session: origin, target_chat_session: chat, opened_by_user: owner)

    result = described_class.new.handle("reply_in_chat_thread", { "thread_id" => thread.id, "text" => "Done" }, { chat_session: chat })

    expect(result).not_to be_error
    expect(ChatWakeup.where(chat_session: origin).sole.prompt).to eq("Done")
  end

  it "dispatches workspace operations through the plugin-owned tools" do
    link_chat
    Dir.mktmpdir do |root|
      allow(Syrus::Host::ChatWorkspaces).to receive(:repo_path_for).and_call_original
      allow(Syrus::Host::ChatWorkspaces).to receive(:repo_path_for).with(chat, repository).and_return(Pathname(root))

      result = described_class.new.handle("write_coworker_file", { "path" => "SOUL.md", "content" => "updated" }, { chat_session: chat })

      expect(result).not_to be_error
      expect(File.read(File.join(root, "SOUL.md"))).to eq("updated")
    end
  end

  it "dispatches message_coworker through the plugin-owned tool" do
    sender = link_chat
    receiver = Coworkers::Coworker.create!(owner_user: owner, name: "Rin", handle: "rin", workspace_repo: repository.remote_url)
    message = chat.messages.create!(role: "user", content: { "text" => "Start" }, skip_turn_trigger: true)

    expect {
      result = described_class.new.handle("message_coworker", { "handle" => "rin", "text" => "Hello" },
        { chat_session: chat, current_message: message })
      expect(result).not_to be_error
    }.to have_enqueued_job(Coworkers::MessageDeliveryJob).with(sender.id, receiver.id, "Hello",
      hash_including("origin_turn_id" => message.id))
  end
end
