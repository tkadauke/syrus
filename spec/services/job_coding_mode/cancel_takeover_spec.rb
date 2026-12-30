require "rails_helper"

RSpec.describe JobCodingMode::CancelTakeover do
  it "releases an open-PR Job branch locally without deleting it remotely" do
    allow(Feature).to receive(:coding_mode_enabled?).and_return(true)
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user, owner: "acme", name: "widgets")
    job = Factories.job_record(
      user: user,
      repository: repository,
      state: "implemented",
      branch_name: "syrus/fix-login-1",
      pr_number: 42
    )
    chat_session = ChatSession.create!(user: user, repository: repository, mode: "coding")
    checkout = ChatWorkspace.repo_path_for(chat_session, repository)
    FileUtils.mkdir_p(checkout.join(".git"))
    pushes = []
    git = GitRunner.new
    allow(git).to receive(:run) do |*args, **|
      pushes << args if args.first == "push"
      ""
    end
    allow(GitRunner).to receive(:new).and_return(git)
    allow(ChatWorkspace).to receive(:ensure_job_branch_checkout!) do |session, _, branch|
      session.update_columns(coding_checkout_branch: branch)
    end
    deletion = stub_request(:delete, %r{/git/refs/heads/}).to_return(status: 204)

    JobCodingMode::Takeover.call(job: job, user: user, chat_session: chat_session)
    described_class.call(chat_session: chat_session, repository: repository)

    expect(pushes).not_to include(a_collection_including("--delete", job.branch_name))
    expect(deletion).not_to have_been_requested
    expect(job.reload).to be_implemented
    expect(chat_session.reload.coding_checkout_branch).to be_nil
  end

  it "deletes an unowned scratch Coding Mode branch through the ownership gate" do
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user, owner: "acme", name: "widgets")
    chat_session = ChatSession.create!(
      user: user,
      repository: repository,
      mode: "coding",
      coding_checkout_branch: "syrus/chat-1"
    )
    checkout = ChatWorkspace.repo_path_for(chat_session, repository)
    FileUtils.mkdir_p(checkout.join(".git"))
    git = GitRunner.new
    allow(git).to receive(:run).and_return("")
    allow(GitRunner).to receive(:new).and_return(git)
    head = "https://api.github.com/repos/acme/widgets/git/refs/heads/syrus/chat-1"
    stub_request(:get, head).to_return_json(body: { object: { sha: "scratch-sha" } })
    stub_request(:get, %r{/repos/acme/widgets/pulls}).to_return_json(body: [])
    deletion = stub_request(:delete, head).to_return(status: 204)

    ChatWorkspace.cancel_coding_checkout!(chat_session, repository)

    expect(deletion).to have_been_requested
    expect(chat_session.reload.coding_checkout_branch).to be_nil
  end
end
