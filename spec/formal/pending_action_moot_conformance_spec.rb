require "rails_helper"

# Conformance for PendingActionMoot. The fixture covers each way an
# unexecuted request becomes moot. It drives the real locked transitions,
# observes the card through the production payload serializer, and retries the
# real confirmation entry point after cancellation.
RSpec.describe "PendingActionMoot model conformance" do
  cases = FormalConformance.cases("pending_action_moot")

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  it "covers withdrawal, lapse, supersession, and a repair precondition lapse" do
    expect(cases.pluck("event")).to match_array(%w[withdraw lapse supersede precondition_lapse])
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
        error = if event == "precondition_lapse"
          PendingActions::PreconditionMoot.new("repair is no longer available", reason_code: :repair_unavailable)
        else
          PendingActions::AuthorizationLapsed.new("#{event} before approval")
        end
        action.fail_confirmation!(error)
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
