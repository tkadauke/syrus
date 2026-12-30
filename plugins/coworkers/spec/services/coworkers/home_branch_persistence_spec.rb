require "rails_helper"

RSpec.describe Coworkers::HomeBranchPersistence do
  let(:owner) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }
  let(:product_repository) { Factories.repository(user: owner) }
  let(:chat) { ChatSession.create!(user: owner, repository: repository) }
  let(:coworker) { Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya", workspace_repo: repository.remote_url) }
  let(:path) { @root.join("checkout") }
  let(:remote) { @root.join("home.git") }
  let(:other) { @root.join("other") }
  let(:service) { described_class.new(chat, coworker) }

  around do |example|
    Dir.mktmpdir("coworker-home") do |directory|
      @root = Pathname(directory)
      example.run
    end
  end

  def git(*args, at: path)
    stdout, stderr, status = Open3.capture3("git", *args, chdir: at.to_s)
    raise stderr unless status.success?
    stdout.strip
  end

  def commit_file(name, text, at: path)
    at.join(name).write(text)
    git("add", name, at:)
    git("commit", "-m", text, at:)
    git("rev-parse", "HEAD", at:)
  end

  def diverge
    commit_file("SOUL.md", "local")
    commit_file("SOUL.md", "remote", at: other)
    git("push", at: other)
  end

  before do
    Coworkers::Chat.create!(chat_session: chat, coworker: coworker, role: "main")
    chat.chat_attachments.create!(attachable: product_repository, attached_at: 1.hour.from_now)
    allow(ChatWorkspace).to receive(:repo_path_for).and_call_original
    allow(ChatWorkspace).to receive(:repo_path_for).with(chat, repository).and_return(path)
    allow(coworker).to receive(:workspace_repository).and_return(repository)
    allow(repository).to receive(:authenticated_url).and_return(remote.to_s)

    git("init", "--bare", "--initial-branch=coworkers/maya", remote.to_s, at: @root)
    [ path, other ].each do |checkout|
      git("clone", remote.to_s, checkout.to_s, at: @root)
      git("config", "user.name", "Fixture", at: checkout)
      git("config", "user.email", "fixture@example.test", at: checkout)
      next unless checkout == path

      commit_file("SOUL.md", "base")
      git("push", "-u", "origin", "coworkers/maya")
    end
  end

  it "commits and pushes dirty workspace state through the orchestrator" do
    path.join("SOUL.md").write("new identity")
    path.join("notes.md").write("remember")
    hook = path.join(".git/hooks/pre-commit")
    hook.write("#!/bin/sh\nexit 1\n")
    hook.chmod(0o755)

    expect(service.persist!).to eq(:saved)

    expect(git("show", "HEAD:SOUL.md", at: remote)).to eq("new identity")
    expect(git("show", "HEAD:notes.md", at: remote)).to eq("remember")
    expect(git("log", "-1", "--format=%an <%ae>", at: remote)).to eq("Maya (@maya) <maya@coworkers.syrus.invalid>")
    expect(git("log", "-1", "--format=%s", at: remote)).to eq("Update @maya's workspace")
    expect(ChatWorkspace.repo_path_for(chat, product_repository)).not_to exist
  end

  it "does nothing when the workspace is clean and has no unpublished commits" do
    expect { expect(service.persist!).to be_nil }.not_to change { git("rev-parse", "HEAD", at: remote) }
  end

  it "retries a previously failed push when the tree is clean but still ahead" do
    unpublished = commit_file("notes.md", "retry")
    hook = remote.join("hooks/pre-receive")
    hook.write("#!/bin/sh\nexit 1\n")
    hook.chmod(0o755)

    expect(service.persist!).to eq(:unsaved)
    expect(git("rev-parse", "HEAD", at: remote)).not_to eq(unpublished)
    hook.delete
    expect(service.persist!).to eq(:saved)
    expect(git("rev-parse", "HEAD", at: remote)).to eq(unpublished)
    expect(Coworkers::Chat.find_by!(chat_session: chat)).not_to be_unsaved_workspace
  end

  it "rebases a clean unpublished commit after a non-fast-forward push and retries" do
    path.join("bin").mkdir
    driver = path.join("bin/merge-notes")
    driver.write("#!/bin/sh\ncat \"$3\" >> \"$2\"\n")
    driver.chmod(0o755)
    path.join(".gitattributes").write("SOUL.md merge=notes\n")
    git("add", ".")
    git("commit", "-m", "Declare notes merge driver")
    git("push")
    git("pull", "--ff-only", at: other)
    diverge
    upstream = git("rev-parse", "HEAD", at: remote)

    expect(service.persist!).to eq(:saved)

    expect(git("rev-parse", "HEAD^", at: remote)).to eq(upstream)
    expect(git("show", "HEAD:SOUL.md", at: remote)).to include("local", "remote")
    expect(git("rev-parse", "origin/coworkers/maya")).to eq(git("rev-parse", "HEAD", at: remote))
  end

  it "preserves a conflicting rebase and reports the files that need edits" do
    diverge

    expect { service.persist! }.to raise_error(described_class::Conflict) { |error|
      expect(error.message).to include("SOUL.md", "next turn", "preserved local commits")
    }
    expect(ChatWorkspace.rebase_in_progress?(path)).to be(true)
    expect(git("diff", "--name-only", "--diff-filter=U")).to eq("SOUL.md")
    expect(path.join("SOUL.md").read).to include("local", "remote")
  end

  it "continues a resolved rebase and pushes without asking the coworker to run Git" do
    diverge
    expect { service.persist! }.to raise_error(described_class::Conflict)
    path.join("SOUL.md").write("resolved")

    expect(service.persist!).to eq(:saved)

    expect(ChatWorkspace.rebase_in_progress?(path)).to be(false)
    expect(git("show", "HEAD:SOUL.md", at: remote)).to eq("resolved")
  end
end
