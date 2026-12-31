require "rails_helper"
RSpec.describe Coworkers::WorkspaceSaveRetry do
  let(:owner) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }
  let(:chat) { ChatSession.create!(user: owner, repository:) }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-retry", workspace_repo: repository.remote_url)
  end
  let(:link) { Coworkers::Chat.create!(chat_session: chat, coworker:, role: "main") }

  around do |example|
    Dir.mktmpdir do |directory|
      @path = Pathname(directory)
      example.run
    end
  end

  before do
    git = GitRunner.new
    git.run("init", "--initial-branch=coworkers/maya-retry", @path.to_s)
    git.run("-c", "user.name=Maya", "-c", "user.email=maya@example.test", "commit", "--allow-empty", "-m", "base", chdir: @path.to_s)
    git.run("update-ref", "refs/remotes/origin/coworkers/maya-retry", "HEAD", chdir: @path.to_s)
    @path.join("notes.md").write("unsaved")
    allow(Syrus::Host::ChatWorkspaces).to receive(:repo_path_for).and_call_original
    allow(Syrus::Host::ChatWorkspaces).to receive(:repo_path_for).with(chat, repository).and_return(@path)
    allow(GithubClient).to receive(:for).and_call_original
    allow(GithubClient).to receive(:for).with(repository:, user: owner).and_return(Struct.new(:access_token).new("test"))
    allow(Syrus::Host::GitRunner).to receive(:new).and_call_original
    allow(Syrus::Host::GitRunner).to receive(:new).with(no_args).and_return(git)
    allow(git).to receive(:run).and_call_original
    allow(git).to receive(:run).with("push", any_args)
      .and_raise(GitRunner::GitError.new([ "push" ], 1, "transport unavailable", kind: :transport_transient))
    allow(Kernel).to receive(:sleep)
  end

  def expect_failed_retry(operation, branch)
    expect {
      expect(described_class.for(operation).perform(link)).to eq(:unsaved)
    }.not_to have_enqueued_job(Coworkers::WorkspaceSaveRetryJob)
    expect(link.reload).to have_attributes(unsaved_workspace_branch: branch, unsaved_workspace_operation: operation,
      unsaved_workspace_failure_kind: "transient", unsaved_workspace_retry_scheduled_at: nil)
  end

  it "retries the recorded chat operation" do
    expect_failed_retry("chat_branch", "coworkers/chat/#{coworker.id}-#{chat.id}")
  end

  it "retries the recorded home operation" do
    expect_failed_retry("home_branch", "coworkers/#{coworker.handle}")
  end
end
