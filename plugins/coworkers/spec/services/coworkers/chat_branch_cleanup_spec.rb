require "rails_helper"

RSpec.describe Coworkers::ChatBranchCleanup do
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let_it_be(:coworker) { Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-clean", workspace_repo: repository.remote_url) }
  let_it_be(:chat) { ChatSession.create!(user: owner) }
  let_it_be(:link) { Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main") }
  let(:branch) { "coworkers/chat/#{coworker.id}-#{chat.id}" }
  let(:git) { GitRunner.new }
  let(:remote) { Coworkers::RemoteWorkspace.for_coworker(coworker, git:, authenticated_url: @bare) }
  let(:identity) { Coworkers::GitIdentity.new(name: coworker.name, handle: coworker.handle) }

  around do |example|
    Dir.mktmpdir("chat-branches") do |root|
      @bare = File.join(root, "remote.git")
      GitRunner.new.run("init", "--bare", @bare)
      example.run
    end
  end

  before do
    @original = remote.seed!(branch:, files: { "notes.md" => "saved" }, identity:)
  end

  it "compare-and-deletes the chat branch" do
    expect(described_class.call(link, remote:)).to eq(:deleted)
    expect(remote.branch_sha(branch)).to be_nil
  end

  it "retains a branch that advances after cleanup reads its tip" do
    replacement = remote.seed!(branch: "coworkers/maya-clean", files: { "notes.md" => "new" }, identity:)
    allow(git).to receive(:run).and_wrap_original do |original, *args, **options|
      result = original.call(*args, **options)
      if args.first == "ls-remote" && result.include?(@original)
        GitRunner.new.run("update-ref", "refs/heads/#{branch}", replacement, chdir: @bare)
      end
      result
    end

    expect(described_class.call(link, remote:)).to eq(:retained)
    expect(remote.branch_sha(branch)).to eq(replacement)
  end

  it "retains a chat branch with an unresolved conflict" do
    Coworkers::WorkspaceConflict.create!(chat_session: chat, repository:, source_branch: branch,
      files: [ "notes.md" ], versions: { "notes.md" => "conflict" }, expires_at: 1.hour.from_now)

    expect(described_class.call(link, remote:)).to eq(:retained)
    expect(remote.branch_sha(branch)).to eq(@original)
  end

  it "retains a chat branch carrying an unsaved workspace" do
    link.update!(unsaved_workspace_branch: branch, unsaved_workspace_path: "/tmp/recovery",
      unsaved_workspace_operation: "chat_branch", unsaved_workspace_attempt_count: 1)

    expect(described_class.call(link, remote:)).to eq(:retained)
    expect(remote.branch_sha(branch)).to eq(@original)
  end


  it "retains the branch when the recorded workspace remote is invalid" do
    coworker.update_column(:workspace_repo, "")

    expect(described_class.call(link)).to eq(:retained)
  end
end
