require "rails_helper"
RSpec.describe Coworkers::WorkspaceSaveRetryJob do
  it "ignores a superseded retry token" do
    owner = Factories.user
    repository = Factories.repository(user: owner)
    coworker = Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-retry", workspace_repo: repository.remote_url)
    chat = ChatSession.create!(user: owner, repository:)
    link = Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main",
      unsaved_workspace_branch: "coworkers/maya-retry", unsaved_workspace_operation: "home_branch")
    state = Coworkers::UnsavedWorkspace.new(chat)
    state.schedule_manual_retry!
    old_token = link.reload.unsaved_workspace_retry_token
    state.schedule_manual_retry!
    replacement = link.reload.unsaved_workspace_retry_token
    expect(replacement).not_to eq(old_token)

    expect { described_class.perform_now(link.id, old_token) }
      .not_to change { link.reload.unsaved_workspace_retry_scheduled_at }
    expect(state.begin_retry!(replacement)).to be(true)
  end
end
