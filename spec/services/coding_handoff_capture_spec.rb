require "rails_helper"
require "open3"
require "tmpdir"

RSpec.describe CodingHandoffCapture, :ci_only do
  let_it_be(:user) { Factories.user(github_token: "token") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "tkadauke", name: "syrus", default_branch: "main") }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def git!(path, *args)
    out, err, status = Open3.capture3("git", *args, chdir: path.to_s)
    raise "git #{args.join(' ')} failed:\n#{out}\n#{err}" unless status.success?

    out
  end

  def write_file(path, relative, contents)
    target = Pathname.new(path).join(relative)
    FileUtils.mkdir_p(target.dirname)
    File.write(target, contents)
  end

  around do |example|
    Dir.mktmpdir("syrus-coding-handoff-capture") do |dir|
      @root = Pathname.new(dir)
      @remote = @root.join("origin.git")
      @checkout = @root.join("checkout")

      git!(@root, "init", "--bare", @remote.to_s)
      seed = @root.join("seed")
      git!(@root, "init", seed.to_s)
      git!(seed, "config", "user.name", "Test User")
      git!(seed, "config", "user.email", "test@example.com")
      write_file(seed, "README.md", "hello\n")
      git!(seed, "add", "README.md")
      git!(seed, "commit", "-m", "Initial")
      git!(seed, "branch", "-M", "main")
      git!(seed, "remote", "add", "origin", @remote.to_s)
      git!(seed, "push", "origin", "main")
      git!(@remote, "symbolic-ref", "HEAD", "refs/heads/main")

      git!(@root, "clone", @remote.to_s, @checkout.to_s)
      git!(@checkout, "config", "user.name", "Chat Agent")
      git!(@checkout, "config", "user.email", "chat@example.com")

      example.run
    end
  end

  before do
    allow(ChatWorkspace).to receive(:repo_path_for).and_call_original
    allow(ChatWorkspace).to receive(:repo_path_for).with(chat_session, repository).and_return(@checkout)
    allow(repository).to receive(:authenticated_push_url).and_return(@remote.to_s)
  end

  it "publishes the exact current chat commit to an immutable handoff branch" do
    write_file(@checkout, "app/models/widget.rb", "class Widget\nend\n")
    git!(@checkout, "add", "app/models/widget.rb")
    git!(@checkout, "commit", "-m", "Add widget")
    head_sha = git!(@checkout, "rev-parse", "HEAD").strip

    snapshot = described_class.capture!(
      chat_session: chat_session,
      repository: repository,
      user: user,
      source_branch: "main",
      handoff_branch: "syrus/chat-#{chat_session.id}-handoff-123"
    )

    remote_sha = git!(@remote, "rev-parse", "refs/heads/syrus/chat-#{chat_session.id}-handoff-123").strip
    expect(remote_sha).to eq(head_sha)
    expect(snapshot).to include(
      "source_branch" => "main",
      "handoff_branch" => "syrus/chat-#{chat_session.id}-handoff-123",
      "head_sha" => head_sha,
      "base_sha" => git!(@remote, "rev-parse", "refs/heads/main").strip,
      "base_ref" => nil,
      "base_label" => "main",
      "default_branch" => "main",
      "changed_files" => [ "app/models/widget.rb" ],
      "chat_session_id" => chat_session.id
    )
  end

  it "surfaces a sanitized push-protection rejection without leaking the bypass URL" do
    hook = @remote.join("hooks/pre-receive")
    File.write(hook, <<~SH)
      #!/bin/sh
      echo "GH013: Repository rule violations found. GITHUB PUSH PROTECTION - Push cannot contain secrets" >&2
      echo "  -- GitHub Personal Access Token --" >&2
      echo "    - commit: #{'b' * 40}" >&2
      echo "      path: config/app.rb:3" >&2
      echo "  https://github.com/acme/widgets/security/secret-scanning/unblock-secret/XYZ" >&2
      exit 1
    SH
    File.chmod(0o755, hook)
    write_file(@checkout, "config/app.rb", "x\n")
    git!(@checkout, "add", "config/app.rb")
    git!(@checkout, "commit", "-m", "Add config")

    expect {
      described_class.capture!(chat_session: chat_session, repository: repository, user: user,
                               source_branch: "main", handoff_branch: "syrus/chat-#{chat_session.id}-handoff-9")
    }.to raise_error(CodingHandoffCapture::CaptureError) { |e|
      expect(e.message).to include("push protection").and include("GitHub Personal Access Token").and include("config/app.rb:3")
      expect(e.message).not_to include("unblock-secret")
    }
  end

  it "captures only commits after an explicit stack base" do
    write_file(@checkout, "app/models/widget.rb", "class Widget\nend\n")
    git!(@checkout, "add", "app/models/widget.rb")
    git!(@checkout, "commit", "-m", "Add widget")
    first_head = git!(@checkout, "rev-parse", "HEAD").strip

    write_file(@checkout, "app/models/gadget.rb", "class Gadget\nend\n")
    git!(@checkout, "add", "app/models/gadget.rb")
    git!(@checkout, "commit", "-m", "Add gadget")
    second_head = git!(@checkout, "rev-parse", "HEAD").strip

    snapshot = described_class.capture!(
      chat_session: chat_session,
      repository: repository,
      user: user,
      source_branch: "main",
      handoff_branch: "syrus/chat-#{chat_session.id}-handoff-124",
      base_ref: first_head
    )

    expect(snapshot).to include(
      "head_sha" => second_head,
      "base_sha" => first_head,
      "base_ref" => first_head,
      "base_label" => first_head,
      "changed_files" => [ "app/models/gadget.rb" ]
    )
  end

  it "updates an existing handoff branch only when explicitly allowed" do
    git!(@checkout, "checkout", "-b", "syrus/job-branch")
    git!(@checkout, "push", "origin", "syrus/job-branch")
    initial_sha = git!(@remote, "rev-parse", "refs/heads/syrus/job-branch").strip

    write_file(@checkout, "app/models/widget.rb", "class Widget\nend\n")
    git!(@checkout, "add", "app/models/widget.rb")
    git!(@checkout, "commit", "-m", "Add widget")
    head_sha = git!(@checkout, "rev-parse", "HEAD").strip

    expect {
      described_class.capture!(
        chat_session: chat_session,
        repository: repository,
        user: user,
        source_branch: "syrus/job-branch",
        handoff_branch: "syrus/job-branch"
      )
    }.to raise_error(described_class::CaptureError)
    expect(git!(@remote, "rev-parse", "refs/heads/syrus/job-branch").strip).to eq(initial_sha)

    snapshot = described_class.capture!(
      chat_session: chat_session,
      repository: repository,
      user: user,
      source_branch: "syrus/job-branch",
      handoff_branch: "syrus/job-branch",
      allow_existing_branch_update: true
    )

    remote_sha = git!(@remote, "rev-parse", "refs/heads/syrus/job-branch").strip
    expect(remote_sha).to eq(head_sha)
    expect(snapshot).to include(
      "source_branch" => "syrus/job-branch",
      "handoff_branch" => "syrus/job-branch",
      "head_sha" => head_sha
    )
  end

  it "refuses to capture a branch with no committed changes against the default branch" do
    expect {
      described_class.capture!(
        chat_session: chat_session,
        repository: repository,
        user: user,
        source_branch: "main",
        handoff_branch: "syrus/chat-#{chat_session.id}-handoff-123"
      )
    }.to raise_error(described_class::CaptureError)
    expect(git!(@remote, "branch", "--list", "syrus/chat-#{chat_session.id}-handoff-123")).to be_empty
  end

  it "refuses to capture from a different active branch" do
    write_file(@checkout, "app/models/widget.rb", "class Widget\nend\n")
    git!(@checkout, "add", "app/models/widget.rb")
    git!(@checkout, "commit", "-m", "Add widget")

    expect {
      described_class.capture!(
        chat_session: chat_session,
        repository: repository,
        user: user,
        source_branch: "different-branch",
        handoff_branch: "syrus/chat-#{chat_session.id}-handoff-123"
      )
    }.to raise_error(described_class::CaptureError)
    expect(git!(@remote, "branch", "--list", "syrus/chat-#{chat_session.id}-handoff-123")).to be_empty
  end

  it "refuses an explicit stack base that is not an ancestor of HEAD" do
    write_file(@checkout, "app/models/widget.rb", "class Widget\nend\n")
    git!(@checkout, "add", "app/models/widget.rb")
    git!(@checkout, "commit", "-m", "Add widget")
    first_head = git!(@checkout, "rev-parse", "HEAD").strip

    git!(@checkout, "reset", "--hard", "origin/main")
    write_file(@checkout, "app/models/gadget.rb", "class Gadget\nend\n")
    git!(@checkout, "add", "app/models/gadget.rb")
    git!(@checkout, "commit", "-m", "Add gadget")

    expect {
      described_class.capture!(
        chat_session: chat_session,
        repository: repository,
        user: user,
        source_branch: "main",
        handoff_branch: "syrus/chat-#{chat_session.id}-handoff-124",
        base_ref: first_head
      )
    }.to raise_error(described_class::CaptureError)
    expect(git!(@remote, "branch", "--list", "syrus/chat-#{chat_session.id}-handoff-124")).to be_empty
  end
end
