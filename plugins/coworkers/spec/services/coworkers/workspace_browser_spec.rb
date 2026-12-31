require "rails_helper"

RSpec.describe Coworkers::WorkspaceBrowser do
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner, owner: "acme", name: "workspace") }
  let_it_be(:coworker) { Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-browser", workspace_repo: repository.remote_url) }

  it "drops cached conflict evidence when the recorded chat branch no longer exists" do
    chat = ChatSession.create!(user: owner)
    Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")
    chat.messages.create!(
      role: "system",
      content: { "text" => "conflict", "coworker_workspace_conflict" => {
        "branch" => "coworkers/chat/#{coworker.id}-#{chat.id}", "files" => [ "notes.md" ]
      } }
    )
    stub_repository_content(repository, ref: "coworkers/maya-browser", files: { "README.md" => "hello" })

    result = described_class.new(coworker: coworker, repository: repository, user: owner).call

    expect(result[:conflicts]).to be_empty
  end

  it "keeps failed conflicts visible until their recovery branch is resolved" do
    chat = ChatSession.create!(user: owner)
    Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")
    branch = "coworkers/chat/#{coworker.id}-#{chat.id}"
    Coworkers::WorkspaceConflict.create!(chat_session: chat, repository:, source_branch: branch,
      files: [ "notes.md" ], versions: { "notes.md" => "conflict" }, state: "failed",
      notified_at: Time.current, expires_at: 1.minute.ago)
    stub_repository_content(repository, ref: "coworkers/maya-browser", files: { "README.md" => "home" })
    stub_repository_content(repository, ref: branch, files: { "README.md" => "branch" })

    result = described_class.new(coworker:, repository:, user: owner).call

    expect(result[:conflicts]).to contain_exactly(include(branch:, files: [ "notes.md" ]))
  end

  it "does not fetch or expose commit history" do
    stub_repository_content(repository, ref: "coworkers/maya-browser", files: { "README.md" => "hello" })

    result = described_class.new(coworker: coworker, repository: repository, user: owner).call

    expect(result).not_to have_key(:commits)
    expect(FakeRepositoryContentProvider.calls.none? { |call| call.first == :commits && call.last == 50 }).to be(true)
  end

  it "bounds workspace listings and marks omitted files as partial" do
    files = (Coworkers::WorkspaceBrowser::MAX_FILES + 1).times.to_h { |index| [ "file-#{index}.md", "content" ] }
    stub_repository_content(repository, ref: "coworkers/maya-browser", files: files)

    result = described_class.new(coworker: coworker, repository: repository, user: owner).call

    expect(result.fetch(:files).size).to eq(Coworkers::WorkspaceBrowser::MAX_FILES)
    expect(result.fetch(:partial)).to be(true)
  end
end
