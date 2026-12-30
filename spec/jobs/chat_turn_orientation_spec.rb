require "rails_helper"

# The seam, not any particular plugin: core asks whoever owns an incoming
# message how the turn should open, and a plugin that claims one replaces the
# user's text for that turn.
RSpec.describe "ChatTurnJob plugin turn orientation" do
  let(:user) { Factories.user(claude_oauth_token: "oat-test") }
  let(:chat) { ChatSession.create!(user: user, chat_provider: "claude") }
  let(:message) { ChatMessage.create!(chat_session: chat, role: "user", content: { "text" => "orientation test note" }) }

  def prompt_for_turn(input = message)
    prompt = nil
    previous = ChatTurnJob.agent_runner
    ChatTurnJob.agent_runner = lambda do |**request|
      prompt = request.fetch(:prompt)
      AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
        is_error: false, outcome: "success", final_text: "Done", session_id: nil)
    end
    Dir.mktmpdir("chat-orientation") do |dir|
      chat.update!(workspace_path: dir)
      ChatTurnJob.perform_now(chat.id, input.id)
    end
    expect(prompt).to be_present
    prompt
  ensure
    ChatTurnJob.agent_runner = previous
  end

  # Only this extension point is stubbed; everything else the job reaches for
  # keeps its real providers.
  def stub_orientation_providers(providers = [])
    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions).and_call_original
    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions).with(:turn_orientations).and_return(providers)
  end

  def provider(&block)
    Module.new do
      include Syrus::Plugin::ChatTurnOrientation
      define_singleton_method(:chat_turn_orientation) { |chat_session:, message:, user_note:| block.call(user_note) }
    end
  end

  it "keeps the original note when no plugin claims the message" do
    stub_orientation_providers([])

    expect(prompt_for_turn).to include(message.content.fetch("text"))
  end

  it "uses the first provider that claims the message" do
    stub_orientation_providers([ provider { nil }, provider { |note| "oriented: #{note}" }, provider { "never reached" } ])

    prompt = prompt_for_turn
    expect(prompt).to include("oriented: orientation test note")
    expect(prompt).not_to include("never reached")
  end

  # A provider that cannot orient the turn must not cost the user their turn.
  it "falls through to a normal turn when a provider raises" do
    stub_orientation_providers([ provider { raise "boom" }, provider { "recovered" } ])

    expect(prompt_for_turn).to include("recovered")
  end

  it "continues the turn when a family provider fails during dispatch", :reset_plugin_registry do
    Syrus::Plugin::ChatIntegration.restore_definition!
    bad = Class.new do
      def self.key = "bad_orientation_family"
      def self.display_name = "Bad orientation family"
      def self.turn_orientations(_context) = raise("broken family dispatch")
    end
    recovered = provider { "recovered" }
    good = Class.new do
      define_singleton_method(:key) { "good_orientation_family" }
      define_singleton_method(:display_name) { "Good orientation family" }
      define_singleton_method(:turn_orientations) { |_context| recovered }
    end
    stub_const("BadOrientationFamily", bad)
    stub_const("GoodOrientationFamily", good)
    [ [ "bad_orientation_family", "BadOrientationFamily" ], [ "good_orientation_family", "GoodOrientationFamily" ] ].each do |name, provider_name|
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name:, version: "1", provides: {}, family_provides: [
        Syrus::Plugin::FamilyDeclaration.build(
          family: :chat_integration, provider: provider_name, provisional: %i[turn_orientations]
        )
      ])
    end

    expect(prompt_for_turn).to include("recovered")
  end

  it "treats a blank answer as no claim" do
    stub_orientation_providers([ provider { "  " }, provider { "claimed" } ])

    expect(prompt_for_turn).to include("claimed")
  end

  it "includes cross-chat provenance in the built prompt for a bridged turn" do
    origin_chat = ChatSession.create!(user: user, title: "Release planning")
    thread = ChatBridgeThread.create!(origin_chat_session: origin_chat, target_chat_session: chat, opened_by_user: user)
    bridged_message = ChatMessage.create!(
      chat_session: chat,
      role: "user",
      content: {
        "text" => "Can you check the deploy blocker?",
        "requested_by" => "cross_chat",
        "origin_chat_session_id" => origin_chat.id,
        "thread_id" => thread.id
      }
    )
    prompt = prompt_for_turn(bridged_message)

    expect(prompt).to include("Cross-chat bridge message")
    expect(prompt).to include("Origin chat: ##{origin_chat.id} (Release planning)")
    expect(prompt).to include("Bridge thread: ##{thread.id}")
    expect(prompt).to include("not typed directly by the human operator")
    expect(prompt).to include("Message:\nCan you check the deploy blocker?")
  end

  it "does not include cross-chat provenance in the built prompt for a normal user turn" do
    prompt = prompt_for_turn(message)

    expect(prompt).not_to include("Cross-chat bridge message")
    expect(prompt).not_to include("not typed directly by the human operator")
  end

  it "tells a coworker to use the reply tool for a bridged turn" do
    coworker = instance_double("Coworkers::Coworker", kind: "coworker")
    chat.define_singleton_method(:coworker) { coworker }
    origin_chat = ChatSession.create!(user: user, title: "Owner chat")
    thread = ChatBridgeThread.create!(origin_chat_session: origin_chat, target_chat_session: chat, opened_by_user: user)
    bridged_message = ChatMessage.create!(
      chat_session: chat,
      role: "user",
      content: { "text" => "Any update?", "requested_by" => "cross_chat", "thread_id" => thread.id }
    )

    prompt = ChatSession::CrossChatTurnOrientation.chat_turn_orientation(
      chat_session: chat, message: bridged_message, user_note: "Any update?"
    )

    expect(prompt).to include("call `reply_in_chat_thread` with that thread id")
    expect(prompt).to include("Plain text written only in this coworker chat is not delivered")
    expect(prompt).to include("bridge thread ##{thread.id}")
  end
end
