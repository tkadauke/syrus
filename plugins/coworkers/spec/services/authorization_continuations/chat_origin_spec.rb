require "rails_helper"

RSpec.describe AuthorizationContinuations::ChatOrigin do
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let_it_be(:coworker) do
    Coworkers::Coworker.create!(
      owner_user: owner, name: "Maya", handle: "maya-auth-continuation",
      workspace_repo: repository.remote_url
    )
  end
  let_it_be(:chat) { ChatSession.create!(user: owner, repository:, title: "Maya") }

  before { Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main") }

  it "gives coworker chats the interactive authorization-continuation contract" do
    request = ChatPendingAction.new(origin: chat, subject: coworker, user: owner, request_kind: "authorization_request")
    payload = {
      "type" => "authorization_continuation",
      "outcome" => "approved",
      "tool_result" => { "value" => 7 }
    }
    described_class.new(chat).deliver!(payload, request:)

    queued = chat.chat_queued_messages.sole
    expect(queued.promoted_role).to eq("system")
    expect(queued.content.fetch("internal_prompt")).to include(
      "Syrus authorization-continuation control event, not operator-authored chat text",
      "Resume the operator's original task",
      "do not execute that call again",
      "Do not ask a generic readiness question"
    )
  end
end
