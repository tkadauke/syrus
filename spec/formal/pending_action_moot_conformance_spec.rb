require "rails_helper"

# Conformance for PendingActionMoot. The fixture covers each way an
# unexecuted request becomes moot. It drives the real locked transitions,
# observes the card through the production payload serializer, and retries the
# real confirmation entry point after cancellation.
RSpec.describe "PendingActionMoot model conformance" do
  cases = FormalConformance.cases("pending_action_moot")

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  it "covers withdrawal, lapse, and supersession" do
    expect(cases.pluck("event")).to match_array(%w[withdraw lapse supersede])
  end

  cases.each do |example|
    event, state, card_pending, can_confirm =
      example.values_at("event", "state", "card_pending", "can_confirm")

    it "conforms after #{event}" do
      action = chat_session.pending_actions.create!(action: "pause_landing_queue", payload: {})
      message = chat_session.messages.create!(
        role: "tool_use", tool_name: "pause_landing_queue", pending_action: action,
        content: { "text" => "Pause it?" }
      )

      if event == "withdraw"
        expect(action.cancel!(user: user)).to be(true)
      else
        expect(action.start_confirmation!(status: "queued", step: "Waiting...")).to be(true)
        action.fail_confirmation!(PendingActions::AuthorizationLapsed.new("#{event} before approval"))
      end

      action.reload
      payload = App::ChatMessagePayload.messages([ message.reload ], repository: repository).sole

      expect(action.state).to eq(state)
      expect(payload[:pending_action].present?).to eq(card_pending)
      expect(action.start_confirmation!(status: "queued", step: "Too late")).to eq(can_confirm)
      expect(action).not_to be_failed
    end
  end
end
