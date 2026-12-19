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
    git = instance_double(GitRunner)
    allow(git).to receive(:run) do |*args, **|
      pushes << args if args.first == "push"
      ""
    end
    allow(GitRunner).to receive(:new).and_return(git)
    allow(ChatWorkspace).to receive(:ensure_job_branch_checkout!) do |session, _, branch|
      session.update_columns(coding_checkout_branch: branch)
    end
    github = instance_double(GithubClient, access_token: "ghp_test")
    allow(github).to receive(:delete_branch)
    allow(GithubClient).to receive(:for).and_return(github)

    JobCodingMode::Takeover.call(job: job, user: user, chat_session: chat_session)
    described_class.call(chat_session: chat_session, repository: repository)

    expect(pushes).not_to include(a_collection_including("--delete", job.branch_name))
    expect(github).not_to have_received(:delete_branch)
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
    git = instance_double(GitRunner, run: "")
    allow(GitRunner).to receive(:new).and_return(git)
    github = instance_double(
      GithubClient,
      access_token: "ghp_test",
      branch_head_sha: "scratch-sha",
      list_open_pull_requests: [],
      delete_branch: true
    )
    allow(GithubClient).to receive(:for).and_return(github)

    ChatWorkspace.cancel_coding_checkout!(chat_session, repository)

    expect(github).to have_received(:delete_branch).with(repository.slug, "syrus/chat-1")
    expect(chat_session.reload.coding_checkout_branch).to be_nil
  end
end
