require "rails_helper"

# Conformance for InvocationLiveness.runAuthorizes/chatAuthorizes. Each fixture
# case calls the real private validation methods with the exact facts the model
# names; surrounding signature, lookup, worker, and claim checks are covered by
# McpInvocationContext's service specs and deliberately precede this decision.
RSpec.describe "InvocationLiveness model conformance" do
  cases = FormalConformance.cases("invocation_liveness")

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:chat_session) { ChatSession.create!(user:, repository:) }
  let!(:fallback_message) { chat_session.messages.create!(role: "user", content: { "text" => "current" }) }
  let!(:other_message) { chat_session.messages.create!(role: "assistant", content: { "text" => "other" }) }

  it "covers every combination in the model domain" do
    expect(cases.count { |c| c.fetch("surface") == "run" }).to eq(6)
    expect(cases.count { |c| c.fetch("surface") == "chat" }).to eq(64)
  end

  cases.each_with_index do |example, index|
    it "matches the Ruby liveness decision for fixture case #{index + 1}" do
      payload = { "exp" => example.fetch("expired") ? 0 : 1.hour.from_now.to_i }

      ruby_authorized = if example.fetch("surface") == "run"
        state = example.fetch("active") ? Run::ACTIVE_STATES.first : "succeeded"
        run = instance_double(Run, id: 123, terminal?: example.fetch("terminal"), state:,
          finished_at: example.fetch("terminal") ? Time.current : nil)
        allow(McpInvocationContext).to receive(:record_rejected_after_end!)
        begin
          McpInvocationContext.send(:validate_run_expiry!, payload, run)
          true
        rescue McpInvocationContext::Expired
          false
        end
      else
        current_message_id = if example.fetch("recorded")
          example.fetch("recorded_matches") ? 10 : 11
        end
        token_message_id = if example.fetch("recorded")
          10
        elsif example.fetch("fallback_matches")
          fallback_message.id
        else
          other_message.id
        end
        chat = instance_double(
          ChatSession,
          current_turn_message_id: current_message_id,
          turn_in_flight?: example.fetch("live"),
          agent_busy?: false,
          messages: chat_session.messages
        )
        payload["current_message_id"] = token_message_id if example.fetch("turn_scoped")
        begin
          McpInvocationContext.send(:validate_expiry!, payload)
          McpInvocationContext.send(:validate_chat_turn_active!, payload, chat)
          true
        rescue McpInvocationContext::Expired, McpInvocationContext::TurnEnded
          false
        end
      end

      expect(ruby_authorized).to eq(example.fetch("authorized"))
    end
  end
end
