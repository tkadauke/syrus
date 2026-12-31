require "rails_helper"

RSpec.describe Coworkers::Workspace do
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let_it_be(:product_repository) { Factories.repository(user: owner) }
  let_it_be(:chat) { ChatSession.create!(user: owner, repository: repository) }
  let!(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-workspace",
      workspace_repo: repository.remote_url)
  end
  let(:root) { Pathname(Dir.mktmpdir("coworker-workspace")) }
  let(:workspace) { described_class.new(chat) }

  before do
    Coworkers::Chat.create!(chat_session: chat, coworker: coworker, role: "main")
    chat.chat_attachments.create!(attachable: product_repository, attached_at: 1.hour.from_now)
    allow(ChatWorkspace).to receive(:repo_path_for).and_call_original
    allow(ChatWorkspace).to receive(:repo_path_for).with(chat, repository).and_return(root)
    root.join("SOUL.md").write("old soul\n")
  end

  after { FileUtils.rm_rf(root) }

  it "creates, edits, moves, and deletes files inside the coworker's workspace" do
    expect(workspace.write("memory/daily/today.md", "first\n")).to eq("memory/daily/today.md")
    expect(workspace.edit("memory/daily/today.md", "first", "second")).to eq("memory/daily/today.md")
    expect(workspace.move("memory/daily/today.md", "memory/daily/archive.md"))
      .to eq(source: "memory/daily/today.md", destination: "memory/daily/archive.md")
    expect(workspace.delete("memory/daily/archive.md")).to eq("memory/daily/archive.md")
    expect(root.join("memory/daily/archive.md")).not_to exist
  end

  # Targets are built from the root's realpath, so relativizing against the
  # configured root answers with `..` segments whenever the root reaches the
  # workspace through a symlink. Any symlinked data root does that; on macOS
  # every temp directory does, because /var is a link to /private/var. Staged
  # explicitly so the assertion does not depend on the host's temp layout.
  it "names paths relative to the workspace when the root is reached through a symlink" do
    real = Pathname(Dir.mktmpdir("coworker-workspace-real"))
    link = Pathname(Dir.mktmpdir("coworker-workspace-link")).join("via-symlink")
    File.symlink(real.to_s, link.to_s)
    allow(ChatWorkspace).to receive(:repo_path_for).with(chat, repository).and_return(link)

    expect(workspace.write("memory/daily/today.md", "first\n")).to eq("memory/daily/today.md")
    expect(workspace.move("memory/daily/today.md", "memory/daily/archive.md"))
      .to eq(source: "memory/daily/today.md", destination: "memory/daily/archive.md")
    expect(workspace.delete("memory/daily/archive.md")).to eq("memory/daily/archive.md")
  ensure
    FileUtils.rm_rf([ real, link.dirname ])
  end

  it "allows identity files to be updated during an ordinary turn" do
    workspace.edit("SOUL.md", "old soul", "new soul")
    expect(root.join("SOUL.md").read).to eq("new soul\n")
    expect(ChatWorkspace.repo_path_for(chat, product_repository).join("SOUL.md")).not_to exist
  end

  it "rejects traversal, absolute paths, Git metadata, and symlink escapes" do
    outside = Pathname(Dir.mktmpdir("other-coworker"))
    outside.join("USER.md").write("private\n")
    File.symlink(outside, root.join("other"))

    expect { workspace.write("../escape.md", "bad") }.to raise_error(described_class::InvalidPath)
    expect { workspace.write(outside.join("escape.md").to_s, "bad") }.to raise_error(described_class::InvalidPath)
    expect { workspace.write(".git/config", "bad") }.to raise_error(described_class::InvalidPath)
    expect { workspace.write("other/USER.md", "bad") }.to raise_error(described_class::InvalidPath)
    expect(outside.join("escape.md")).not_to exist
    expect(root.join(".git/config")).not_to exist
    expect(outside.join("USER.md").read).to eq("private\n")
  ensure
    FileUtils.rm_rf(outside) if outside
  end
end
