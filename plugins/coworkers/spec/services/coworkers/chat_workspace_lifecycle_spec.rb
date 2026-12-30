require "rails_helper"
require "fileutils"
require "tmpdir"

RSpec.describe Coworkers::ChatWorkspaceLifecycle, :allow_host_execution do
  let(:owner) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }
  let(:workflow) { Factories.job(user: owner, repository:).latest_workflow }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya", workspace_repo: repository.remote_url)
  end
  let(:scope) { Syrus::EffectScope.new(label: "coworker workspace lifecycle spec") }

  before do
    @root = Pathname(Dir.mktmpdir("coworker-workspace-spec-"))
    @remote = @root.join("remote.git")
    run_git("init", "--bare", @remote.to_s)
    seed = @root.join("seed")
    run_git("init", "--initial-branch=seed", seed.to_s)
    write(seed, ".gitattributes", "memory/** merge=union\n")
    write(seed, "SOUL.md", "role: tester\n")
    write(seed, "shared.md", "first\ntwo\nthree\nfour\nlast\n")
    write(seed, "memory/daily.md", "start\n")
    run_git("add", ".", chdir: seed)
    run_git("-c", "user.name=Maya", "-c", "user.email=maya@example.test", "commit", "-m", "seed", chdir: seed)
    run_git("push", @remote.to_s, "HEAD:refs/heads/coworkers/maya", chdir: seed)
    Coworkers::ChatExtension.install_into(scope)
    allow(ChatWorkspace).to receive(:data_root).and_return(@root.join("data"))
  end

  after do
    scope.dispose
    FileUtils.rm_rf(@root)
  end

  def chat
    session = ChatSession.create!(user: owner, repository: repository, title: "Maya")
    Coworkers::Chat.create!(coworker: coworker, chat_session: session, role: Coworkers::Chat.where(coworker: coworker).exists? ? "side" : "main")
    session
  end

  def lifecycle(session)
    described_class.new(session, remote_url: @remote.to_s, repository: repository)
  end

  def run_git(*args, chdir: nil)
    options = chdir ? { chdir: chdir.to_s } : {}
    stdout, stderr, status = Open3.capture3("git", *args, **options)
    raise stderr unless status.success?
    stdout
  end

  def write(root, relative, content)
    path = root.join(relative)
    FileUtils.mkdir_p(path.dirname)
    path.write(content)
  end

  def home_file(relative)
    checkout = @root.join("inspect-#{SecureRandom.hex(4)}")
    run_git("clone", "--branch", "coworkers/maya", @remote.to_s, checkout.to_s)
    checkout.join(relative).read
  end

  def advance_home(relative, content, message: "scheduled update")
    checkout = @root.join("advance-#{SecureRandom.hex(4)}")
    run_git("clone", "--branch", "coworkers/maya", @remote.to_s, checkout.to_s)
    write(checkout, relative, content)
    run_git("add", "--all", chdir: checkout)
    run_git("-c", "user.name=Scheduler", "-c", "user.email=scheduler@example.test",
      "commit", "-m", message, chdir: checkout)
    run_git("push", @remote.to_s, "HEAD:refs/heads/coworkers/maya", chdir: checkout)
    run_git("rev-parse", "HEAD", chdir: checkout).strip
  end

  it "merges disjoint and clean same-file edits from chats run in sequence" do
    first = chat
    first_lifecycle = lifecycle(first)
    first_path = first_lifecycle.prepare!
    write(first_path, "first.md", "one\n")
    first_lifecycle.finalize!

    second = chat
    second_lifecycle = lifecycle(second)
    second_path = second_lifecycle.prepare!
    write(second_path, "SOUL.md", "role: tester\nvoice: concise\n")
    second_lifecycle.finalize!

    expect(home_file("first.md")).to eq("one\n")
    expect(home_file("SOUL.md")).to include("voice: concise")
  end

  it "persists a preference written through the advertised coworker tool to the home branch" do
    PluginRecord.find_by!(name: "coworkers").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    coworker.grants.create!(capability: "workspace.files", approval_policy: "auto")
    session = chat
    service = lifecycle(session)
    service.prepare!

    tools = Mcp::Sidecar.chat_tools(session, tier: :essential)
    tool = tools.find do |candidate|
      McpToolRegistry.tool_name_for(candidate) == "write_coworker_file"
    end
    expect(tool).to be_present
    expect(tool.call(path: "preferences.md", content: "Reviews: exhaustive\n",
      server_context: { chat_session: session })).not_to be_error

    service.finalize!

    expect(home_file("preferences.md")).to eq("Reviews: exhaustive\n")
    expect(run_git("log", "-1", "--format=%s", "coworkers/maya", chdir: @remote).strip)
      .to eq("Update @maya from chat #{session.id}")
  end

  it "persists a workspace write from a native mention session to the home branch" do
    PluginRecord.find_by!(name: "coworkers").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    coworker.grants.create!(capability: "workspace.files", approval_policy: "auto")
    source_chat = ChatSession.create!(user: owner, repository: repository, title: "Planning")
    mention_link = Coworkers::MentionSession.find_or_create!(coworker:, source_chat:)
    service = lifecycle(mention_link.chat_session)
    service.prepare!

    tools = Mcp::Sidecar.chat_tools(mention_link.chat_session, tier: :essential)
    tool = tools.find { |candidate| McpToolRegistry.tool_name_for(candidate) == "write_coworker_file" }
    expect(tool).to be_present
    expect(tool.call(path: "mention-notes.md", content: "Delegated safely\n",
      server_context: { chat_session: mention_link.chat_session })).not_to be_error

    expect { service.finalize! }.not_to raise_error
    expect(home_file("mention-notes.md")).to eq("Delegated safely\n")
    expect(Coworkers::Chat.find_by!(chat_session: mention_link.chat_session)).to eq(mention_link)
  end

  it "merges overlapping chat branches with disjoint files and union-merges concurrent memory appends" do
    first = chat
    second = chat
    first_lifecycle = lifecycle(first)
    second_lifecycle = lifecycle(second)
    first_path = first_lifecycle.prepare!
    second_path = second_lifecycle.prepare!
    write(first_path, "from-first.md", "first\n")
    write(second_path, "from-second.md", "second\n")
    write(first_path, "shared.md", "FIRST\ntwo\nthree\nfour\nlast\n")
    write(second_path, "shared.md", "first\ntwo\nthree\nfour\nLAST\n")
    write(first_path, "memory/daily.md", "start\nfirst append\n")
    write(second_path, "memory/daily.md", "start\nsecond append\n")

    first_lifecycle.finalize!
    second_lifecycle.finalize!

    expect(home_file("from-first.md")).to eq("first\n")
    expect(home_file("from-second.md")).to eq("second\n")
    expect(home_file("shared.md")).to eq("FIRST\ntwo\nthree\nfour\nLAST\n")
    expect(home_file("memory/daily.md")).to include("first append", "second append")
  end

  it "silently lets the coworker resolve a real conflict on the next turn" do
    first = chat
    second = chat
    first_lifecycle = lifecycle(first)
    second_lifecycle = lifecycle(second)
    first_path = first_lifecycle.prepare!
    second_path = second_lifecycle.prepare!
    write(first_path, "SOUL.md", "role: first\n")
    write(second_path, "SOUL.md", "role: second\n")
    first_lifecycle.finalize!

    expect { second_lifecycle.finalize! }.not_to change(second.messages, :count)
    conflict = Coworkers::WorkspaceConflict.active.find_by!(chat_session: second)
    expect(conflict.files).to eq([ "SOUL.md" ])
    expect(second_path.join("SOUL.md").read).to include("<<<<<<<", "role: first", "role: second")
    expect(home_file("SOUL.md")).to eq("role: first\n")

    concurrent = lifecycle(chat)
    concurrent_path = concurrent.prepare!
    write(concurrent_path, "concurrent.md", "home moved\n")
    concurrent.finalize!

    write(second_path, "SOUL.md", "role: first and second\n")
    expect { second_lifecycle.finalize! }.not_to change(second.messages, :count)
    expect(conflict.reload.state).to eq("resolved")
    expect(run_git("status", "--porcelain", chdir: second_path)).to be_blank
    expect(home_file("SOUL.md")).to eq("role: first and second\n")
    expect(home_file("concurrent.md")).to eq("home moved\n")
  end

  it "warns once after bounded conflict validation failures" do
    first = chat
    second = chat
    first_service = lifecycle(first)
    second_service = lifecycle(second)
    write(first_service.prepare!, "SOUL.md", "role: first\n")
    second_path = second_service.prepare!
    write(second_path, "SOUL.md", "role: second\n")
    first_service.finalize!
    second_service.finalize!

    expect { second_service.finalize! }.not_to change(second.messages, :count)
    write(second_path, "SOUL.md", second_path.join("SOUL.md").read.sub("role: second", "role: second draft"))
    expect { second_service.finalize! }.not_to change(second.messages, :count)
    write(second_path, "SOUL.md", second_path.join("SOUL.md").read.sub("role: second draft", "role: second revision"))
    expect { second_service.finalize! }.to change(second.messages, :count).by(1)
    expect { second_service.finalize! }.not_to change(second.messages, :count)
    expect(second.messages.last.content.fetch("coworker_workspace_conflict").fetch("files")).to eq([ "SOUL.md" ])

    write(second_path, "SOUL.md", "role: first and second\n")
    expect { second_service.finalize! }.not_to change(second.messages, :count)
    expect(Coworkers::WorkspaceConflict.find_by!(chat_session: second).state).to eq("resolved")
  end

  it "does not spend a retry when a later turn leaves the conflicted files untouched" do
    first = chat
    second = chat
    first_service = lifecycle(first)
    second_service = lifecycle(second)
    write(first_service.prepare!, "SOUL.md", "role: first\n")
    second_path = second_service.prepare!
    write(second_path, "SOUL.md", "role: second\n")
    first_service.finalize!
    second_service.finalize!

    3.times { expect(second_service.finalize!).to eq(:pending_resolution) }

    expect(Coworkers::WorkspaceConflict.active.find_by!(chat_session: second).attempt_count).to eq(0)
    expect(second.messages).to be_empty
  end

  it "does not follow an unmerged symlink outside the workspace" do
    session = chat
    service = lifecycle(session)
    path = service.prepare!
    outside = @root.join("worker-secret")
    outside.write("host credential material")
    link = path.join("SOUL.md")
    link.delete
    File.symlink(outside, link)
    blob = run_git("rev-parse", "HEAD:SOUL.md", chdir: path).strip
    index_info = "120000 #{blob} 2\tSOUL.md\n120000 #{blob} 3\tSOUL.md\n"
    _stdout, stderr, status = Open3.capture3("git", "update-index", "--index-info", chdir: path.to_s,
      stdin_data: index_info)
    raise stderr unless status.success?

    expect(service.finalize!).to eq(:conflict)
    conflict = Coworkers::WorkspaceConflict.find_by!(chat_session: session)
    expect(conflict.files).to eq([ "SOUL.md" ])
    expect(conflict.versions.fetch("SOUL.md")).to include("source unavailable")
    expect(conflict.versions.to_json).not_to include(outside.read)
    expect(service.finalize!).to eq(:conflict)
    expect(conflict.reload.state).to eq("failed")
    expect(link).to be_symlink
  end

  it "does not reuse a notified failed record for an unrelated conflict" do
    session = chat
    branch = "coworkers/chat/#{coworker.id}-#{session.id}"
    Coworkers::WorkspaceConflict.create!(chat_session: session, repository:, source_branch: branch,
      files: [ "SOUL.md" ], versions: { "SOUL.md" => "old conflict" }, state: "failed",
      notified_at: Time.current, expires_at: 1.minute.ago)

    service = lifecycle(session)
    path = service.prepare!
    write(path, "USER.md", "<<<<<<< HEAD\nnew conflict\n")
    blob = run_git("rev-parse", "HEAD:SOUL.md", chdir: path).strip
    _, stderr, status = Open3.capture3("git", "update-index", "--index-info", chdir: path.to_s,
      stdin_data: "100644 #{blob} 2\tUSER.md\n100644 #{blob} 3\tUSER.md\n")
    raise stderr unless status.success?

    expect(service.finalize!).to eq(:conflict)
    expect(session.messages.sole.content.fetch("coworker_workspace_conflict")).to include("files" => [ "USER.md" ])
    expect(Coworkers::WorkspaceConflict.where(chat_session: session).pluck(:files))
      .to contain_exactly([ "SOUL.md" ], [ "USER.md" ])
  end

  it "keeps a diff-check validation failure private and accepts a corrected retry" do
    first = chat
    second = chat
    first_service = lifecycle(first)
    second_service = lifecycle(second)
    write(first_service.prepare!, "SOUL.md", "role: first\n")
    second_path = second_service.prepare!
    write(second_path, "SOUL.md", "role: second\n")
    first_service.finalize!
    second_service.finalize!

    write(second_path, "SOUL.md", "role: combined \n")
    expect { second_service.finalize! }.not_to change(second.messages, :count)
    conflict = Coworkers::WorkspaceConflict.active.find_by!(chat_session: second)
    conflict.reload
    expect(conflict).to have_attributes(attempt_count: 1)
    expect(conflict.detail).to include("trailing whitespace")

    write(second_path, "SOUL.md", "role: combined\n")
    expect(second_service.finalize!).to eq(:merged)
    expect(conflict.reload.state).to eq("resolved")
  end

  it "preserves a conflicting background run and surfaces it in the main chat" do
    session = chat
    background_path = @root.join("background")
    run_git("clone", "--branch", "coworkers/maya", @remote.to_s, background_path.to_s)
    write(background_path, "SOUL.md", "role: background\n")

    foreground = lifecycle(session)
    foreground_path = foreground.prepare!
    write(foreground_path, "SOUL.md", "role: foreground\n")
    foreground.finalize!

    outcome = nil
    expect do
      outcome = lifecycle(session).finalize_background!(
        path: background_path, workflow:
      )
    end.to have_enqueued_job(Coworkers::WorkspaceConflictTimeoutJob)

    expect(outcome).to eq(:pending_resolution)
    expect(session.messages).to be_empty
    conflict = Coworkers::WorkspaceConflict.active.find_by!(chat_session: session)
    expect(conflict).to have_attributes(source_branch: "coworkers/run/#{coworker.id}-#{workflow.id}", files: [ "SOUL.md" ])
    expect(conflict.recovery_ref).to match(/\A[0-9a-f]{40}\z/)
    expect(background_path.join("SOUL.md").read).to include("<<<<<<<", "role: foreground", "role: background")
    preserved = run_git("show", "#{conflict.recovery_ref}:SOUL.md", chdir: @remote)
    expect(preserved).to eq("role: background\n")
    expect(home_file("SOUL.md")).to eq("role: foreground\n")
  end

  it "warns once when the silent resolution deadline expires" do
    session = chat
    conflict = Coworkers::WorkspaceConflict.create!(chat_session: session, repository:,
      source_branch: "coworkers/run/#{coworker.id}-99", recovery_ref: "a" * 40,
      files: [ "SOUL.md" ], versions: { "SOUL.md" => "both sides" },
      expires_at: 1.minute.ago)

    2.times { Coworkers::WorkspaceConflictTimeoutJob.perform_now(conflict.id) }

    expect(conflict.reload).to have_attributes(state: "failed")
    expect(session.messages.count).to eq(1)
    expect(session.messages.last.content.fetch("coworker_workspace_conflict")).to include(
      "ref" => "a" * 40, "files" => [ "SOUL.md" ]
    )
  end

  it "reschedules a timeout job that runs before the conflict deadline" do
    session = chat
    conflict = Coworkers::WorkspaceConflict.create!(chat_session: session, repository:,
      source_branch: "coworkers/run/#{coworker.id}-99", files: [ "SOUL.md" ],
      versions: { "SOUL.md" => "both sides" }, expires_at: 10.minutes.from_now)

    expect do
      expect(lifecycle(session).expire_conflict!(conflict)).to eq(:pending_resolution)
    end.to have_enqueued_job(Coworkers::WorkspaceConflictTimeoutJob).with(conflict.id).at(conflict.expires_at)

    expect(conflict.reload.state).to eq("pending")
  end

  it "replaces a lost timeout when a pending conflict is recorded again" do
    session = chat
    path = @root.join("background")
    run_git("clone", "--branch", "coworkers/maya", @remote.to_s, path.to_s)
    write(path, "SOUL.md", "role: background\n")
    advance_home("SOUL.md", "role: foreground\n")
    conflict = Coworkers::WorkspaceConflict.create!(chat_session: session, repository:,
      source_branch: "coworkers/run/#{coworker.id}-#{workflow.id}", files: [ "SOUL.md" ],
      versions: { "SOUL.md" => "both sides" }, expires_at: 10.minutes.from_now)
    original_expiry = conflict.expires_at

    expect do
      expect(lifecycle(session).finalize_background!(path:, workflow:)).to eq(:pending_resolution)
    end.to have_enqueued_job(Coworkers::WorkspaceConflictTimeoutJob).with(conflict.id).at(original_expiry)

    expect(conflict.reload).to have_attributes(state: "pending", expires_at: original_expiry)
  end

  it "commits every uncommitted background change with the coworker identity before merging" do
    session = chat
    background_path = @root.join("uncommitted-background")
    run_git("clone", "--branch", "coworkers/maya", @remote.to_s, background_path.to_s)
    write(background_path, "memory/new.md", "new memory\n")
    write(background_path, "SOUL.md", "role: meticulous tester\n")
    FileUtils.mv(background_path.join("shared.md"), background_path.join("renamed.md"))
    FileUtils.rm(background_path.join("memory/daily.md"))

    outcome = lifecycle(session).finalize_background!(
      path: background_path, workflow:
    )

    expect(outcome).to eq(:merged)
    expect(home_file("memory/new.md")).to eq("new memory\n")
    expect(home_file("SOUL.md")).to eq("role: meticulous tester\n")
    expect(home_file("renamed.md")).to eq("first\ntwo\nthree\nfour\nlast\n")
    expect { home_file("shared.md") }.to raise_error(Errno::ENOENT)
    expect { home_file("memory/daily.md") }.to raise_error(Errno::ENOENT)
    expect(run_git("log", "-1", "--format=%an <%ae>", "coworkers/maya", chdir: @remote).strip)
      .to eq("Maya (@maya) <maya@coworkers.syrus.invalid>")
    expect(run_git("ls-remote", "--heads", @remote.to_s, "refs/heads/coworkers/run/#{coworker.id}-#{workflow.id}")).to be_empty
  end

  it "merges an agent-authored background commit without requiring more workspace edits" do
    session = chat
    background_path = @root.join("committed-background")
    run_git("clone", "--branch", "coworkers/maya", @remote.to_s, background_path.to_s)
    write(background_path, "memory/committed.md", "legacy agent commit\n")
    run_git("add", "--all", chdir: background_path)
    run_git("-c", "user.name=Agent", "-c", "user.email=agent@example.test", "commit", "-m", "legacy commit", chdir: background_path)

    outcome = lifecycle(session).finalize_background!(
      path: background_path, workflow:
    )

    expect(outcome).to eq(:merged)
    expect(home_file("memory/committed.md")).to eq("legacy agent commit\n")
  end

  it "bounds background publication pushes below the shared Git timeout" do
    session = chat
    background_path = @root.join("bounded-background")
    run_git("clone", "--branch", "coworkers/maya", @remote.to_s, background_path.to_s)
    git = GitRunner.new
    pushes = []
    allow(git).to receive(:run).and_wrap_original do |original, *args, **options|
      pushes << options if args.first == "push" && args.any? { |arg| arg.start_with?("HEAD:") }
      original.call(*args, **options)
    end

    outcome = described_class.new(session, git:, remote_url: @remote.to_s, repository:).finalize_background!(
      path: background_path, workflow:
    )

    expect(outcome).to eq(:merged)
    expect(pushes).to include(include(chdir: background_path.to_s))
    expect(pushes).to all(include(timeout: described_class::BACKGROUND_GIT_TIMEOUT,
      env: hash_including("GIT_TERMINAL_PROMPT" => "0")))
  end

  it "re-clones a missing local checkout from the durable chat branch" do
    session = chat
    service = lifecycle(session)
    path = service.prepare!
    write(path, "durable.md", "kept\n")
    service.finalize!
    FileUtils.rm_rf(path)

    restored = lifecycle(session).prepare!

    expect(restored.join("durable.md").read).to eq("kept\n")
    expect(run_git("branch", "--show-current", chdir: restored).strip).to eq("coworkers/chat/#{coworker.id}-#{session.id}")
    expect(run_git("log", "-1", "--format=%an <%ae>", chdir: restored).strip)
      .to eq("Maya (@maya) <maya@coworkers.syrus.invalid>")
    expect(run_git("remote", "get-url", "origin", chdir: restored).strip).to eq(repository.remote_url)
  end

  it "refreshes an existing clean chat checkout from a persisted background commit before the turn uses it" do
    session = chat
    service = lifecycle(session)
    path = service.prepare!
    background_sha = advance_home("memory/scheduled.md", "durable memory\n")

    prepared = lifecycle(session).prepare!

    # ChatTurnJob invokes the agent only after prepare! returns this path.
    expect(prepared.join("memory/scheduled.md").read).to eq("durable memory\n")
    expect(run_git("rev-parse", "HEAD", chdir: prepared).strip).to eq(background_sha)
    expect(run_git("rev-parse", "refs/heads/coworkers/chat/#{coworker.id}-#{session.id}", chdir: @remote).strip)
      .to eq(background_sha)
    expect(lifecycle(session).prepare!).to eq(path)
    expect(run_git("rev-parse", "HEAD", chdir: path).strip).to eq(background_sha)
  end

  it "preserves uncommitted, rebasing, unmerged, and unresolved-conflict checkouts and warns that sync did not happen" do
    scenarios = {
      "uncommitted" => ->(path, _session) { write(path, "draft.md", "recover me\n") },
      "rebasing" => ->(path, _session) { FileUtils.mkdir_p(path.join(".git/rebase-merge")) },
      "unmerged" => lambda do |path, session|
        branch = "coworkers/chat/#{coworker.id}-#{session.id}"
        run_git("switch", "-c", "conflict-side", chdir: path)
        write(path, "SOUL.md", "role: side\n")
        run_git("add", "SOUL.md", chdir: path)
        run_git("-c", "user.name=Maya", "-c", "user.email=maya@example.test", "commit", "-m", "side", chdir: path)
        run_git("switch", branch, chdir: path)
        write(path, "SOUL.md", "role: chat\n")
        run_git("add", "SOUL.md", chdir: path)
        run_git("-c", "user.name=Maya", "-c", "user.email=maya@example.test", "commit", "-m", "chat", chdir: path)
        _stdout, _stderr, status = Open3.capture3("git", "merge", "conflict-side", chdir: path.to_s)
        expect(status).not_to be_success
      end,
      "conflicted" => lambda do |_path, session|
        Coworkers::WorkspaceConflict.create!(chat_session: session, repository:,
          source_branch: "coworkers/run/#{coworker.id}-12", files: [ "SOUL.md" ], versions: { "SOUL.md" => "both" },
          detail: "recovering", expires_at: 1.hour.from_now)
      end
    }

    scenarios.each do |name, arrange|
      session = chat
      path = lifecycle(session).prepare!
      arrange.call(path, session)
      protected_sha = run_git("rev-parse", "HEAD", chdir: path).strip
      advance_home("memory/#{name}.md", "background #{name}\n")

      expect(lifecycle(session).prepare!).to eq(path)
      expect(run_git("rev-parse", "HEAD", chdir: path).strip).to eq(protected_sha)
      expect(path.join("draft.md").read).to eq("recover me\n") if name == "uncommitted"
      warning = session.messages.last.content
      expect(warning.fetch("text")).to include("background commit is persisted", "is stale")
      expect(warning.fetch("coworker_workspace_sync_warning").fetch("reason")).to be_present
    end
  end

  it "re-fetches when home advances concurrently and fast-forwards to the newer commit" do
    session = chat
    service = lifecycle(session)
    path = service.prepare!
    first_sha = advance_home("memory/first.md", "first\n")
    second_sha = nil
    checks = 0
    allow(service).to receive(:remote_branch_sha).and_wrap_original do |original, branch|
      checks += 1
      second_sha = advance_home("memory/second.md", "second\n") if checks == 1
      original.call(branch)
    end

    expect(service.prepare!).to eq(path)

    expect(first_sha).not_to eq(second_sha)
    expect(path.join("memory/first.md").read).to eq("first\n")
    expect(path.join("memory/second.md").read).to eq("second\n")
    expect(run_git("rev-parse", "HEAD", chdir: path).strip).to eq(second_sha)
  end

  it "preserves unsaved local work across a following turn and clears state after recovery" do
    session = chat
    service = lifecycle(session)
    path = service.prepare!
    write(path, "preserved.md", "do not lose this\n")
    unavailable_remote = @root.join("remote-unavailable.git")
    FileUtils.mv(@remote, unavailable_remote)
    expect(service.finalize!).to eq(:unsaved)
    expect(session.coworker_chat.reload).to be_unsaved_workspace
    expect(path.join("preserved.md").read).to eq("do not lose this\n")
    FileUtils.mv(unavailable_remote, @remote)
    following_turn = lifecycle(session)
    expect(following_turn.prepare!).to eq(path)
    expect(following_turn.finalize!).to eq(:merged)
    expect(session.coworker_chat.reload).not_to be_unsaved_workspace
    expect(home_file("preserved.md")).to eq("do not lose this\n")
  ensure
    FileUtils.mv(unavailable_remote, @remote) if unavailable_remote&.exist? && !@remote.exist?
  end

  describe "agent-assisted conflict resolution" do
    let(:table_base) { "## 2026-11-09 updates\n\n| Feature | Evidence |\n| --- | --- |\n| base | seeded |\n" }

    before do
      seed_session = chat
      seeder = lifecycle(seed_session)
      write(seeder.prepare!, "UNTESTED_FEATURES.md", table_base)
      seeder.finalize!
    end

    after { Coworkers::ConflictResolver.agent = nil }

    def table_row(label) = "| #{label} | #{label} evidence |\n"

    def concurrent_table_edits
      chat_side = chat
      scheduled = chat
      chat_lifecycle = lifecycle(chat_side)
      scheduled_lifecycle = lifecycle(scheduled)
      chat_path = chat_lifecycle.prepare!
      scheduled_path = scheduled_lifecycle.prepare!
      write(chat_path, "UNTESTED_FEATURES.md", "#{table_base}#{table_row('chat')}")
      write(scheduled_path, "UNTESTED_FEATURES.md", "#{table_base}#{table_row('scheduled')}")
      [ chat_lifecycle, scheduled_lifecycle, scheduled ]
    end

    it "invokes the agent for concurrent edits to one Markdown section and commits a marker-free merge of both" do
      prompts = []
      Coworkers::ConflictResolver.agent = lambda do |workspace_path:, prompt:|
        prompts << prompt
        file = Pathname(workspace_path).join("UNTESTED_FEATURES.md")
        file.write("#{table_base}#{table_row('chat')}#{table_row('scheduled')}")
        Struct.new(:timed_out, :is_error, :exit_status, :final_text) { def success? = true }.new(false, false, 0, "done")
      end
      chat_lifecycle, scheduled_lifecycle, = concurrent_table_edits

      expect(chat_lifecycle.finalize!).to eq(:merged)
      expect(prompts).to be_empty
      expect(scheduled_lifecycle.finalize!).to eq(:merged)

      expect(prompts.size).to eq(1)
      expect(prompts.first).to include("UNTESTED_FEATURES.md", "chat evidence", "scheduled evidence", "SOUL.md", "role: tester")
      content = home_file("UNTESTED_FEATURES.md")
      expect(content).to include("| chat | chat evidence |", "| scheduled | scheduled evidence |")
      expect(content).not_to match(/^(?:<<<<<<<|=======|>>>>>>>)/)
      checkout = @root.join("inspect-merge")
      run_git("clone", "--branch", "coworkers/maya", @remote.to_s, checkout.to_s)
      expect(run_git("log", "-1", "--format=%P", chdir: checkout).split.size).to eq(2)
    end

    it "keeps the clean home HEAD, preserves recovery refs, and notifies once when the agent cannot resolve" do
      attempts = 0
      Coworkers::ConflictResolver.agent = lambda do |workspace_path:, prompt:|
        attempts += 1
        # Leaves the markers in place, as an unfinished resolution would.
        Struct.new(:timed_out, :is_error, :exit_status, :final_text) { def success? = true }.new(false, false, 0, "done")
      end
      chat_lifecycle, scheduled_lifecycle, scheduled = concurrent_table_edits
      chat_lifecycle.finalize!
      home_before = run_git("rev-parse", "coworkers/maya", chdir: @remote).strip

      expect(scheduled_lifecycle.finalize!).to eq(:conflict)

      expect(attempts).to eq(Coworkers::ConflictResolver::MAX_ATTEMPTS)
      expect(run_git("rev-parse", "coworkers/maya", chdir: @remote).strip).to eq(home_before)
      expect(home_file("UNTESTED_FEATURES.md")).not_to include("<<<<<<<")
      refs = run_git("for-each-ref", "--format=%(refname:short)", "refs/heads/coworker-recovery", chdir: @remote).lines.map(&:strip)
      expect(refs.map { |ref| ref.split("/").last }).to contain_exactly("home", "source")
      home_ref = refs.find { |ref| ref.end_with?("/home") }
      expect(run_git("rev-parse", home_ref, chdir: @remote).strip).to eq(home_before)
      expect(run_git("show", "#{refs.find { |ref| ref.end_with?('/source') }}:UNTESTED_FEATURES.md", chdir: @remote))
        .to include("scheduled evidence")
      expect(Coworkers::WorkspaceConflict.where(chat_session: scheduled, state: "failed").count).to eq(1)
      expect(scheduled.messages.where(role: "system").count).to eq(1)

      expect(lifecycle(scheduled).finalize!).to eq(:conflict)
      expect(scheduled.messages.where(role: "system").count).to eq(1)
    end

    it "keeps the home HEAD when the agent leaves a structured file unparseable" do
      Coworkers::ConflictResolver.agent = lambda do |workspace_path:, prompt:|
        Pathname(workspace_path).join("UNTESTED_FEATURES.md").write("#{table_base}merged\n")
        Pathname(workspace_path).join("broken.json").write("{")
        Struct.new(:timed_out, :is_error, :exit_status, :final_text) { def success? = true }.new(false, false, 0, "done")
      end
      chat_lifecycle, scheduled_lifecycle, = concurrent_table_edits
      chat_lifecycle.finalize!
      home_before = run_git("rev-parse", "coworkers/maya", chdir: @remote).strip

      expect(scheduled_lifecycle.finalize!).to eq(:conflict)
      expect(run_git("rev-parse", "coworkers/maya", chdir: @remote).strip).to eq(home_before)
    end

    it "refuses to commit conflict markers left behind with a clean index" do
      session = chat
      service = lifecycle(session)
      path = service.prepare!
      write(path, "UNTESTED_FEATURES.md", "<<<<<<< HEAD\none\n=======\ntwo\n>>>>>>> origin/coworker-home\n")
      home_before = run_git("rev-parse", "coworkers/maya", chdir: @remote).strip

      expect(service.finalize!).to eq(:pending_resolution)

      expect(run_git("rev-parse", "coworkers/maya", chdir: @remote).strip).to eq(home_before)
      expect(Coworkers::WorkspaceConflict.active.find_by!(chat_session: session).files).to eq([ "UNTESTED_FEATURES.md" ])
    end

    it "validates an already-committed marker-bearing source before a fast-forward can reach home" do
      Coworkers::ConflictResolver.agent = lambda do |workspace_path:, prompt:|
        # Leave the committed markers untouched so validation must reject the
        # attempted merge rather than advancing the persistent branch.
        Struct.new(:timed_out, :is_error, :exit_status, :final_text) { def success? = true }.new(false, false, 0, "done")
      end
      session = chat
      service = lifecycle(session)
      path = service.prepare!
      write(path, "UNTESTED_FEATURES.md", "<<<<<<< HEAD\none\n=======\ntwo\n>>>>>>> source\n")
      run_git("add", "UNTESTED_FEATURES.md", chdir: path)
      run_git("commit", "-m", "precommitted invalid tree", chdir: path)
      home_before = run_git("rev-parse", "coworkers/maya", chdir: @remote).strip

      expect(service.finalize!).to eq(:conflict)

      expect(run_git("rev-parse", "coworkers/maya", chdir: @remote).strip).to eq(home_before)
      expect(home_file("UNTESTED_FEATURES.md")).not_to include("<<<<<<<", "=======", ">>>>>>>")
      expect(Coworkers::WorkspaceConflict.where(chat_session: session, state: "failed").count).to eq(1)
      expect(session.messages.where(role: "system").count).to eq(1)
    end
  end
end
