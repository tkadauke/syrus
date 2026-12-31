require "rails_helper"
require "tmpdir"
require "shellwords"

RSpec.describe ChatWorkspace, :ci_only do
  let(:bare_remote_dir) { Pathname.new(Dir.mktmpdir("syrus-chatws-bare")) }
  let_it_be(:user) { Factories.user(name: "Ada Lovelace", github_token: "ghp_test_token") }
  let_it_be(:repository) do
    Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main")
  end
  let_it_be(:chat_session) { ChatSession.create!(user: user) }

  before do
    seed_remote(bare_remote_dir)
    allow_any_instance_of(Repository).to receive(:remote_url).and_return("file://#{bare_remote_dir}")
    allow_any_instance_of(Repository).to receive(:authenticated_push_url).and_return("file://#{bare_remote_dir}")
    @data_root = Dir.mktmpdir("syrus-chatws-data")
    ENV["SYRUS_DATA_ROOT"] = @data_root
  end

  after do
    ENV.delete("SYRUS_DATA_ROOT")
    FileUtils.rm_rf(bare_remote_dir)
    FileUtils.rm_rf(@data_root) if @data_root
  end

  def git_capture(stdout:, exit_status: 0, stdout_truncated: false, stderr_truncated: false)
    result = ProcessRunner::Result.new(
      exit_status: exit_status, timed_out: false, stopped: false, silent_timed_out: false,
      operator_killed: false, aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
    ProcessRunner::CaptureResult.new(
      result: result, stdout: stdout, stderr: "",
      stdout_truncated: stdout_truncated, stderr_truncated: stderr_truncated
    )
  end

  describe ".path_for" do
    it "is keyed on chat session id under chat-workspaces/" do
      expect(described_class.path_for(chat_session))
        .to eq(Pathname.new(@data_root).join("chat-workspaces", chat_session.id.to_s))
    end

    it "uses the persisted workspace path once provisioned" do
      path = described_class.ensure_root!(chat_session)

      expect(chat_session.reload.workspace_path).to eq(path.to_s)
      expect(described_class.path_for(chat_session)).to eq(path)
    end
  end

  describe ".ensure_root!" do
    it "reports a chat_startup.workspace_ensure phase when performance logging is enabled and the stage is slow" do
      Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
      allow(PerformanceLogging).to receive(:slow_phase_threshold_ms).and_return(0.0)
      PerformanceLogging::Store.clear!

      path = described_class.ensure_root!(chat_session)

      event = PerformanceLogging::Store.recent.find { |e| e["phase"] == "chat_startup.workspace_ensure" }
      expect(event["metadata"]).to include("chat_session_id" => chat_session.id.to_s)
      expect(path).to eq(described_class.path_for(chat_session))
    ensure
      PerformanceLogging::Store.clear!
    end
  end

  describe ".materialize_repository!" do
    it "creates a missing attached checkout through the canonical attachment path" do
      chat_session.chat_attachments.create!(attachable: repository)

      path = described_class.materialize_repository!(chat_session, repository)

      expect(path.join(".git")).to be_directory
      expect(chat_session.reload.attached_repositories).to include(repository)
    end

    it "reuses an existing checkout without refreshing or cloning it again" do
      path = described_class.attach_repository!(chat_session, repository)
      marker = path.join("local-only")
      marker.write("unsaved")
      FileUtils.mv(bare_remote_dir, Pathname.new(@data_root).join("offline.git"))

      expect(described_class.materialize_repository!(chat_session, repository)).to eq(path)
      expect(marker.read).to eq("unsaved")
    end

    it "rejects a repository outside the chat's authorized attachments" do
      unattached = Factories.repository(user: user, owner: "acme", name: "unattached")

      expect { described_class.materialize_repository!(chat_session, unattached) }
        .to raise_error(ArgumentError)
      expect(described_class.repo_path_for(chat_session, unattached)).not_to exist
    end
  end

  describe ".agent_home_for" do
    it "is keyed on chat id and provider, outside the chat workspace" do
      expect(described_class.agent_home_for(chat_session, "codex"))
        .to eq(Pathname.new(@data_root).join("agent_homes", "chats", chat_session.id.to_s, "codex"))
    end
  end

  describe ".runtime_workspace_for!" do
    it "runs a regular chat's runtime in its own attached checkout" do
      path = described_class.attach_repository!(chat_session, repository)

      expect(described_class.runtime_workspace_for!(chat_session, repository)).to eq(path)
    end

    it "is nil before the repository is attached" do
      expect(described_class.runtime_workspace_for!(chat_session, repository)).to be_nil
    end

    it "gives a read-only coworker checkout a writable scratch clone that cannot push back" do
      allow_any_instance_of(described_class).to receive(:coworker_product_repository?).and_return(true)
      source = described_class.attach_repository!(chat_session, repository)
      expect(File.writable?(source.join("README.md"))).to be false

      runtime = described_class.runtime_workspace_for!(chat_session, repository)

      expect(runtime).to eq(described_class.runtime_checkout_path_for(chat_session, repository))
      expect(`git -C #{runtime} rev-parse HEAD`.strip).to eq(`git -C #{source} rev-parse HEAD`.strip)
      expect(File.writable?(runtime.join("README.md"))).to be true
      expect(File.writable?(source.join("README.md"))).to be false
      expect(`git -C #{runtime} remote get-url origin`.strip).to eq(source.to_s)

      add_remote_commit("second")
      described_class.attach_repository!(chat_session, repository)
      described_class.runtime_workspace_for!(chat_session, repository)

      expect(runtime.join("README.md").read).to include("second")
    end

    it "refreshes a coworker product checkout and reports the exact runtime source" do
      allow_any_instance_of(described_class).to receive(:coworker_product_repository?).and_return(true)
      described_class.attach_repository!(chat_session, repository)
      first_revision = described_class.refresh_runtime_source!(chat_session, repository).fetch(:source_revision)
      add_remote_commit("landed")

      snapshot = described_class.refresh_runtime_source!(chat_session, repository)

      expect(snapshot).to include(
        workspace_path: described_class.runtime_checkout_path_for(chat_session, repository).to_s,
        source_target_ref: "main",
        source_target_revision: snapshot.fetch(:source_revision)
      )
      expect(snapshot.fetch(:source_revision)).not_to eq(first_revision)
      expect(described_class.runtime_checkout_path_for(chat_session, repository).join("README.md").read).to include("landed")
    end
  end

  describe ".refresh_runtime_source! fingerprint" do
    it "changes with an uncommitted edit even though source_revision (HEAD) does not" do
      described_class.attach_repository!(chat_session, repository)
      path = described_class.path_for(chat_session).join("repositories", "acme", "widgets")
      first = described_class.refresh_runtime_source!(chat_session, repository)
      File.write(path.join("README.md"), "#{path.join('README.md').read}\nlocal edit")

      second = described_class.refresh_runtime_source!(chat_session, repository)

      expect(second[:source_revision]).to eq(first[:source_revision])
      expect(first[:source_fingerprint]).to match(/\A\h{64}\z/)
      expect(second[:source_fingerprint]).not_to eq(first[:source_fingerprint])
    end

    it "is nil, not an error, when the tree exceeds the delivery limits" do
      described_class.attach_repository!(chat_session, repository)
      stub_const("RuntimeRelay::SourceTree::MAX_FILES", 0)

      expect(described_class.refresh_runtime_source!(chat_session, repository)).to include(source_fingerprint: nil)
    end
  end

  describe ".attach_repository!" do
    it "shallow-clones the repository on first use" do
      path = described_class.attach_repository!(chat_session, repository)

      expect(path).to exist
      expect(path.join(".git")).to exist
      expect(path).to eq(described_class.path_for(chat_session).join("repositories", "acme", "widgets"))
      expect(`git -C #{path} rev-parse --abbrev-ref HEAD`.strip).to eq("main")
      expect(chat_session.reload.attached_repositories).to contain_exactly(repository)
    end

    it "writes .syrus/ into the git info exclude file" do
      path = described_class.attach_repository!(chat_session, repository)

      exclude_entries = path.join(".git", "info", "exclude").read.lines.map(&:chomp)
      expect(exclude_entries).to include(".syrus/")
    end

    it "fetches and fast-forwards when the repository already exists" do
      path = described_class.attach_repository!(chat_session, repository)
      add_remote_commit("second")

      described_class.attach_repository!(chat_session, repository)

      expect(path.join("README.md").read).to include("second")
      expect(chat_session.reload.repository_attachments.count).to eq(1)
    end

    it "fetches existing checkouts from an authenticated URL" do
      path = described_class.repo_path_for(chat_session, repository)
      FileUtils.mkdir_p(path.join(".git", "info"))
      allow(repository).to receive(:authenticated_push_url)
        .with("ghp_test_token")
        .and_return("https://token@example.com/acme/widgets.git")
      git = ChatWorkspaceRecordingGitRunner.new

      described_class.new(chat_session, git: git).attach_repository!(repository)

      fetch = git.commands.find { |command| command[:args].first == "fetch" }
      expect(fetch[:args]).to eq(
        [
          "fetch",
          "https://token@example.com/acme/widgets.git",
          "+refs/heads/main:refs/remotes/origin/main",
          "--prune"
        ]
      )
      expect(fetch[:args]).not_to include("origin")
    end

    # The per-turn refresh (ChatTurnJob#refresh_attached_repository_checkouts!)
    # sits between the operator's message and the agent starting, so it is the
    # one clone/fetch that most needs the mirror -- and it was the last one
    # still going straight to the host while `clone!` had used the mirror all
    # along.
    it "refreshes an existing checkout through the workspace git transport when one is registered" do
      path = described_class.repo_path_for(chat_session, repository)
      FileUtils.mkdir_p(path.join(".git", "info"))
      transport = Object.new
      transport.define_singleton_method(:url) { "http://mirror/v1/repositories/7" }
      transport.define_singleton_method(:env) { { "GIT_MIRROR" => "1" } }
      transport.define_singleton_method(:register!) { nil }
      Syrus::PluginRegistry.register_direct(:workspace_git_transport, Class.new do
        include Syrus::Plugin::WorkspaceGitTransport
        define_singleton_method(:available_for?) { |_repository| true }
        define_singleton_method(:build) { |repository:, user:| transport }
      end)
      git = ChatWorkspaceRecordingGitRunner.new

      described_class.new(chat_session, git: git).attach_repository!(repository)

      fetches = git.commands.select { |command| command[:args].first == "fetch" }
      expect(fetches).not_to be_empty
      fetches.each do |fetch|
        expect(fetch[:args]).to include("http://mirror/v1/repositories/7", "+refs/heads/main:refs/remotes/origin/main")
        expect(fetch[:args]).not_to include("origin", repository.remote_url)
        expect(fetch[:kwargs][:env]).to include("GIT_MIRROR" => "1")
      end
    end

    it "resolves ChatSession#repository (and its file tree) to the most recently attached repository" do
      described_class.attach_repository!(chat_session, repository)

      other_bare_remote_dir = Pathname.new(Dir.mktmpdir("syrus-chatws-bare-2"))
      Dir.mktmpdir("syrus-chatws-seed-2") do |seed|
        sh("git init -q -b main #{seed}")
        File.write(Pathname.new(seed).join("README.md"), "# Gadgets\n")
        sh("git -C #{seed} add README.md")
        sh("git -C #{seed} commit -q -m 'initial' --author='Seed <s@e>'")
        sh("git clone -q --bare #{seed} #{other_bare_remote_dir}")
      end
      other_repository = Factories.repository(user: user, owner: "acme", name: "gadgets", default_branch: "main")
      allow_any_instance_of(Repository).to receive(:remote_url) do |instance|
        instance.name == "gadgets" ? "file://#{other_bare_remote_dir}" : "file://#{bare_remote_dir}"
      end
      allow_any_instance_of(Repository).to receive(:authenticated_push_url) do |instance, *|
        instance.name == "gadgets" ? "file://#{other_bare_remote_dir}" : "file://#{bare_remote_dir}"
      end

      described_class.attach_repository!(chat_session, other_repository)
      chat_session.reload

      expect(chat_session.attached_repositories).to contain_exactly(repository, other_repository)
      expect(chat_session.repository).to eq(other_repository)

      result = described_class.file_tree(chat_session, chat_session.repository)
      expect(result[:files]).to include("README.md")

      checkout_path = described_class.repo_path_for(chat_session, other_repository)
      expect(checkout_path.join("README.md").read).to include("Gadgets")
    ensure
      FileUtils.rm_rf(other_bare_remote_dir) if other_bare_remote_dir
    end
  end

  describe "workspace_git_transport preference" do
    let(:mirror_bare_dir) { Pathname.new(Dir.mktmpdir("syrus-chatws-mirror-bare")) }

    after { FileUtils.rm_rf(mirror_bare_dir) }

    def register_transport(url:, register_calls: nil, register_error: nil)
      Syrus::PluginRegistry.register_direct(:workspace_git_transport, Class.new do
        include Syrus::Plugin::WorkspaceGitTransport

        define_singleton_method(:available_for?) { |_repository| true }
        define_singleton_method(:build) do |repository:, user:|
          instance = Object.new
          instance.define_singleton_method(:url) { url }
          instance.define_singleton_method(:env) { {} }
          instance.define_singleton_method(:register!) do
            register_calls&.push(:called)
            raise register_error if register_error
          end
          instance
        end
      end)
    end

    it "shallow-clones a repository attachment from the registered transport instead of the hosting platform" do
      sh("git clone -q --bare #{bare_remote_dir} #{mirror_bare_dir}")
      Dir.mktmpdir("syrus-chatws-mirror-seed") do |work|
        sh("git clone -q #{mirror_bare_dir} #{work}")
        File.write(File.join(work, "from-mirror.txt"), "mirror content")
        sh("git -C #{work} add from-mirror.txt")
        sh("git -C #{work} commit -q -m 'mirror-only commit' --author='Seed <s@e>'")
        sh("git -C #{work} push -q origin HEAD:main")
      end
      register_transport(url: "file://#{mirror_bare_dir}")

      path = described_class.attach_repository!(chat_session, repository)

      expect(path.join("from-mirror.txt")).to exist
    end

    it "falls back to the hosting platform, after one registration retry, when the transport fails outright" do
      register_calls = []
      register_transport(url: "file://#{mirror_bare_dir}/does-not-exist", register_calls: register_calls)

      path = described_class.attach_repository!(chat_session, repository)

      expect(path.join("README.md")).to exist
      expect(register_calls).to eq([ :called ])
    end

    it "falls back to the hosting platform when mirror registration is unavailable" do
      register_transport(
        url: "file://#{mirror_bare_dir}/does-not-exist",
        register_error: RepositoryContent::Unavailable.new("git mirror: missing or invalid token")
      )

      path = described_class.attach_repository!(chat_session, repository)

      expect(path.join("README.md")).to exist
      expect(chat_session.reload.attached_repositories).to contain_exactly(repository)
    end
  end

  describe ".ensure_coding_checkout!" do
    it "full-clones the repository on the default branch on first call" do
      described_class.ensure_coding_checkout!(chat_session, repository)

      path = described_class.repo_path_for(chat_session, repository)
      expect(path.join(".git")).to exist
      branch = `git -C #{path} rev-parse --abbrev-ref HEAD`.strip
      expect(branch).to eq("main")
      expect(chat_session.reload.coding_checkout_branch).to eq("main")
    end

    it "is idempotent when coding_checkout_branch is already set" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      branch_before = chat_session.reload.coding_checkout_branch
      path_before = described_class.repo_path_for(chat_session, repository)
      # A re-clone would rm_rf and recreate the directory, dropping this marker.
      # (git config self-heal legitimately rewrites .git/config on every call,
      # so directory mtime is not a reliable "no re-clone happened" signal.)
      File.write(path_before.join("marker.txt"), "kept")

      described_class.ensure_coding_checkout!(chat_session, repository)

      expect(chat_session.reload.coding_checkout_branch).to eq(branch_before)
      expect(path_before.join("marker.txt")).to exist
    end

    it "replaces an existing shallow checkout with a full clone" do
      shallow_path = described_class.repo_path_for(chat_session, repository)
      FileUtils.mkdir_p(shallow_path.join(".git").to_s)
      File.write(shallow_path.join(".git", "shallow").to_s, "stubbed\n")

      described_class.ensure_coding_checkout!(chat_session, repository)

      expect(shallow_path.join(".git")).to exist
      expect(`git -C #{shallow_path} rev-parse --abbrev-ref HEAD`.strip).to eq("main")
    end

    it "records a repository attachment on the session" do
      described_class.ensure_coding_checkout!(chat_session, repository)

      expect(chat_session.reload.attached_repositories).to include(repository)
    end

    it "configures repo-local git identity for the chat owner on first clone" do
      described_class.ensure_coding_checkout!(chat_session, repository)

      path = described_class.repo_path_for(chat_session, repository)
      expect(described_class.git_value(path, "config", "--local", "user.name")).to eq("Ada Lovelace")
      expect(described_class.git_value(path, "config", "--local", "user.email")).to eq(user.email_address)
    end

    it "self-heals repo-local git identity on an existing checkout that is missing it" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      path = described_class.repo_path_for(chat_session, repository)
      sh("git -C #{path} config --local --unset user.name")
      sh("git -C #{path} config --local --unset user.email")

      described_class.ensure_coding_checkout!(chat_session, repository)

      expect(described_class.git_value(path, "config", "--local", "user.name")).to eq("Ada Lovelace")
      expect(described_class.git_value(path, "config", "--local", "user.email")).to eq(user.email_address)
    end

    it "enqueues ChatWorkspacePrepareJob after setting up the coding checkout" do
      expect {
        described_class.ensure_coding_checkout!(chat_session, repository)
      }.to have_enqueued_job(ChatWorkspacePrepareJob).with(chat_session.id, repository.id).on_queue("chat")
    end

    it "records prep as queued when setup enqueues asynchronous preparation" do
      described_class.ensure_coding_checkout!(chat_session, repository)

      chat_session.reload
      expect(chat_session.coding_checkout_prepare_status).to eq("queued")
      expect(chat_session.coding_checkout_prepare_started_at).to be_nil
      expect(chat_session.coding_checkout_prepare_finished_at).to be_nil
      expect(chat_session.coding_checkout_prepare_failure).to be_nil
    end

    it "does not enqueue ChatWorkspacePrepareJob when coding checkout is already set" do
      described_class.ensure_coding_checkout!(chat_session, repository)

      expect {
        described_class.ensure_coding_checkout!(chat_session, repository)
      }.not_to have_enqueued_job(ChatWorkspacePrepareJob)
    end

    context "relay credentials" do
      before { ChatWorkspaceRelay.relay_address = "127.0.0.1:9283" }
      after  { ChatWorkspaceRelay.relay_address = nil }

      it "writes coding_relay_address and coding_relay_token when relay is present" do
        described_class.ensure_coding_checkout!(chat_session, repository)

        chat_session.reload
        expect(chat_session.coding_relay_address).to eq("127.0.0.1:9283")
        expect(chat_session.coding_relay_token).to be_present
        expect(chat_session.coding_relay_token.length).to eq(64)
      end

      it "does not overwrite existing relay credentials on a second call" do
        described_class.ensure_coding_checkout!(chat_session, repository)
        original_token = chat_session.reload.coding_relay_token

        described_class.ensure_coding_checkout!(chat_session, repository)

        expect(chat_session.reload.coding_relay_token).to eq(original_token)
      end

      it "refreshes relay credentials when the checkout moves to another relay" do
        described_class.ensure_coding_checkout!(chat_session, repository)
        original_token = chat_session.reload.coding_relay_token

        ChatWorkspaceRelay.relay_address = "127.0.0.1:9284"
        described_class.ensure_coding_checkout!(chat_session, repository)

        chat_session.reload
        expect(chat_session.coding_relay_address).to eq("127.0.0.1:9284")
        expect(chat_session.coding_relay_token).to be_present
        expect(chat_session.coding_relay_token).not_to eq(original_token)
      end

      it "does not write relay credentials when relay_address is nil" do
        ChatWorkspaceRelay.relay_address = nil
        allow(ChatWorkspaceRelay).to receive(:ensure_running!).and_return(nil)

        described_class.ensure_coding_checkout!(chat_session, repository)

        expect(chat_session.reload.coding_relay_address).to be_nil
        expect(chat_session.reload.coding_relay_token).to be_nil
      end

      it "starts the relay lazily before writing relay credentials" do
        ChatWorkspaceRelay.relay_address = nil
        allow(ChatWorkspaceRelay).to receive(:ensure_running!).and_return("127.0.0.1:9285")

        described_class.ensure_coding_checkout!(chat_session, repository)

        expect(chat_session.reload.coding_relay_address).to eq("127.0.0.1:9285")
        expect(chat_session.coding_relay_token).to be_present
      end

      it "re-writes relay credentials after a reclaim cleared them" do
        described_class.ensure_coding_checkout!(chat_session, repository)
        described_class.reclaim_coding_checkout!(chat_session)
        chat_session.reload
        expect(chat_session.coding_relay_address).to be_nil

        described_class.ensure_coding_checkout!(chat_session, repository)

        chat_session.reload
        expect(chat_session.coding_relay_address).to eq("127.0.0.1:9283")
        expect(chat_session.coding_relay_token).to be_present
      end
    end
  end

  describe ".attach_repository!" do
    context "relay credentials" do
      before { ChatWorkspaceRelay.relay_address = "127.0.0.1:9283" }
      after  { ChatWorkspaceRelay.relay_address = nil }

      it "writes relay credentials for read-only attached repository previews" do
        described_class.attach_repository!(chat_session, repository)

        chat_session.reload
        expect(chat_session.coding_relay_address).to eq("127.0.0.1:9283")
        expect(chat_session.coding_relay_token).to be_present
        expect(chat_session.coding_checkout_branch).to be_nil
      end
    end

    context "workspace_storage_key" do
      it "stamps workspace_storage_key from WorkerStorageIdentity.key on first write" do
        described_class.attach_repository!(chat_session, repository)

        expect(chat_session.reload.workspace_storage_key).to eq(WorkerStorageIdentity.key)
      end

      it "does not clobber workspace_storage_key when it already matches this worker" do
        described_class.attach_repository!(chat_session, repository)
        key = chat_session.reload.workspace_storage_key

        described_class.attach_repository!(chat_session, repository)

        expect(chat_session.reload.workspace_storage_key).to eq(key)
      end

      it "updates workspace_storage_key when it points at a different worker" do
        chat_session.update_columns(workspace_storage_key: "some-other-worker-key")

        described_class.attach_repository!(chat_session, repository)

        expect(chat_session.reload.workspace_storage_key).to eq(WorkerStorageIdentity.key)
        expect(chat_session.workspace_storage_key).not_to eq("some-other-worker-key")
      end
    end
  end

  describe ".ensure_job_branch_checkout!" do
    let(:job_branch) { "syrus/fix-login-42" }

    before do
      # Push a job branch to the bare remote so the clone can check it out.
      Dir.mktmpdir("syrus-chatws-branch-seed") do |tmp|
        sh("git clone -q #{bare_remote_dir} #{tmp}")
        sh("git -C #{tmp} checkout -b #{job_branch}")
        File.write(Pathname.new(tmp).join("feature.txt"), "job feature\n")
        sh("git -C #{tmp} add feature.txt")
        sh("git -C #{tmp} commit -q -m 'job commit' --author='Seed <s@e>'")
        sh("git -C #{tmp} push -q origin #{job_branch}")
      end
    end

    it "clones the repository checked out at the job branch" do
      described_class.ensure_job_branch_checkout!(chat_session, repository, job_branch)

      path = described_class.repo_path_for(chat_session, repository)
      expect(path.join(".git")).to exist
      branch = `git -C #{path} rev-parse --abbrev-ref HEAD`.strip
      expect(branch).to eq(job_branch)
      expect(chat_session.reload.coding_checkout_branch).to eq(job_branch)
    end

    it "is idempotent when coding_checkout_branch already equals the job branch" do
      described_class.ensure_job_branch_checkout!(chat_session, repository, job_branch)
      path = described_class.repo_path_for(chat_session, repository)
      # A re-clone would rm_rf and recreate the directory, dropping this marker.
      # (git config self-heal legitimately rewrites .git/config on every call,
      # so directory mtime is not a reliable "no re-clone happened" signal.)
      File.write(path.join("marker.txt"), "kept")

      described_class.ensure_job_branch_checkout!(chat_session, repository, job_branch)

      expect(path.join("marker.txt")).to exist
    end

    it "replaces an existing checkout when called with a different branch" do
      # First set up a regular coding checkout
      described_class.ensure_coding_checkout!(chat_session, repository)
      expect(chat_session.reload.coding_checkout_branch).to eq("main")

      described_class.ensure_job_branch_checkout!(chat_session, repository, job_branch)

      path = described_class.repo_path_for(chat_session, repository)
      expect(`git -C #{path} rev-parse --abbrev-ref HEAD`.strip).to eq(job_branch)
      expect(chat_session.reload.coding_checkout_branch).to eq(job_branch)
    end

    it "records a repository attachment on the session" do
      described_class.ensure_job_branch_checkout!(chat_session, repository, job_branch)

      expect(chat_session.reload.attached_repositories).to include(repository)
    end

    it "configures repo-local git identity for the chat owner on the job branch checkout" do
      described_class.ensure_job_branch_checkout!(chat_session, repository, job_branch)

      path = described_class.repo_path_for(chat_session, repository)
      expect(described_class.git_value(path, "config", "--local", "user.name")).to eq("Ada Lovelace")
      expect(described_class.git_value(path, "config", "--local", "user.email")).to eq(user.email_address)
    end

    it "self-heals git identity on an already-checked-out job branch" do
      described_class.ensure_job_branch_checkout!(chat_session, repository, job_branch)
      path = described_class.repo_path_for(chat_session, repository)
      sh("git -C #{path} config --local --unset user.name")

      described_class.ensure_job_branch_checkout!(chat_session, repository, job_branch)

      expect(described_class.git_value(path, "config", "--local", "user.name")).to eq("Ada Lovelace")
    end

    it "enqueues ChatWorkspacePrepareJob after setting up the job branch checkout" do
      expect {
        described_class.ensure_job_branch_checkout!(chat_session, repository, job_branch)
      }.to have_enqueued_job(ChatWorkspacePrepareJob).with(chat_session.id, repository.id).on_queue("chat")
    end

    it "does not enqueue ChatWorkspacePrepareJob when already on the same job branch" do
      described_class.ensure_job_branch_checkout!(chat_session, repository, job_branch)

      expect {
        described_class.ensure_job_branch_checkout!(chat_session, repository, job_branch)
      }.not_to have_enqueued_job(ChatWorkspacePrepareJob)
    end

    it "makes the job branch files accessible in the checkout" do
      described_class.ensure_job_branch_checkout!(chat_session, repository, job_branch)

      path = described_class.repo_path_for(chat_session, repository)
      expect(path.join("feature.txt").read).to include("job feature")
    end
  end

  describe ".uncommitted_changes?" do
    it "returns false for a clean working tree" do
      described_class.attach_repository!(chat_session, repository)
      path = described_class.repo_path_for(chat_session, repository)

      expect(described_class.uncommitted_changes?(path)).to eq(false)
    end

    it "returns true when there is an untracked file" do
      described_class.attach_repository!(chat_session, repository)
      path = described_class.repo_path_for(chat_session, repository)
      File.write(path.join("new_file.txt").to_s, "change\n")

      expect(described_class.uncommitted_changes?(path)).to eq(true)
    end

    it "returns true when there is a modified tracked file" do
      described_class.attach_repository!(chat_session, repository)
      path = described_class.repo_path_for(chat_session, repository)
      File.open(path.join("README.md").to_s, "a") { |f| f.puts "change" }

      expect(described_class.uncommitted_changes?(path)).to eq(true)
    end

    it "returns false for a path with no .git directory" do
      path = Pathname.new("/tmp/not-a-git-repo-#{SecureRandom.hex(4)}")
      expect(described_class.uncommitted_changes?(path)).to eq(false)
    end
  end

  describe ".cancel_coding_checkout!" do
    it "clears default-branch coding checkout state on the session" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      path = described_class.repo_path_for(chat_session, repository)
      expect(`git -C #{path} rev-parse --abbrev-ref HEAD`.strip).to eq("main")

      described_class.cancel_coding_checkout!(chat_session, repository)

      expect(chat_session.reload.coding_checkout_branch).to be_nil
      expect(chat_session.coding_checkout_uncommitted).to eq(false)
      expect(`git -C #{path} rev-parse --abbrev-ref HEAD`.strip).to eq("main")
    end

    it "is a no-op when coding_checkout_branch is not set" do
      expect {
        described_class.cancel_coding_checkout!(chat_session, repository)
      }.not_to raise_error

      expect(chat_session.reload.coding_checkout_branch).to be_nil
    end

    it "clears state even when the checkout directory does not exist" do
      chat_session.update_columns(coding_checkout_branch: "syrus-chat-missing", coding_checkout_uncommitted: true)

      described_class.cancel_coding_checkout!(chat_session, repository)

      expect(chat_session.reload.coding_checkout_branch).to be_nil
      expect(chat_session.coding_checkout_uncommitted).to eq(false)
    end

    it "clears coding_relay_address and coding_relay_token on cancel" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      chat_session.update_columns(
        coding_relay_address: "127.0.0.1:9283",
        coding_relay_token: "tok"
      )

      described_class.cancel_coding_checkout!(chat_session, repository)

      chat_session.reload
      expect(chat_session.coding_relay_address).to be_nil
      expect(chat_session.coding_relay_token).to be_nil
    end
  end

  describe ".file_tree" do
    it "returns complete file lists larger than GitRunner's default capture limit" do
      checkout_path = described_class.repo_path_for(chat_session, repository)
      sh("git init -q -b main #{checkout_path}")
      paths = Array.new(20_000) { |index| "directory/#{index.to_s.rjust(6, '0')}-#{'x' * 48}.rb" }
      expect(paths.join("\0").bytesize).to be > 1.megabyte
      # Populate the index without creating thousands of files on the worker.
      blob = sh("git -C #{checkout_path} hash-object -w --stdin < /dev/null").strip
      index = paths.map { |path| "100644 #{blob}\t#{path}\n" }.join
      _, error, status = Open3.capture3("git", "update-index", "--index-info", stdin_data: index, chdir: checkout_path.to_s)
      expect(status).to be_success, error

      result = described_class.file_tree(chat_session, repository)

      expect(result[:files]).to eq(paths)
    end

    it "raises instead of returning a partial file list when the explicit limit is exceeded" do
      checkout_path = described_class.repo_path_for(chat_session, repository)
      FileUtils.mkdir_p(checkout_path.join(".git"))
      git = GitRunner.new
      allow(git).to receive(:capture).and_return(git_capture(stdout: "partial", stdout_truncated: true))

      expect {
        described_class.new(chat_session, git: git).file_tree(repository)
      }.to raise_error(ChatWorkspace::GitOutputTooLarge)
    end

    it "returns a sorted flat file list from the coding checkout" do
      described_class.ensure_coding_checkout!(chat_session, repository)

      result = described_class.file_tree(chat_session, repository)

      expect(result).not_to be_nil
      expect(result[:files]).to be_an(Array)
      expect(result[:files]).to include("README.md")
      expect(result[:checkout_branch]).to eq("main")
    end

    it "excludes .git directory entries" do
      described_class.ensure_coding_checkout!(chat_session, repository)

      result = described_class.file_tree(chat_session, repository)

      expect(result[:files]).not_to include(match(%r{\A\.git/}))
      expect(result[:files]).not_to include(".git")
    end

    it "includes nonignored untracked files without listing ignored workspace files" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      File.write(checkout_path.join("new-file.txt"), "new\n")
      File.write(checkout_path.join("ignored-file.txt"), "ignored\n")
      sh("git -C #{checkout_path} config --local core.excludesFile #{checkout_path}/.git/info/exclude")
      File.write(checkout_path.join(".git/info/exclude"), "ignored-file.txt\n")

      result = described_class.file_tree(chat_session, repository)

      expect(result[:files]).to include("new-file.txt")
      expect(result[:files]).not_to include("ignored-file.txt")
    end

    it "returns nil when the coding checkout directory does not exist" do
      result = described_class.file_tree(chat_session, repository)

      expect(result).to be_nil
    end

    it "returns the file tree from a selected commit ref" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      initial_sha = sh("git -C #{checkout_path} rev-parse HEAD").strip
      File.write(checkout_path.join("NEW.md").to_s, "# New\n")
      sh("git -C #{checkout_path} add NEW.md")
      sh("git -C #{checkout_path} commit -q -m 'add new file'")

      result = described_class.file_tree(chat_session, repository, ref: initial_sha)

      expect(result).not_to be_nil
      expect(result[:files]).to include("README.md")
      expect(result[:files]).not_to include("NEW.md")
      expect(result[:checkout_branch]).to eq("main")
    end
  end

  describe ".file_content" do
    it "returns the content of an existing file" do
      described_class.ensure_coding_checkout!(chat_session, repository)

      result = described_class.file_content(chat_session, repository, "README.md")

      expect(result).not_to be_nil
      expect(result[:binary]).to eq(false)
      expect(result[:too_large]).to eq(false)
      expect(result[:content]).to include("Widgets")
      expect(result[:preview_kind]).to eq("markdown")
    end

    it "preserves UTF-8 symbols in file content" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      File.write(checkout_path.join("README.md").to_s, "Step -> Run\nStep → Run\n")

      result = described_class.file_content(chat_session, repository, "README.md")

      expect(result).not_to be_nil
      expect(result[:content]).to include("Step → Run")
      expect(result[:content]).not_to include("���")
    end

    it "returns nil for a nonexistent file" do
      described_class.ensure_coding_checkout!(chat_session, repository)

      result = described_class.file_content(chat_session, repository, "no_such_file.rb")

      expect(result).to be_nil
    end

    it "returns nil for path traversal attempts" do
      described_class.ensure_coding_checkout!(chat_session, repository)

      result = described_class.file_content(chat_session, repository, "../../../etc/passwd")

      expect(result).to be_nil
    end

    it "returns nil for symlinks that escape the checkout" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      outside = Pathname.new(Dir.mktmpdir("syrus-chatws-secret"))
      File.write(outside.join("secret.txt").to_s, "host secret")
      FileUtils.ln_s(outside.join("secret.txt").to_s, checkout_path.join("secret-link.txt").to_s)

      result = described_class.file_content(chat_session, repository, "secret-link.txt")

      expect(result).to be_nil
    ensure
      FileUtils.rm_rf(outside.to_s) if outside
    end

    it "returns nil when the checkout does not exist" do
      result = described_class.file_content(chat_session, repository, "README.md")

      expect(result).to be_nil
    end

    it "returns file content from a selected commit ref" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      initial_sha = sh("git -C #{checkout_path} rev-parse HEAD").strip
      File.write(checkout_path.join("README.md").to_s, "# Changed\n")
      sh("git -C #{checkout_path} add README.md")
      sh("git -C #{checkout_path} commit -q -m 'change readme'")

      result = described_class.file_content(chat_session, repository, "README.md", ref: initial_sha)

      expect(result).not_to be_nil
      expect(result[:content]).to eq("# Widgets\n")
    end

    it "preserves UTF-8 symbols in file content from a selected commit ref" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      File.write(checkout_path.join("README.md").to_s, "Step → Run\n")
      sh("git -C #{checkout_path} add README.md")
      sh("git -C #{checkout_path} commit -q -m 'add unicode arrow'")
      unicode_sha = sh("git -C #{checkout_path} rev-parse HEAD").strip
      File.write(checkout_path.join("README.md").to_s, "Step -> Run\n")
      sh("git -C #{checkout_path} add README.md")
      sh("git -C #{checkout_path} commit -q -m 'replace arrow'")

      result = described_class.file_content(chat_session, repository, "README.md", ref: unicode_sha)

      expect(result).not_to be_nil
      expect(result[:content]).to eq("Step → Run\n")
      expect(result[:content]).not_to include("���")
    end
  end

  describe ".file_bytes" do
    it "returns exact binary bytes from the jailed checkout" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      bytes = "\x89PNG\r\n\x1A\n\x00preview".b
      File.binwrite(checkout_path.join("logo.png"), bytes)

      expect(described_class.file_bytes(chat_session, repository, "logo.png")).to eq(bytes)
    end

    it "returns exact bytes from a selected ref" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      File.binwrite(checkout_path.join("logo.png"), "old".b)
      sh("git -C #{checkout_path} add logo.png")
      sh("git -C #{checkout_path} commit -q -m 'add image'")
      sha = sh("git -C #{checkout_path} rev-parse HEAD").strip
      File.binwrite(checkout_path.join("logo.png"), "new".b)

      expect(described_class.file_bytes(chat_session, repository, "logo.png", ref: sha)).to eq("old".b)
    end

    it "rejects traversal and symlink escapes" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      outside = Pathname.new(Dir.mktmpdir("syrus-chatws-preview"))
      File.binwrite(outside.join("secret.png"), "secret")
      FileUtils.ln_s(outside.join("secret.png"), checkout_path.join("secret.png"))

      expect(described_class.file_bytes(chat_session, repository, "../secret.png")).to be_nil
      expect(described_class.file_bytes(chat_session, repository, "secret.png")).to be_nil
    ensure
      FileUtils.rm_rf(outside.to_s) if outside
    end

    it "denies binary bytes when a workspace read policy applies" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      File.binwrite(checkout_path.join("logo.png"), "\x89PNG\r\n\x1A\n\x00preview".b)
      workspace = described_class.new(chat_session)
      chat_session.define_singleton_method(:workspace_file_read_policy) do |path|
        Struct.new(:max_bytes).new(100) if path == "logo.png"
      end

      result = workspace.file_bytes_result(repository, "logo.png")

      expect(result.status).to eq(:forbidden)
      expect(result.bytes).to be_nil
    end
  end

  describe ".html_preview_bundle" do
    let(:checkout_path) do
      described_class.ensure_coding_checkout!(chat_session, repository)
      described_class.repo_path_for(chat_session, repository)
    end

    def write(relative, body)
      FileUtils.mkdir_p(checkout_path.join(relative).dirname)
      File.binwrite(checkout_path.join(relative), body)
    end

    def commit_all(message = "snapshot")
      sh("git -C #{checkout_path} add -A -f")
      sh("git -C #{checkout_path} commit -q -m '#{message}'")
      sh("git -C #{checkout_path} rev-parse HEAD").strip
    end

    def bundle(path = "site/index.html", **options)
      described_class.html_preview_bundle(chat_session, repository, path, **options)
    end

    it "never exposes the whole checkout for a root-level page, only files it references" do
      write("index.html", '<link href="css/app.css"><img src="./img/a.png"><a href="https://x.test/y">')
      write("css/app.css", "body{}")
      write("img/a.png", "png")
      write("unrelated/data.json", "{}")
      write("notes.txt", "private")
      sha = commit_all

      [ { ref: sha }, {} ].each do |options|
        result = bundle("index.html", **options)

        expect(result.status).to eq(:ok)
        expect(result.files.keys).to match_array(%w[index.html css/app.css img/a.png])
      end
    end

    it "bundles the entry directory only, with paths relative to the derived root" do
      write("site/index.html", "<link href=css/app.css>")
      write("site/css/app.css", "body{}")
      write("other/secret-page.html", "nope")
      write("top.txt", "outside the root")
      sha = commit_all

      result = bundle(ref: sha)

      expect(result.status).to eq(:ok)
      expect(result.root).to eq("site")
      expect(result.entry).to eq("index.html")
      expect(result.files.keys).to eq(%w[index.html css/app.css])
      expect(result.revision).to eq(sha)
    end

    it "serves the committed content at the selected ref, not the later checkout" do
      write("site/index.html", "old")
      old_sha = commit_all("old")
      write("site/index.html", "new")
      new_sha = commit_all("new")

      expect(bundle(ref: old_sha).files["index.html"]).to eq("old".b)
      expect(bundle(ref: new_sha).files["index.html"]).to eq("new".b)
      expect(bundle(ref: old_sha).revision).not_to eq(bundle(ref: new_sha).revision)
    end

    it "snapshots the live checkout and changes its revision when content changes" do
      write("site/index.html", "one")
      first = bundle
      write("site/index.html", "two")
      second = bundle

      expect(first.status).to eq(:ok)
      expect(first.revision).to start_with("live-")
      expect(second.revision).not_to eq(first.revision)
    end

    it "leaves out symlinks, hidden files, credential names, dependencies and ignored files" do
      outside = Pathname.new(Dir.mktmpdir("syrus-chatws-html"))
      File.binwrite(outside.join("host-secret"), "host secret")
      write("site/index.html", "<p>hi</p>")
      write("site/.env", "TOKEN=1")
      write("site/.hidden/a.js", "x")
      write("site/id_rsa", "key")
      write("site/deploy.pem", "pem")
      write("site/node_modules/dep/index.js", "x")
      write("site/ignored.js", "ignored")
      write(".gitignore", "ignored.js\n")
      FileUtils.ln_s(outside.join("host-secret"), checkout_path.join("site/link.txt"))
      FileUtils.ln_s(outside, checkout_path.join("site/linkdir"))

      expect(bundle.files.keys).to eq(%w[index.html])
      sha = commit_all
      expect(bundle(ref: sha).files.keys).to include("index.html")
      expect(bundle(ref: sha).files.keys).not_to include("ignored.js")
      expect(bundle(ref: sha).files.keys).not_to include("link.txt", ".env", "id_rsa", "deploy.pem")
      expect(bundle(ref: sha).files.keys.grep(/linkdir|node_modules|hidden/)).to be_empty
    ensure
      FileUtils.rm_rf(outside.to_s) if outside
    end

    it "ignores unrelated .gitignore files and fails closed on too many relevant ones" do
      write("site/index.html", "<p>hi</p>")
      write("site/secret.js", "s")
      write("site/.gitignore", "secret.js\n")
      (0..ChatWorkspace::PREVIEW_MAX_IGNORE_FILES + 5).each { |i| write("other/d#{i}/.gitignore", "x\n") }
      sha = commit_all

      expect(bundle(ref: sha).files.keys).to eq(%w[index.html])

      (0..ChatWorkspace::PREVIEW_MAX_IGNORE_FILES + 5).each { |i| write("site/d#{i}/p.js", "x"); write("site/d#{i}/.gitignore", "y\n") }
      sha2 = commit_all
      expect(bundle(ref: sha2).files).to be_empty
    end

    it "does not trust a symlinked .gitignore to negate an ancestor ignore rule" do
      write("site/index.html", "<p>hi</p>")
      write("site/sub/secret.js", "s")
      write(".gitignore", "secret.js\n")
      write("negate.txt", "!secret.js\n")
      FileUtils.ln_s("../../negate.txt", checkout_path.join("site/sub/.gitignore"))
      sha = commit_all

      expect(bundle(ref: sha).files.keys).to eq(%w[index.html])
    end

    it "rejects traversal, non-HTML entries, missing entries and denied entries" do
      write("site/index.html", "ok")
      write("site/notes.txt", "text")
      write(".env.html", "x")
      commit_all

      expect(bundle("../escape.html").status).to eq(:not_found)
      expect(bundle("site/notes.txt").status).to eq(:unsupported)
      expect(bundle("site/missing.html").status).to eq(:not_found)
      expect(bundle(".env.html").status).to eq(:forbidden)
      expect(bundle("site/index.html", ref: "not-a-sha").status).to eq(:not_found)
    end

    it "skips oversized assets and rejects an oversized entry" do
      stub_const("ChatWorkspace::PREVIEW_MAX_FILE_BYTES", 10)
      write("site/index.html", "small")
      write("site/big.js", "x" * 11)
      result = bundle

      expect(result.files.keys).to eq(%w[index.html])
      expect(result.skipped).to eq([ { path: "big.js", reason: "too_large" } ])

      write("site/index.html", "y" * 11)
      expect(bundle.status).to eq(:too_large)
    end

    it "stops at the file-count and total-byte caps and flags truncation" do
      stub_const("ChatWorkspace::PREVIEW_MAX_FILES", 2)
      write("site/index.html", "e")
      write("site/a.js", "a")
      write("site/b.js", "b")
      result = bundle

      expect(result.files.keys).to eq(%w[index.html a.js])
      expect(result.truncated).to be(true)
      expect(result.skipped).to eq([ { path: "b.js", reason: "limit" } ])

      stub_const("ChatWorkspace::PREVIEW_MAX_FILES", 10)
      stub_const("ChatWorkspace::PREVIEW_MAX_TOTAL_BYTES", 2)
      expect(bundle.files.keys).to eq(%w[index.html a.js])
    end

    it "denies files the chat read policy denies" do
      write("site/index.html", "ok")
      write("site/private.js", "p")
      workspace = described_class.new(chat_session)
      chat_session.define_singleton_method(:workspace_file_read_policy) do |path|
        Struct.new(:max_bytes).new(1) if path == "site/private.js"
      end

      result = workspace.html_preview_bundle(repository, "site/index.html")

      expect(result.files.keys).to eq(%w[index.html])
    end
  end

  describe ".coding_diff" do
    it "returns complete diffs larger than GitRunner's default capture limit" do
      checkout_path = described_class.repo_path_for(chat_session, repository)
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path.join("README.md").write("changed line\n" * 90_000)
      diff = sh("git -C #{checkout_path} diff HEAD")
      expect(diff.bytesize).to be > 1.megabyte

      result = described_class.coding_diff(chat_session, repository, mode: :turn)

      expect(result).to eq(diff)
    end

    it "raises instead of returning a partial coding diff when the explicit limit is exceeded" do
      checkout_path = described_class.repo_path_for(chat_session, repository)
      FileUtils.mkdir_p(checkout_path.join(".git"))
      git = GitRunner.new
      allow(git).to receive(:capture).and_return(git_capture(stdout: "partial", stdout_truncated: true))

      expect {
        described_class.new(chat_session, git: git).coding_diff(repository, mode: :turn)
      }.to raise_error(ChatWorkspace::GitOutputTooLarge)
    end

    it "returns cumulative diff (origin vs working tree) for modified tracked files" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      File.write(checkout_path.join("README.md").to_s, "# Changed\n")

      result = described_class.coding_diff(chat_session, repository, mode: :cumulative)

      expect(result).to include("Changed")
    end

    it "returns turn diff (HEAD vs working tree uncommitted changes)" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      File.write(checkout_path.join("README.md").to_s, "# Turn change\n")

      result = described_class.coding_diff(chat_session, repository, mode: :turn)

      expect(result).to include("Turn change")
    end

    it "returns empty string when checkout does not exist" do
      result = described_class.coding_diff(chat_session, repository, mode: :cumulative)

      expect(result).to eq("")
    end

    it "defaults to cumulative mode" do
      described_class.ensure_coding_checkout!(chat_session, repository)

      result = described_class.coding_diff(chat_session, repository)

      expect(result).to be_a(String)
    end

    it "returns a single-commit diff for a selected ref" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      File.write(checkout_path.join("README.md").to_s, "# Changed\n")
      sh("git -C #{checkout_path} add README.md")
      sh("git -C #{checkout_path} commit -q -m 'change readme'")
      sha = sh("git -C #{checkout_path} rev-parse HEAD").strip

      result = described_class.coding_diff(chat_session, repository, ref: sha)

      expect(result).to include("diff --git a/README.md b/README.md")
      expect(result).to include("+# Changed")
    end

    it "includes untracked new files in the cumulative diff" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      File.write(checkout_path.join("new_file.rb").to_s, "puts 'hi'\n")

      result = described_class.coding_diff(chat_session, repository, mode: :cumulative)

      expect(result).to include("diff --git a/new_file.rb b/new_file.rb")
      expect(result).to include("new file mode")
      expect(result).to include("+puts 'hi'")
    end

    it "includes untracked new files in the turn diff" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      File.write(checkout_path.join("new_file.rb").to_s, "puts 'hi'\n")

      result = described_class.coding_diff(chat_session, repository, mode: :turn)

      expect(result).to include("diff --git a/new_file.rb b/new_file.rb")
      expect(result).to include("new file mode")
    end

    it "includes both modified tracked files and untracked new files together" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      File.write(checkout_path.join("README.md").to_s, "# Changed\n")
      File.write(checkout_path.join("new_file.rb").to_s, "puts 'hi'\n")

      result = described_class.coding_diff(chat_session, repository, mode: :cumulative)

      expect(result).to include("diff --git a/README.md b/README.md")
      expect(result).to include("diff --git a/new_file.rb b/new_file.rb")
    end

    it "does not include gitignored untracked files" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      File.write(checkout_path.join(".gitignore").to_s, "ignored_file.log\n")
      sh("git -C #{checkout_path} add .gitignore")
      sh("git -C #{checkout_path} commit -q -m 'add gitignore'")
      File.write(checkout_path.join("ignored_file.log").to_s, "noise\n")

      result = described_class.coding_diff(chat_session, repository, mode: :cumulative)

      expect(result).not_to include("diff --git a/ignored_file.log")
    end
  end

  describe ".coding_commits" do
    it "returns recent checkout commits with safe truncated messages" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      checkout_path = described_class.repo_path_for(chat_session, repository)
      message = "change " + ("x" * 400)
      File.write(checkout_path.join("README.md").to_s, "# Changed\n")
      sh("git -C #{checkout_path} add README.md")
      sh("git -C #{checkout_path} commit -q -m #{Shellwords.escape(message)}")

      result = described_class.coding_commits(chat_session, repository)

      expect(result[:commits].first[:sha]).to match(/\A[0-9a-f]{40}\z/)
      expect(result[:commits].first[:date]).to match(/\A\d{4}-\d{2}-\d{2} /)
      expect(result[:commits].first[:message].bytesize).to be <= described_class::MAX_COMMIT_MESSAGE_BYTES
    end
  end

  describe ".destroy!" do
    it "removes the workspace path" do
      path = described_class.ensure_root!(chat_session)

      described_class.destroy!(chat_session)

      expect(path).not_to exist
    end

    it "removes the per-chat agent homes alongside the workspace" do
      path = described_class.ensure_root!(chat_session)
      agent_home = described_class.agent_home_for(chat_session, "codex")
      FileUtils.mkdir_p(agent_home.to_s)
      FileUtils.touch(agent_home.join("auth.json").to_s)

      described_class.destroy!(chat_session)

      expect(path).not_to exist
      expect(described_class.agent_homes_root_for_id(chat_session.id)).not_to exist
    end

    it "is idempotent on a missing path" do
      described_class.destroy!(chat_session)
      expect(described_class.path_for(chat_session)).not_to exist
    end
  end

  describe ".remove_artifacts_for_id!" do
    it "rejects non-positive ids" do
      expect { described_class.remove_artifacts_for_id!(0) }.to raise_error(ArgumentError)
      expect { described_class.remove_artifacts_for_id!(-3) }.to raise_error(ArgumentError)
    end

    it "ignores recorded workspace paths outside SYRUS_DATA_ROOT" do
      outside = Pathname.new(Dir.mktmpdir("syrus-chatws-outside"))
      FileUtils.touch(outside.join("keep.txt").to_s)

      described_class.remove_artifacts_for_id!(chat_session.id, recorded_workspace_path: outside.to_s)

      expect(outside.join("keep.txt")).to exist
    ensure
      FileUtils.rm_rf(outside.to_s) if outside
    end

    it "never removes the data root itself when it is passed as the recorded path" do
      marker = Pathname.new(@data_root).join("marker.txt")
      FileUtils.touch(marker.to_s)

      described_class.remove_artifacts_for_id!(chat_session.id, recorded_workspace_path: @data_root)

      expect(marker).to exist
    end
  end

  describe ".prune_idle!" do
    it "removes chat workspaces idle past the retention window and clears the path" do
      path = described_class.ensure_root!(chat_session)
      chat_session.update_columns(last_message_at: 8.days.ago, updated_at: 8.days.ago)

      expect(described_class.prune_idle!(older_than: 7.days)).to eq(1)

      expect(path).not_to exist
      expect(chat_session.reload.workspace_path).to be_nil
    end

    it "prunes the per-chat agent homes alongside the idle workspace" do
      described_class.ensure_root!(chat_session)
      agent_home = described_class.agent_home_for(chat_session, "codex")
      FileUtils.mkdir_p(agent_home.to_s)
      chat_session.update_columns(last_message_at: 8.days.ago, updated_at: 8.days.ago)

      expect(described_class.prune_idle!(older_than: 7.days)).to eq(1)

      expect(described_class.agent_homes_root_for_id(chat_session.id)).not_to exist
    end

    it "leaves recently used chat workspaces alone" do
      path = described_class.ensure_root!(chat_session)
      chat_session.update_columns(last_message_at: 1.day.ago)

      expect(described_class.prune_idle!(older_than: 7.days)).to eq(0)

      expect(path).to exist
      expect(chat_session.reload.workspace_path).to eq(path.to_s)
    end
  end

  describe ".sweep_orphans!" do
    it "removes chat-workspace and agent-home directories whose ChatSession no longer exists" do
      root = Pathname.new(@data_root)
      orphan_workspace = root.join("chat-workspaces", "424242")
      orphan_home = root.join("agent_homes", "chats", "424242")
      live_workspace = root.join("chat-workspaces", chat_session.id.to_s)
      live_home = root.join("agent_homes", "chats", chat_session.id.to_s)
      [ orphan_workspace, orphan_home, live_workspace, live_home ].each { |path| FileUtils.mkdir_p(path.to_s) }

      expect(described_class.sweep_orphans!).to eq(2)

      expect(orphan_workspace).not_to exist
      expect(orphan_home).not_to exist
      expect(live_workspace).to exist
      expect(live_home).to exist
    end

    it "skips non-numeric directory names and missing roots" do
      root = Pathname.new(@data_root)
      weird = root.join("chat-workspaces", "not-a-chat-id")
      FileUtils.mkdir_p(weird.to_s)

      expect(described_class.sweep_orphans!).to eq(0)

      expect(weird).to exist
    end

    it "is bounded by MAINTENANCE_SWEEP_BATCH_LIMIT so one tick can't sweep unbounded orphans" do
      stub_const("ChatWorkspace::MAINTENANCE_SWEEP_BATCH_LIMIT", 2)
      root = Pathname.new(@data_root)
      3.times { |i| FileUtils.mkdir_p(root.join("chat-workspaces", "9000#{i}").to_s) }

      expect(described_class.sweep_orphans!).to eq(2)
    end
  end

  describe ".du_bytes" do
    it "shells out through Syrus::LowPriorityIo so the treewalk yields foreground I/O priority" do
      dir = Dir.mktmpdir("syrus-chatws-du")
      File.write(File.join(dir, "f.txt"), "x" * 2048)

      allow(ProcessRunner).to receive(:new).and_call_original
      expect(ProcessRunner).to receive(:new).with(hash_including(
        command: Syrus::LowPriorityIo.wrap([ "du", "-sk", dir ]),
        kind: "filesystem"
      )).and_call_original

      expect(described_class.du_bytes(dir)).to be > 0
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  describe ".low_priority_rm_rf!" do
    it "removes the path via a low-I/O-priority rm -rf subprocess" do
      dir = Dir.mktmpdir("syrus-chatws-rm")
      File.write(File.join(dir, "f.txt"), "x")

      allow(ProcessRunner).to receive(:new).and_call_original
      expect(ProcessRunner).to receive(:new).with(hash_including(
        command: Syrus::LowPriorityIo.wrap([ "rm", "-rf", "--", dir ]),
        kind: "filesystem"
      )).and_call_original

      described_class.low_priority_rm_rf!(dir)

      expect(File).not_to exist(dir)
    end

    it "falls back to FileUtils.rm_rf when the subprocess fails" do
      dir = Dir.mktmpdir("syrus-chatws-rm-fallback")
      allow(ProcessRunner).to receive(:new).and_wrap_original do |original, **options|
        original.call(**options).tap do |runner|
          allow(runner).to receive(:capture).and_return(git_capture(stdout: "", exit_status: 1))
        end
      end

      described_class.low_priority_rm_rf!(dir)

      expect(File).not_to exist(dir)
    end

    it "removes a recursively protected read-only checkout" do
      dir = Dir.mktmpdir("syrus-chatws-rm-readonly")
      FileUtils.mkdir_p(File.join(dir, ".git", "objects"))
      File.write(File.join(dir, ".git", "objects", "entry"), "x")
      described_class.protect_path_read_only!(dir)

      described_class.low_priority_rm_rf!(dir)

      expect(File).not_to exist(dir)
    ensure
      FileUtils.chmod_R(0o700, dir) if dir && File.exist?(dir)
      FileUtils.rm_rf(dir) if dir
    end
  end

  describe "ChatSession destroy" do
    it "enqueues the worker-side cleanup job instead of removing the workspace inline" do
      path = described_class.ensure_root!(chat_session)
      agent_home = described_class.agent_home_for(chat_session, "codex")
      FileUtils.mkdir_p(agent_home.to_s)
      id = chat_session.id
      workspace_path = chat_session.reload.workspace_path

      expect { chat_session.destroy! }
        .to have_enqueued_job(ChatSessionCleanupJob).with(id, workspace_path).on_queue("chat")

      # The request-side destroy leaves the filesystem alone (the web pod
      # doesn't mount the workspace PVC); the enqueued job does the removal.
      expect(path).to exist

      ChatSessionCleanupJob.perform_now(id, workspace_path)

      expect(path).not_to exist
      expect(described_class.agent_homes_root_for_id(id)).not_to exist
    end
  end

  describe "coding checkout reclaim + restore lifecycle" do
    def coding_path
      described_class.repo_path_for(chat_session, repository)
    end

    def wip_tag_ref
      "refs/tags/syrus-wip/chat-#{chat_session.id}"
    end

    def remote_has_ref?(ref)
      sh("git ls-remote #{bare_remote_dir} #{ref}").strip.present?
    end

    def remote_ref_sha(ref)
      sh("git ls-remote #{bare_remote_dir} #{ref}").split(/\s+/).first
    end

    it "reclaims disk, backs up default-branch commits to a tag, and leaves the session resumable" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      # A committed local change on the default branch is never pushed back to
      # refs/heads/main; the per-chat backup tag carries it across reclaim.
      main_before = remote_ref_sha("refs/heads/main")
      File.write(coding_path.join("feature.rb"), "puts 1\n")
      sh("git -C #{coding_path} add feature.rb")
      sh("git -C #{coding_path} commit -q -m 'add feature'")
      branch = chat_session.reload.coding_checkout_branch

      freed = described_class.reclaim_coding_checkout!(chat_session)

      expect(freed).to be > 0
      expect(coding_path.join(".git")).not_to exist
      expect(remote_ref_sha("refs/heads/main")).to eq(main_before)
      expect(remote_has_ref?(wip_tag_ref)).to be(true)
      expect(chat_session.reload.coding_checkout_branch).to eq(branch)
    end

    it "backs up uncommitted work to a WIP tag before deleting" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      File.write(coding_path.join("README.md"), "# Widgets\nLOCAL WIP\n")
      File.write(coding_path.join("scratch.txt"), "untracked note\n")

      described_class.reclaim_coding_checkout!(chat_session)

      expect(coding_path.join(".git")).not_to exist
      expect(remote_has_ref?(wip_tag_ref)).to be(true)
    end

    it "does not back up a WIP tag when the working tree is clean" do
      described_class.ensure_coding_checkout!(chat_session, repository)

      described_class.reclaim_coding_checkout!(chat_session)

      expect(remote_has_ref?(wip_tag_ref)).to be(false)
    end

    it "replaces a stale WIP tag with the current snapshot" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      stale_sha = `git -C #{coding_path} rev-parse HEAD`.strip
      sh("git -C #{coding_path} push -q origin #{stale_sha}:#{wip_tag_ref}")
      File.write(coding_path.join("scratch.txt"), "current work\n")

      described_class.reclaim_coding_checkout!(chat_session)

      expect(remote_ref_sha(wip_tag_ref)).not_to eq(stale_sha)
      described_class.ensure_coding_checkout!(chat_session, repository)
      expect(coding_path.join("scratch.txt").read).to eq("current work\n")
    end

    it "deletes a stale WIP tag before reclaiming a clean checkout" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      head = `git -C #{coding_path} rev-parse HEAD`.strip
      sh("git -C #{coding_path} push -q origin #{head}:#{wip_tag_ref}")

      described_class.reclaim_coding_checkout!(chat_session)

      expect(remote_has_ref?(wip_tag_ref)).to be(false)
    end

    it "preserves a clean checkout when the remote WIP tag lookup fails" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      allow_any_instance_of(Repository).to receive(:authenticated_push_url)
        .and_return("file:///nonexistent/repo.git")

      expect {
        described_class.reclaim_coding_checkout!(chat_session)
      }.to raise_error(GitRunner::GitError)

      expect(coding_path.join(".git")).to exist
    end

    it "preserves a clean checkout when deleting a stale WIP tag fails" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      head = `git -C #{coding_path} rev-parse HEAD`.strip
      sh("git -C #{coding_path} push -q origin #{head}:#{wip_tag_ref}")
      git = GitRunner.new
      allow(git).to receive(:run).and_wrap_original do |original, *args, **kwargs|
        if args.first == "push" && args.include?("--delete")
          raise GitRunner::GitError.new(args, 1, "simulated tag deletion failure")
        end

        original.call(*args, **kwargs)
      end

      expect {
        described_class.new(chat_session, git: git).reclaim_coding_checkout!(repository)
      }.to raise_error(GitRunner::GitError)

      expect(coding_path.join(".git")).to exist
      expect(remote_has_ref?(wip_tag_ref)).to be(true)
    end

    it "transparently re-materializes a reclaimed checkout on the next turn" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      File.write(coding_path.join("feature.rb"), "puts 1\n")
      sh("git -C #{coding_path} add feature.rb")
      sh("git -C #{coding_path} commit -q -m 'add feature'")
      described_class.reclaim_coding_checkout!(chat_session)
      expect(coding_path.join(".git")).not_to exist

      described_class.ensure_coding_checkout!(chat_session, repository)

      expect(coding_path.join(".git")).to exist
      expect(`git -C #{coding_path} rev-parse --abbrev-ref HEAD`.strip)
        .to eq("main")
      # Committed work is back from the backup tag.
      expect(coding_path.join("feature.rb")).to exist
      expect(remote_has_ref?(wip_tag_ref)).to be(false)
    end

    it "configures git identity again after restoring a reclaimed checkout" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      described_class.reclaim_coding_checkout!(chat_session)
      expect(coding_path.join(".git")).not_to exist

      described_class.ensure_coding_checkout!(chat_session, repository)

      expect(described_class.git_value(coding_path, "config", "--local", "user.name")).to eq("Ada Lovelace")
      expect(described_class.git_value(coding_path, "config", "--local", "user.email")).to eq(user.email_address)
    end

    it "restores uncommitted work exactly on re-materialize, then drops the tag" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      File.write(coding_path.join("README.md"), "# Widgets\nLOCAL WIP\n")
      File.write(coding_path.join("scratch.txt"), "untracked note\n")
      described_class.reclaim_coding_checkout!(chat_session)

      described_class.ensure_coding_checkout!(chat_session, repository)

      expect(File.read(coding_path.join("README.md"))).to include("LOCAL WIP")
      expect(coding_path.join("scratch.txt")).to exist
      expect(File.read(coding_path.join("scratch.txt"))).to eq("untracked note\n")
      # The backup tag is consumed once restored.
      expect(remote_has_ref?(wip_tag_ref)).to be(false)
      # No leftover cherry-pick sequencer state — the agent's next commit is normal.
      expect(coding_path.join(".git", "CHERRY_PICK_HEAD")).not_to exist
      # The restored changes read as ordinary uncommitted work (unstaged / untracked).
      expect(`git -C #{coding_path} status --porcelain`.strip).to include("README.md")
    end

    it "preserves the checkout (no data loss) when the backup push fails" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      File.write(coding_path.join("feature.rb"), "puts 1\n")
      allow(repository).to receive(:authenticated_push_url).and_return("file:///nonexistent/repo.git")
      allow_any_instance_of(Repository).to receive(:authenticated_push_url).and_return("file:///nonexistent/repo.git")

      expect {
        described_class.reclaim_coding_checkout!(chat_session)
      }.to raise_error(GitRunner::GitError)

      # The on-disk checkout survives so the uncommitted change isn't lost.
      expect(coding_path.join(".git")).to exist
      expect(coding_path.join("feature.rb")).to exist
    end

    it "refuses to push a Job branch unless this chat holds its Coding Mode claim" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      other_branch = "syrus/issue-99-other"
      sh("git -C #{coding_path} checkout -q -b #{other_branch}")
      chat_session.update_columns(coding_checkout_branch: other_branch)
      Factories.job(repository: repository, issue_number: 99, branch_name: other_branch)
      File.write(coding_path.join("other-job.rb"), "puts 99\n")
      sh("git -C #{coding_path} add other-job.rb")
      sh("git -C #{coding_path} commit -q -m 'wrong owner'")

      expect { described_class.reclaim_coding_checkout!(chat_session) }
        .to raise_error(GitRunner::BranchOwnershipError)

      expect(remote_has_ref?("refs/heads/#{other_branch}")).to be(false)
      expect(coding_path.join(".git")).to exist
    end

    it "pushes a Job branch while this chat holds its Coding Mode claim" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      claimed_branch = "syrus/issue-100-claimed"
      sh("git -C #{coding_path} checkout -q -b #{claimed_branch}")
      chat_session.update_columns(coding_checkout_branch: claimed_branch)
      claimed_job = Factories.job(repository: repository, issue_number: 100, branch_name: claimed_branch)
      claimed_job.update_columns(state: "coding", linked_chat_id: chat_session.id)
      File.write(coding_path.join("claimed.rb"), "puts 100\n")
      sh("git -C #{coding_path} add claimed.rb")
      sh("git -C #{coding_path} commit -q -m 'claimed work'")
      expected_sha = sh("git -C #{coding_path} rev-parse HEAD").strip

      described_class.reclaim_coding_checkout!(chat_session)

      expect(remote_ref_sha("refs/heads/#{claimed_branch}")).to eq(expected_sha)
      expect(coding_path.join(".git")).not_to exist
    end

    it "keeps a failed WIP snapshot off the real branch before retrying" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      sh("git -C #{coding_path} checkout -q -b feature")
      sh("git -C #{coding_path} push -q -u origin feature")
      chat_session.update_columns(coding_checkout_branch: "feature")
      branch_sha = `git -C #{coding_path} rev-parse HEAD`.strip
      File.write(coding_path.join("scratch.txt"), "uncommitted work\n")

      git = GitRunner.new
      failed_once = false
      allow(git).to receive(:run).and_wrap_original do |original, *args, **kwargs|
        if !failed_once && args.first == "push" && args.any? { |arg| arg.to_s.include?(wip_tag_ref) }
          failed_once = true
          raise GitRunner::GitError.new(args, 1, "simulated tag push failure")
        end

        original.call(*args, **kwargs)
      end
      workspace = described_class.new(chat_session, git: git)

      expect { workspace.reclaim_coding_checkout!(repository) }.to raise_error(GitRunner::GitError)
      expect(`git -C #{coding_path} rev-parse HEAD`.strip).to eq(branch_sha)
      expect(`git -C #{coding_path} status --porcelain`.strip).to include("scratch.txt")

      workspace.reclaim_coding_checkout!(repository)

      expect(remote_ref_sha("refs/heads/feature")).to eq(branch_sha)
      expect(remote_has_ref?(wip_tag_ref)).to be(true)
    end

    it "reclaim_idle_coding_checkouts! only reclaims sessions idle past the window" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      chat_session.update_columns(last_message_at: 3.days.ago)

      fresh = ChatSession.create!(user: user)
      fresh.update!(repository: repository)
      described_class.ensure_coding_checkout!(fresh, repository)
      fresh.update_columns(last_message_at: 1.hour.ago)
      fresh_path = described_class.repo_path_for(fresh, repository)

      described_class.reclaim_idle_coding_checkouts!(older_than: 48.hours)

      expect(coding_path.join(".git")).not_to exist   # idle → reclaimed
      expect(fresh_path.join(".git")).to exist          # recent → kept
    end

    it "reclaim_coding_over_budget! LRU-evicts the least-recently-active first" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      chat_session.update_columns(last_message_at: 10.days.ago)

      newer = ChatSession.create!(user: user)
      newer.update!(repository: repository)
      described_class.ensure_coding_checkout!(newer, repository)
      newer.update_columns(last_message_at: 1.hour.ago)
      newer_path = described_class.repo_path_for(newer, repository)

      # Budget below the combined size but above one checkout → evict exactly one.
      allow(described_class).to receive(:du_bytes).and_return(10_000_000)
      described_class.reclaim_coding_over_budget!(budget_bytes: 15_000_000)

      expect(coding_path.join(".git")).not_to exist   # oldest evicted
      expect(newer_path.join(".git")).to exist          # newest kept
    end

    it "reclaim_idle_coding_checkouts! paces successful reclaims and stops at the batch limit" do
      stub_const("ChatWorkspace::MAINTENANCE_SWEEP_BATCH_LIMIT", 2)

      sessions = Array.new(3) do
        session = ChatSession.create!(user: user)
        session.update!(repository: repository)
        described_class.ensure_coding_checkout!(session, repository)
        session.update_columns(last_message_at: 3.days.ago)
        session
      end

      paths = sessions.map { |session| described_class.repo_path_for(session, repository).join(".git") }
      reclaimed_at_pause = []
      allow(described_class).to receive(:sleep) do |duration|
        reclaimed_at_pause << paths.count { |path| !path.exist? } if duration == described_class::MAINTENANCE_SWEEP_PACE
      end

      described_class.reclaim_idle_coding_checkouts!(older_than: 48.hours)

      limit = described_class::MAINTENANCE_SWEEP_BATCH_LIMIT
      expect(paths.count(&:exist?)).to eq(sessions.size - limit)
      expect(reclaimed_at_pause).to eq((1..limit).to_a)
    end

    it "reclaim_coding_over_budget! paces the du_bytes sizing pass across every retained checkout" do
      sessions = Array.new(2) do
        session = ChatSession.create!(user: user)
        session.update!(repository: repository)
        described_class.ensure_coding_checkout!(session, repository)
        session
      end

      # Budget comfortably above the combined (fake) size: nothing is evicted,
      # but every retained checkout still had to be sized first — that sizing
      # pass is what must be paced.
      sized = []
      paused_after = []
      allow(described_class).to receive(:du_bytes) do |path|
        sized << path
        1
      end
      allow(described_class).to receive(:sleep) do |duration|
        paused_after << sized.last if duration == described_class::MAINTENANCE_SWEEP_PACE
      end

      expect(described_class.reclaim_coding_over_budget!(budget_bytes: 1_000_000_000)).to eq(0)
      expect(sized).to match_array(sessions.map { |session| described_class.repo_path_for(session, repository) })
      expect(paused_after).to eq(sized)
    end

    it "does not pace or spend I/O on checkouts recorded for a different worker node" do
      # A cluster-wide sweep sees every ChatSession with a coding checkout,
      # including ones whose on-disk clone lives on a different node's local
      # disk. Those are cheap DB-only skips (repository is attached, but this
      # node's filesystem has no `.git` dir to `du` or `rm` at the recorded
      # workspace_path) and must not count against the batch limit or incur
      # pacing — otherwise a large fleet of other-node sessions would starve
      # this node's own idle-reclaim progress for no I/O benefit.
      other_node_sessions = Array.new(50) do
        session = ChatSession.create!(user: user, coding_checkout_branch: "main")
        session.update!(repository: repository)
        session.update_columns(
          workspace_path: "/nonexistent/#{session.id}",
          last_message_at: 3.days.ago
        )
        session
      end

      other_node_sessions.each do |session|
        checkout_path = described_class.repo_path_for(session, repository)
        expect(checkout_path.join(".git")).not_to exist
      end

      expect(described_class).not_to receive(:sleep)

      freed = described_class.reclaim_idle_coding_checkouts!(older_than: 48.hours)

      expect(freed).to eq(0)
      other_node_sessions.each { |s| expect(s.reload.coding_checkout_branch).to eq("main") }
    end

    it "clears coding_relay_address and coding_relay_token on reclaim" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      chat_session.update_columns(
        coding_relay_address: "127.0.0.1:9283",
        coding_relay_token: "tok"
      )

      described_class.reclaim_coding_checkout!(chat_session)

      chat_session.reload
      expect(chat_session.coding_relay_address).to be_nil
      expect(chat_session.coding_relay_token).to be_nil
    end

    it "prune_idle! never touches a coding checkout (no blind deletion)" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      chat_session.update_columns(last_message_at: 30.days.ago)

      described_class.prune_idle!(older_than: 7.days)

      expect(coding_path.join(".git")).to exist
      expect(chat_session.reload.coding_checkout_branch).to be_present
    end

    it "resets a captured handoff checkout to a clean prepared default-branch baseline" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      File.write(coding_path.join("feature.rb"), "puts 1\n")
      sh("git -C #{coding_path} add feature.rb")
      sh("git -C #{coding_path} commit -q -m 'handoff feature'")
      FileUtils.mkdir_p(coding_path.join("node_modules"))
      File.write(coding_path.join("node_modules", "stale.txt"), "old dependency\n")
      File.write(coding_path.join("scratch.txt"), "old scratch\n")
      chat_session.update_columns(
        coding_checkout_uncommitted: true,
        coding_checkout_prepare_status: "failed",
        coding_checkout_prepare_failure: "old failure"
      )
      add_remote_commit("fresh baseline")
      remote_main = remote_ref_sha("refs/heads/main")

      ActiveJob::Base.queue_adapter.enqueued_jobs.clear
      expect {
        described_class.reset_after_coding_handoff!(chat_session, repository)
      }.to have_enqueued_job(ChatWorkspacePrepareJob).with(chat_session.id, repository.id).on_queue("chat")

      expect(`git -C #{coding_path} rev-parse --abbrev-ref HEAD`.strip).to eq("main")
      expect(`git -C #{coding_path} rev-parse HEAD`.strip).to eq(remote_main)
      expect(coding_path.join("README.md").read).to include("fresh baseline")
      expect(coding_path.join("feature.rb")).not_to exist
      expect(coding_path.join("scratch.txt")).not_to exist
      expect(coding_path.join("node_modules", "stale.txt")).not_to exist

      chat_session.reload
      expect(chat_session.coding_checkout_branch).to eq("main")
      expect(chat_session.coding_checkout_uncommitted).to eq(false)
      expect(chat_session.coding_checkout_prepare_status).to eq("queued")
      expect(chat_session.coding_checkout_prepare_failure).to be_nil
      expect(chat_session.artifact("coding_handoff_stack")).to include(
        "repository_id" => repository.id,
        "lineage" => "fresh_main",
        "default_branch" => "main"
      )
    end

    it "configures git identity on the reset default-branch checkout" do
      described_class.ensure_coding_checkout!(chat_session, repository)

      described_class.reset_after_coding_handoff!(chat_session, repository)

      expect(described_class.git_value(coding_path, "config", "--local", "user.name")).to eq("Ada Lovelace")
      expect(described_class.git_value(coding_path, "config", "--local", "user.email")).to eq(user.email_address)
    end

    it "reports dirty and committed-ahead status for a coding checkout" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      File.write(coding_path.join("feature.rb"), "puts 1\n")
      sh("git -C #{coding_path} add feature.rb")
      sh("git -C #{coding_path} commit -q -m 'local feature'")
      File.write(coding_path.join("scratch.txt"), "uncommitted\n")

      status = described_class.coding_reset_status(chat_session, repository)

      expect(status).to include(
        path: coding_path.to_s,
        exists: true,
        configured_branch: "main",
        current_branch: "main",
        default_branch: "main",
        dirty: true,
        committed_ahead_count: 1,
        linked_coding_job: nil,
        active_checkout_job: nil,
        valid_next_handoff_lanes: [ "submit_coding_changes" ],
        destructive_reset_required: true
      )
      expect(status[:head_sha]).to be_present
      expect(status[:default_branch_sha]).to be_present
    end

    it "refuses to reset dirty or committed-ahead work without confirmation" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      File.write(coding_path.join("feature.rb"), "puts 1\n")
      sh("git -C #{coding_path} add feature.rb")
      sh("git -C #{coding_path} commit -q -m 'local feature'")

      expect {
        described_class.reset_coding_workspace!(chat_session, repository)
      }.to raise_error(ChatWorkspace::ResetRefused) do |error|
        expect(error.status).to include(destructive_reset_required: true)
      end

      expect(coding_path.join("feature.rb")).to exist
      expect(`git -C #{coding_path} rev-list --count origin/main..HEAD`.strip).to eq("1")
    end

    it "resets confirmed abandoned work to a clean default-branch checkout and queues prep" do
      described_class.ensure_coding_checkout!(chat_session, repository)
      File.write(coding_path.join("feature.rb"), "puts 1\n")
      sh("git -C #{coding_path} add feature.rb")
      sh("git -C #{coding_path} commit -q -m 'local feature'")
      File.write(coding_path.join("scratch.txt"), "uncommitted\n")
      chat_session.update_columns(coding_checkout_uncommitted: true)
      add_remote_commit("fresh after abandoned work")
      remote_main = remote_ref_sha("refs/heads/main")

      ActiveJob::Base.queue_adapter.enqueued_jobs.clear
      result = nil
      expect {
        result = described_class.reset_coding_workspace!(chat_session, repository, confirm_discard: true)
      }.to have_enqueued_job(ChatWorkspacePrepareJob).with(chat_session.id, repository.id).on_queue("chat")

      expect(result[:before]).to include(destructive_reset_required: true, committed_ahead_count: 1)
      expect(result[:after]).to include(dirty: false, committed_ahead_count: 0, destructive_reset_required: false)
      expect(`git -C #{coding_path} rev-parse HEAD`.strip).to eq(remote_main)
      expect(`git -C #{coding_path} status --porcelain`.strip).to eq("")
      expect(coding_path.join("feature.rb")).not_to exist
      expect(coding_path.join("scratch.txt")).not_to exist
      expect(chat_session.reload.coding_checkout_branch).to eq("main")
      expect(chat_session.coding_checkout_uncommitted).to eq(false)
      expect(chat_session.coding_checkout_prepare_status).to eq("queued")
      expect(chat_session.artifact("coding_handoff_stack")).to include(
        "repository_id" => repository.id,
        "lineage" => "fresh_main",
        "default_branch" => "main"
      )
    end
  end

  def seed_remote(bare_path)
    Dir.mktmpdir("syrus-chatws-seed") do |seed|
      sh("git init -q -b main #{seed}")
      File.write(Pathname.new(seed).join("README.md"), "# Widgets\n")
      sh("git -C #{seed} add README.md")
      sh("git -C #{seed} commit -q -m 'initial' --author='Seed <s@e>'")
      FileUtils.mkdir_p(bare_path.dirname)
      sh("git clone -q --bare #{seed} #{bare_path}")
    end
  end

  def add_remote_commit(text)
    Dir.mktmpdir("syrus-chatws-update") do |seed|
      sh("git clone -q #{bare_remote_dir} #{seed}")
      File.open(Pathname.new(seed).join("README.md"), "a") { |f| f.puts text }
      sh("git -C #{seed} add README.md")
      sh("git -C #{seed} commit -q -m 'update' --author='Seed <s@e>'")
      sh("git -C #{seed} push -q origin main")
    end
  end

  def sh(cmd)
    out, err, status = Open3.capture3(
      { "GIT_AUTHOR_NAME" => "Seed", "GIT_AUTHOR_EMAIL" => "s@e",
        "GIT_COMMITTER_NAME" => "Seed", "GIT_COMMITTER_EMAIL" => "s@e" },
      cmd
    )
    raise "shell failed: #{cmd}\n#{out}\n#{err}" unless status.success?
    out
  end

  class ChatWorkspaceRecordingGitRunner
    attr_reader :commands

    def initialize
      @commands = []
    end

    def run(*args, **kwargs)
      @commands << { args: args, kwargs: kwargs }
      ""
    end
  end
end
