require "rails_helper"

RSpec.describe "API: chat loop commands", type: :request do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user(claude_oauth_token: "oat-test") }
  let_it_be(:chat) { ChatSession.create!(user: user) }

  before do
    sign_in_as(user)
    clear_enqueued_jobs
  end

  it "intercepts an immediate loop command before it reaches the model" do
    post "/api/v1/app/chats/#{chat.id}/message", params: {
      chat_message: { text: "/loop Check the active work and continue if needed" }
    }

    expect(response).to have_http_status(:ok)
    loop_record = chat.chat_loops.last
    expect(loop_record).to have_attributes(
      prompt: "Check the active work and continue if needed",
      cadence: "immediate",
      status: "active"
    )
    expect(chat.messages.last.content).to include(
      "chat_loop_id" => loop_record.id,
      "original_prompt" => loop_record.prompt
    )
    expect(chat.messages.pluck(:content)).to all(satisfy { |content| content.to_json.exclude?("/loop Check") })
  end

  it "starts a periodic loop without launching a turn before its interval" do
    post "/api/v1/app/chats/#{chat.id}/message", params: {
      chat_message: { text: "/loop 5m Check CI and address failures" }
    }

    expect(response).to have_http_status(:ok)
    expect(chat.chat_loops.last).to have_attributes(
      prompt: "Check CI and address failures",
      cadence: "periodic",
      interval_seconds: 300,
      status: "active"
    )
    expect(chat.messages).to be_empty
    expect(ChatTurnJob).not_to have_been_enqueued
    expect(ChatLoopFireJob).to have_been_enqueued.with(chat.chat_loops.last.id, kind_of(String))
  end
end
