require "rails_helper"

RSpec.describe ChatLoopScheduler do
  it "qualifies replayed loop instructions with the owner's latest direction" do
    user = Factories.user
    chat = ChatSession.create!(user: user)
    command = ChatLoopCommand.new(chat_session: chat, user: user)
    loop_record = command.call("/loop 5m Survey every Job").chat_loop
    loop_record.update!(iteration_count: 2)
    chat.update!(turn_in_flight: true)

    described_class.fire!(loop_record)

    content = chat.chat_queued_messages.pending.sole.content
    expect(content).to include("loop_iteration" => 3, "chat_loop_id" => loop_record.id)

    expect(content.fetch("internal_prompt")).to include(
      "Survey every Job", "unless the chat's owner has told you otherwise"
    )
  end
end
