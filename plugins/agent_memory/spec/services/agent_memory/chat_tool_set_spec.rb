require "rails_helper"

RSpec.describe AgentMemory::ChatToolSet do
  let_it_be(:bootstrap_admin) { Factories.user(admin: true) }
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  before do
    PluginRecord.find_or_create_by!(name: "agent_memory").update!(enabled: true, disableable: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
  end

  def with_coworker_chat
    coworker = Coworkers::Coworker.create!(
      owner_user: user, name: "Maya", handle: "maya-memory", workspace_repo: repository.remote_url
    )
    Coworkers::Chat.create!(coworker:, chat_session:, role: "main")
    scope = Syrus::EffectScope.new(label: "memory tool coworker spec")
    Coworkers::ChatExtension.install_into(scope)
    expect(McpToolContext.from_chat_session(chat_session.reload).role).to eq(AgentRole::COWORKER_CHAT)
    yield
  ensure
    scope&.dispose
  end

  it "returns the ordinary chat definitions for a coworker chat" do
    with_coworker_chat do
      definitions = %i[essential deferred].flat_map do |tier|
        described_class.tool_definitions(tier:, chat_session:)
      end

      expect(definitions).to all(include(admin_only: false))
      expect(definitions.pluck(:name)).to include(
        "write_memory", "read_memory", "search_memories", "list_memories", "delete_memory",
        "publish_memory", "unpublish_memory"
      )
      expect(definitions.pluck(:name)).not_to include("admin_read_memory_audit_history")
    end
  end

  it "gates the admin audit tool on the owner being an admin, in every context" do
    admin_chat = ChatSession.create!(user: bootstrap_admin, repository: Factories.repository(user: bootstrap_admin))

    definitions = described_class.tool_definitions(tier: :essential, chat_session: admin_chat)
    audit = definitions.find { |definition| definition.fetch(:name) == "admin_read_memory_audit_history" }

    expect(audit).to include(admin_only: true)
    expect(Mcp::ChatToolParity.plugin_definition_in_context?(audit, :coworker)).to be(false)
    expect(Mcp::ChatToolParity.plugin_definition_in_context?(audit, :coworker, user: bootstrap_admin)).to be(true)
  end

  it "marks inherited memory writes as mutations for canonical permission gating" do
    definitions = %i[essential deferred].flat_map do |tier|
      described_class.tool_definitions(tier: tier, chat_session: chat_session)
    end.index_by { |definition| definition.fetch(:name) }

    expect(definitions.values_at("write_memory", "delete_memory", "publish_memory", "unpublish_memory"))
      .to all(include(mutation: true))
    expect(definitions.values_at("read_memory", "search_memories", "list_memories"))
      .to all(include(mutation: false))
  end

  it "withholds Agent Memory tools when the chat owner selected another provider" do
    user.update!(memory_store_provider: "cognitum")

    expect(described_class.available_for?(chat_session, tier: :essential)).to be(false)
    expect(described_class.available_for?(chat_session, tier: :deferred)).to be(false)
  end

  it "classifies every non-admin ordinary memory chat tool in the coworker catalog" do
    with_coworker_chat do
      expected = described_class.tool_definitions(tier: nil).reject { |tool| tool[:admin_only] }.pluck(:name)
      descriptors = Mcp::CoworkerToolCatalog.all(chat_session: chat_session)
        .select { |descriptor| expected.include?(descriptor.tool_name) }

      expect(expected).not_to be_empty
      expect(descriptors.map(&:tool_name)).to contain_exactly(*expected)
      expect(descriptors).to all(have_attributes(availability_state: :available))
    end
  end
end
