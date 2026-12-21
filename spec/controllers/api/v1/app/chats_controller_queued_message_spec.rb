require "rails_helper"

RSpec.describe Api::V1::App::ChatsController do
  include ActiveJob::TestHelper

  it "promotes through the locked idle decision when the controller instance is stale" do
    user = Factories.user
    chat = ChatSession.create!(user: user, turn_in_flight: true)
    stale_chat = ChatSession.find(chat.id)
    chat.update!(turn_in_flight: false)

    controller = described_class.new
    allow(controller).to receive(:find_chat_session).and_return(stale_chat)
    allow(controller).to receive(:message_text).and_return("Do the next thing")
    allow(controller).to receive(:message_has_attachments?).and_return(false)
    allow(controller).to receive(:message_content).and_return({ "text" => "Do the next thing" })
    allow(controller).to receive(:performed?).and_return(false)
    allow(controller).to receive(:params).and_return(ActionController::Parameters.new)
    allow(controller).to receive(:first_user_message).and_return(nil)
    allow(controller).to receive(:chat_mutation_payload).and_return({})
    allow(controller).to receive(:render)

    Current.api_user = user
    expect {
      controller.send(:enqueue_message)
    }.to change(ChatMessage, :count).by(1).and have_enqueued_job(ChatTurnJob)

    queued = chat.chat_queued_messages.sole
    expect(queued.delivered_at).to be_present
    expect(chat.reload.queued_messages).to be_empty
    expect(chat.messages.last.content).to eq("text" => "Do the next thing")
  ensure
    Current.reset
  end
end
