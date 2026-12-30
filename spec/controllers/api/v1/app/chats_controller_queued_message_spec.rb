require "rails_helper"

RSpec.describe Api::V1::App::ChatsController do
  include ActiveJob::TestHelper

  it "promotes through the locked idle decision when the controller instance is stale" do
    user = Factories.user
    chat = ChatSession.create!(user: user, title: "Next steps", turn_in_flight: true)
    stale_chat = ChatSession.find(chat.id)
    chat.update!(turn_in_flight: false)

    controller = described_class.new
    controller.request = ActionDispatch::TestRequest.create
    controller.set_response!(ActionDispatch::TestResponse.new)
    controller.params = { id: chat.id, content: "Do the next thing" }
    # The turn finished after the controller read the session.
    allow(controller).to receive(:find_chat_session).and_return(stale_chat)

    Current.api_user = user
    expect {
      controller.enqueue_message
    }.to change(ChatMessage, :count).by(1).and have_enqueued_job(ChatTurnJob)

    queued = chat.chat_queued_messages.sole
    expect(queued.delivered_at).to be_present
    expect(chat.reload.queued_messages).to be_empty
    expect(chat.messages.last.content).to eq("text" => "Do the next thing")
  ensure
    Current.reset
  end
end
