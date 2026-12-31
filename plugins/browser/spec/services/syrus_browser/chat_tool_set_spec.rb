require "rails_helper"
require_relative "../../support/browser_mcp"

RSpec.describe SyrusBrowser::ChatToolSet do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  it "is shared with coworker chats, including visual review tools" do
    expect(Mcp::ChatToolParity.plugin_exceptions([ described_class ])).to be_empty
    expect(Mcp::ChatToolParity.plugin_report([ described_class ])).to eq([])
    names = described_class.tool_definitions(tier: :deferred).map { |definition| definition.fetch(:name) }
    expect(names).to include("run_visual_review", "run_visual_diff")
    expect(described_class.tool_definitions(tier: :deferred))
      .to all(satisfy { |definition| Mcp::ChatToolParity.plugin_definition_in_context?(definition, :coworker, provider: described_class) })
  end

  it "is offered to a coworker chat even with no browser runtime session, which errors precisely on use" do
    chat = ChatSession.create!(user: user, repository: repository, mode: "planning")
    context = McpToolContext.from_chat_session(chat)
    allow(context).to receive(:role).and_return(AgentRole::COWORKER_CHAT)
    allow(McpToolContext).to receive(:from_chat_session).and_call_original
    allow(McpToolContext).to receive(:from_chat_session).with(chat).and_return(context)

    expect(described_class.available_for?(chat, tier: :essential)).to be true
    expect { SyrusBrowser::SessionContext.resolve(chat_session: chat) }
      .to raise_error(SyrusBrowser::SessionContext::NoActiveSessionError)
  end

  describe ".available_for?" do
    it "is available for a Coding Mode chat at essential/deferred tiers" do
      chat = ChatSession.create!(user: user, repository: repository, mode: "coding")

      expect(described_class.available_for?(chat, tier: :essential)).to be true
      expect(described_class.available_for?(chat, tier: :deferred)).to be true
    end

    it "is available for a planning chat, which can start its own runtime session" do
      chat = ChatSession.create!(user: user, repository: repository, mode: "planning")

      expect(described_class.available_for?(chat, tier: :essential)).to be true
    end

    it "is not available for a Local Mode chat" do
      chat = ChatSession.create!(user: user, repository: repository, mode: "local")

      expect(described_class.available_for?(chat, tier: :essential)).to be false
    end

    it "is not available outside the essential/deferred tiers" do
      chat = ChatSession.create!(user: user, repository: repository, mode: "coding")

      expect(described_class.available_for?(chat, tier: :evaluator)).to be false
    end
  end

  describe ".tool_definitions" do
    it "exposes the same tool set as the workflow McpToolSet" do
      expect(described_class.tool_definitions(tier: :essential).map { |d| d[:name] })
        .to match_array(SyrusBrowser::McpToolSet.tool_definitions.map { |d| d[:name] })
    end

    it "attaches scoped permission descriptors to every browser tool" do
      definitions = described_class.tool_definitions(tier: :essential)

      expect(definitions).to all(include(:capability_descriptor))
      expect(definitions.to_h { |definition| [ definition[:name], definition[:capability_descriptor].capability ] })
        .to include(
          "browser_navigate" => "browser.navigate@v1",
          "browser_evaluate" => "browser.execute@v1",
          "browser_file_upload" => "browser.upload@v1",
          "browser_drop" => "browser.upload@v1"
        )
    end

    it "classifies visual workflow requests as essential confirmation-card creation" do
      definitions = described_class.tool_definitions(tier: :deferred).index_by { |definition| definition[:name] }

      %w[run_visual_review run_visual_diff].each do |name|
        expect(definitions.fetch(name).fetch(:capability_descriptor)).to be_essential
      end
    end
  end

  describe "#handle" do
    include_context "browser MCP transport"

    it "returns the browser snapshot and a fresh token for the chat's runtime session" do
      chat = ChatSession.create!(user: user, repository: repository, mode: "coding")
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat, workspace_ref: "/workspace",
        provider_key: "browser", display_name: "Browser", state: "running"
      )
      allow_any_instance_of(SyrusBrowser::RuntimeSessionProvider).to receive(:session_live?).and_return(true)
      allow(client).to receive(:call_tool).and_return(
        { "result" => { "content" => [ { "type" => "text", "text" => "accessibility tree" } ] } }
      )

      result = described_class.new.handle("browser_snapshot", {}, { chat_session: chat })

      expect(result).not_to be_error
      expect(result.content).to include({ type: "text", text: "accessibility tree" })
      token = result.content.filter_map { |item| item[:text][/snapshot-[\w-]+/] }.find do |candidate|
        SyrusBrowser::SnapshotFreshness.current?("runtime_session:#{session.id}", candidate)
      end
      expect(token).to be_present
    end
  end
end
