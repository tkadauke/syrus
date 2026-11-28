require "rails_helper"
require "tmpdir"
require "fileutils"
require "open3"

RSpec.describe AutoRebase, :ci_only do
  # Build a real bare repo on the local filesystem to play the role of
  # github.com — push lands here, exercising the full clone/rebase/push
  # plumbing without leaving the box.
  let(:bare_remote_dir) { Pathname.new(Dir.mktmpdir("syrus-bare")) }
  let(:syrus_data_root) { Pathname.new(Dir.mktmpdir("syrus-data")) }
  let(:user) { Factories.user(github_token: "ghp_test_token") }
  let(:repository) do
    Factories.repository(
      user: user, owner: "acme", name: "widgets",
      default_branch: "main", trigger_label: "syrus", polling_enabled: true
    )
  end
  let(:job) do
    Factories.job(repository: repository, issue_number: 42).tap do |j|
      j.update!(branch_name: "syrus/issue-42-#{j.id}")
    end
  end

  before(:context) do
    @seed_bare_remote_dir = Pathname.new(Dir.mktmpdir("syrus-rebase-bare-seed"))
    seed_remote(@seed_bare_remote_dir)
  end

  after(:context) do
    FileUtils.rm_rf(@seed_bare_remote_dir) if @seed_bare_remote_dir
  end

  before do
    FileUtils.rm_rf(bare_remote_dir)
    FileUtils.cp_r(@seed_bare_remote_dir.to_s, bare_remote_dir.to_s)
    allow_any_instance_of(Repository).to receive(:remote_url).and_return("file://#{bare_remote_dir}")
    allow_any_instance_of(Repository).to receive(:authenticated_push_url).and_return("file://#{bare_remote_dir}")
    ENV["SYRUS_DATA_ROOT"] = syrus_data_root.to_s
  end

  after do
    ENV.delete("SYRUS_DATA_ROOT")
    FileUtils.rm_rf(bare_remote_dir)
    FileUtils.rm_rf(syrus_data_root)
  end

  it "pushes a deterministic rebase with an explicit force-with-lease when there are no conflicts" do
    # Make a feature branch with one commit, then advance main with a
    # disjoint commit so the feature branch is "behind".
    feature = "syrus/issue-42-#{job.id}"
    push_branch_with_file(feature, "feature.rb", "FEATURE\n", "feature commit")
    push_main_advance("README.md", "README\n", "main moves forward")

    git = RecordingGitRunner.new

    result = described_class.new(job, git: git).call
    expect(result).to be_succeeded
    expect(result.reason).to eq("rebased")
    expect(result.changed?).to be true
    expect(result.pre_sha).to be_present
    expect(result.post_sha).to be_present
    expect(result.base_sha).to be_present

    # Branch on origin should now contain BOTH the README and feature.rb
    files = `git --git-dir=#{bare_remote_dir} ls-tree --name-only #{feature}`.split("\n")
    expect(files).to include("feature.rb").and include("README.md")

    push_args = git.commands.find { |args| args.first == "push" }
    expect(push_args).to include("--force-with-lease=refs/heads/#{feature}:#{result.pre_sha}")
    expect(push_args).not_to include("--force")
  end

  it "refreshes a queued stack through lease-protected pushes and landing redispatch" do
    root = Factories.job_record(
      user: user, repository: repository, issue_number: 51, pr_number: 51,
      branch_name: "syrus/stack-root", state: "approved"
    )
    child = Factories.job_record(
      user: user, repository: repository, issue_number: 52, pr_number: 52,
      branch_name: "syrus/stack-child", parent_job: root, state: "approved"
    )
    push_branch_with_file(root.branch_name, "root.rb", "ROOT\n", "root commit")
    push_child_branch_with_file(root.branch_name, child.branch_name, "child.rb", "CHILD\n", "child commit")

    queued_workflow = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: root)
    queued_step = queued_workflow.steps.find_by!(kind: "stack_auto_rebase")
    queued_run = Run.create!(job: root, step: queued_step, trigger_kind: "stack_rebase")

    grandchild = Factories.job_record(
      user: user, repository: repository, issue_number: 53, pr_number: 53,
      branch_name: "syrus/stack-grandchild", parent_job: child, state: "approved"
    )
    push_child_branch_with_file(
      child.branch_name, grandchild.branch_name, "grandchild.rb", "GRANDCHILD\n", "grandchild commit"
    )
    push_main_advance("destination.rb", "DESTINATION\n", "destination advances")

    runners = {}
    allow(described_class).to receive(:new).and_wrap_original do |constructor, stack_job, **options|
      runner = RecordingGitRunner.new
      runners[stack_job.id] = runner
      constructor.call(stack_job, git: runner, **options)
    end

    Steps::StackAutoRebase.new(queued_run).call

    entries = queued_workflow.reload.artifact(StackRebasePlan::STACK_ARTIFACT)
    results = queued_workflow.artifact(StackRebasePlan::RESULTS_ARTIFACT)
    expect(entries.map { |entry| entry["job_id"] }).to eq([ root.id, child.id, grandchild.id ])
    expect(results.map { |entry| entry["job_id"] }).to eq([ root.id, child.id, grandchild.id ])
    expect(results.map { |entry| entry.dig("result", "succeeded") }).to all(be(true))
    results.each do |entry|
      result = entry.fetch("result")
      branch = entry.fetch("branch_name")
      push_args = runners.fetch(entry.fetch("job_id")).commands.find { |args| args.first == "push" }
      expect(push_args).to include("--force-with-lease=refs/heads/#{branch}:#{result.fetch('pre_sha')}")
      expect(remote_sha(branch)).to eq(result.fetch("post_sha"))
    end
    expect(queued_workflow.artifact("stack_rebase_plan_reconciliation")).to include(
      "status" => "refreshed",
      "live_job_ids" => [ root.id, child.id, grandchild.id ]
    )

    allow(LandingQueueProcessor).to receive(:try_land!)
    queued_workflow.update!(state: "running")
    queued_workflow.succeed!
    queued_workflow.save!

    expect(LandingQueueProcessor).to have_received(:try_land!).with(root)
    expect(LandingQueueProcessor).to have_received(:try_land!).with(child)
    expect(LandingQueueProcessor).to have_received(:try_land!).with(grandchild)
  end

  it "fails safely when the remote branch moves before the lease-protected push" do
    feature = "syrus/issue-42-#{job.id}"
    push_branch_with_file(feature, "feature.rb", "FEATURE\n", "feature commit")
    push_main_advance("README.md", "README\n", "main moves forward")
    pre_branch_sha = `git --git-dir=#{bare_remote_dir} rev-parse #{feature}`.strip

    git = RecordingGitRunner.new(before_push: -> { append_to_branch(feature, "human.rb", "HUMAN\n", "human push") })

    result = described_class.new(job, git: git).call

    expect(result).not_to be_succeeded
    expect(result.reason).to eq("lease_rejected")
    expect(result.note).to include("remote branch moved")
    expect(`git --git-dir=#{bare_remote_dir} rev-parse #{feature}^`.strip).to eq(pre_branch_sha)
    expect(`git --git-dir=#{bare_remote_dir} ls-tree --name-only #{feature}`.split("\n")).to include("human.rb")
  end

  it "reports a hook-declined push as an error instead of a lease rejection" do
    feature = "syrus/issue-42-#{job.id}"
    push_branch_with_file(feature, "feature.rb", "FEATURE\n", "feature commit")
    push_main_advance("README.md", "README\n", "main moves forward")

    git = RecordingGitRunner.new(push_error: GitRunner::GitError.new(
      [ "push" ], 1,
      "! [remote rejected] HEAD -> #{feature} (pre-receive hook declined)"
    ))

    result = described_class.new(job, git: git).call

    expect(result).not_to be_succeeded
    expect(result.reason).to eq("error")
    expect(result.note).to include("pre-receive hook declined")
  end

  it "keeps overlapping calls for the same Job in independently cleaned clone directories" do
    job
    allow(SecureRandom).to receive(:hex).with(4).and_return("first", "second")
    first = described_class.new(job)
    second = described_class.new(job)
    first_path = first.send(:clone_path)
    second_path = second.send(:clone_path)
    first.send(:acquire_clone_lease)
    second.send(:acquire_clone_lease)
    FileUtils.mkdir_p([ first_path, second_path ])
    File.write(first_path.join("in-progress"), "first")
    File.write(second_path.join("in-progress"), "second")

    first.send(:cleanup_clone)

    expect(first_path).not_to exist
    expect(second_path.join("in-progress")).to exist
    expect(first_path.basename.to_s).to eq("#{job.id}-first")
    expect(second_path.basename.to_s).to eq("#{job.id}-second")
  ensure
    second&.send(:cleanup_clone)
  end

  it "reclaims an abandoned clone without removing a concurrent live clone" do
    job
    allow(SecureRandom).to receive(:hex).with(4).and_return("abandoned", "live", "next")
    abandoned = described_class.new(job)
    live = described_class.new(job)
    newcomer = described_class.new(job)
    abandoned_path = abandoned.send(:clone_path)
    live_path = live.send(:clone_path)
    abandoned.send(:acquire_clone_lease)
    live.send(:acquire_clone_lease)
    FileUtils.mkdir_p([ abandoned_path, live_path ])
    File.write(abandoned_path.join("clone-data"), "abandoned")
    File.write(live_path.join("clone-data"), "in use")

    abandoned_lease = abandoned.instance_variable_get(:@clone_lease)
    abandoned_lease.flock(File::LOCK_UN)
    abandoned_lease.close
    abandoned.instance_variable_set(:@clone_lease, nil)

    newcomer.send(:acquire_clone_lease)
    newcomer.send(:reclaim_abandoned_clones)

    expect(abandoned_path).not_to exist
    expect(live_path.join("clone-data")).to exist
  ensure
    live&.send(:cleanup_clone)
    newcomer&.send(:cleanup_clone)
  end

  it "is a no-op when the branch is already up-to-date with base" do
    feature = "syrus/issue-42-#{job.id}"
    push_branch_with_file(feature, "feature.rb", "FEATURE\n", "feature")

    result = described_class.new(job).call
    expect(result).to be_succeeded
    expect(result.note).to match(/no-op/)
    expect(result.no_op?).to be true
  end

  it "rebases onto the parent branch when the Job is stacked" do
    parent = Factories.job(repository: repository, issue_number: 41)
    parent_branch = "syrus/issue-41-#{parent.id}"
    feature = "syrus/issue-42-#{job.id}"
    push_branch_with_file(parent_branch, "parent.rb", "PARENT\n", "parent")
    parent_sha = `git --git-dir=#{bare_remote_dir} rev-parse #{parent_branch}`.strip
    parent.update!(branch_name: parent_branch, pr_number: 41)
    parent.runs.create!(trigger_kind: "initial", agent_provider: parent.agent_provider, head_sha: parent_sha)
    JobDependency.create!(job: job, depends_on_job: parent, source: "manual", created_by_user: user)
    push_branch_with_file(feature, "feature.rb", "FEATURE\n", "feature")

    result = described_class.new(job).call

    expect(result).to be_succeeded
    files = `git --git-dir=#{bare_remote_dir} ls-tree --name-only #{feature}`.split("\n")
    expect(files).to include("feature.rb").and include("parent.rb")
  end

  it "rebases onto an explicit live PR base branch even when Job metadata falls back to default" do
    parent_branch = "syrus/issue-41-live-base"
    feature = "syrus/issue-42-#{job.id}"
    push_branch_with_file(parent_branch, "parent.rb", "PARENT\n", "parent")
    push_branch_with_file(feature, "feature.rb", "FEATURE\n", "feature")

    result = described_class.new(job, base_branch: parent_branch).call

    expect(result).to be_succeeded
    files = `git --git-dir=#{bare_remote_dir} ls-tree --name-only #{feature}`.split("\n")
    expect(files).to include("feature.rb").and include("parent.rb")
  end

  it "replays only child-owned commits when the former parent advanced after the child branched" do
    parent_branch = "syrus/issue-41-former-parent"
    feature = "syrus/issue-42-#{job.id}"
    push_branch_with_file(parent_branch, "parent.rb", "PARENT\n", "parent")
    parent_sha = remote_sha(parent_branch)
    push_child_branch_with_file(parent_branch, feature, "child.rb", "CHILD\n", "child")
    append_to_branch(parent_branch, "later-parent.rb", "LATER PARENT\n", "parent advances")
    push_main_advance("destination.rb", "DESTINATION\n", "destination advances")

    result = described_class.new(job, base_branch: "main", old_base_sha: parent_sha).call

    expect(result).to be_succeeded
    files = `git --git-dir=#{bare_remote_dir} ls-tree --name-only #{feature}`.split("\n")
    expect(files).to include("child.rb", "destination.rb")
    expect(files).not_to include("parent.rb", "later-parent.rb")
  end

  it "refuses to replay when the branch moved after operator confirmation" do
    feature = "syrus/issue-42-#{job.id}"
    push_branch_with_file(feature, "feature.rb", "FEATURE\n", "feature")

    result = described_class.new(job, expected_head_sha: "f" * 40).call

    expect(result).not_to be_succeeded
    expect(result.reason).to eq("error")
    expect(result.note).to include("Branch head changed after confirmation")
  end

  it "returns conflict and does not push when a real body conflict remains" do
    feature = "syrus/issue-42-#{job.id}"
    push_branch_with_file(feature, "shared.rb", "FROM_FEATURE\n", "feature edit")
    push_main_advance("shared.rb", "FROM_MAIN\n", "main edit")

    pre_branch_sha = `git --git-dir=#{bare_remote_dir} rev-parse #{feature}`.strip

    result = described_class.new(job).call
    expect(result).not_to be_succeeded
    expect(result.reason).to eq("conflict")
    expect(result.pre_sha).to eq(pre_branch_sha)

    # Branch on origin must be unchanged — we did NOT force-push a
    # half-rebased branch.
    expect(`git --git-dir=#{bare_remote_dir} rev-parse #{feature}`.strip).to eq(pre_branch_sha)
  end

  it "registers merge drivers declared in the target repo's .gitattributes and succeeds" do
    feature = "syrus/issue-42-#{job.id}"

    # Seed the feature branch with a .gitattributes referencing a custom
    # merge driver and an executable bin/merge-pet driver script.
    Dir.mktmpdir("syrus-driver-seed") do |seed|
      sh("git init -q -b main #{seed}")
      File.write(File.join(seed, ".gitattributes"), "config/secrets.yml merge=pet\n")
      FileUtils.mkdir_p(File.join(seed, "bin"))
      script = File.join(seed, "bin", "merge-pet")
      File.write(script, "#!/usr/bin/env bash\nexec git merge-file \"$2\" \"$1\" \"$3\"\n")
      File.chmod(0o755, script)
      sh("git -C #{seed} add .gitattributes bin/merge-pet")
      sh("git -C #{seed} -c user.email=t@e -c user.name=t commit -q -m 'driver setup'")
      sh("git -C #{seed} push -q #{bare_remote_dir} HEAD:refs/heads/#{feature}")
    end

    # AutoRebase clones the branch itself; verify it can complete without
    # raising an error when merge drivers are present.
    result = described_class.new(job).call
    expect(result).to be_succeeded
  end

  describe "early exits" do
    it "no_branch when the Job has no branch_name" do
      job.update_columns(branch_name: nil)
      expect(described_class.new(job).call.reason).to eq("no_branch")
    end
  end

  it "uses force-with-lease when pushing a rebased branch" do
    git = instance_double(GitRunner)
    client = instance_double(GithubClient, access_token: "ghp_test_token")
    repository_for_job = job.repository

    allow(GithubClient).to receive(:for).with(repository: repository_for_job, user: user).and_return(client)
    allow(repository_for_job).to receive(:authenticated_push_url).with("ghp_test_token").and_return("https://push.example/repo.git")

    expect(git).to receive(:run).with(
      "push", "--force-with-lease=refs/heads/#{job.branch_name}:old-sha", "https://push.example/repo.git",
      "HEAD:refs/heads/#{job.branch_name}",
      chdir: kind_of(String), env: { "GIT_TERMINAL_PROMPT" => "0" }
    )

    described_class.new(job, git: git).send(:force_push, expected_sha: "old-sha")
  end

  # ---- helpers --------------------------------------------------------

  def seed_remote(bare_path)
    Dir.mktmpdir("seed") do |seed|
      sh("git init -q -b main #{seed}")
      sh("git -C #{seed} commit --allow-empty -q -m 'initial'")
      FileUtils.mkdir_p(bare_path.dirname)
      sh("git clone -q --bare #{seed} #{bare_path}")
    end
  end

  # the already-landed closed-PR regression: a merge train landed the branch's commit, member reconciliation
  # failed to close the Job, and hours later a rebase replayed the branch onto
  # a main that already contained the change. Every commit dropped, HEAD ended
  # up at main's tip, and the force-push emptied the PR -- 0 commits, 0 files --
  # destroying the only record of what the Job did.
  describe "when the rebase leaves nothing ahead of the base" do
    it "reports already_landed and refuses to push the emptied branch" do
      feature = "syrus/issue-42-#{job.id}"
      push_branch_with_file(feature, "feature.rb", "FEATURE\n", "feature commit")
      # The same change lands on main independently, the way a merge train
      # lands a rebased copy of a member's commit.
      push_main_advance("feature.rb", "FEATURE\n", "feature commit (via train)")
      before_sha = remote_sha(feature)

      result = described_class.new(job, base_branch: "main").call

      expect(result).to be_succeeded
      expect(result.reason).to eq(described_class::ALREADY_LANDED_REASON)
      expect(result.changed).to be(false)
      # The branch is untouched, so the PR still shows what the Job did.
      expect(remote_sha(feature)).to eq(before_sha)
    end
  end

  def remote_sha(branch)
    sh("git --git-dir=#{bare_remote_dir} rev-parse #{branch}").strip
  end

  def push_branch_with_file(branch, file, content, message)
    Dir.mktmpdir("push") do |w|
      sh("git clone -q file://#{bare_remote_dir} #{w}")
      sh("git -C #{w} checkout -q -b #{branch}")
      File.write(File.join(w, file), content)
      sh("git -C #{w} add .")
      sh("git -C #{w} -c user.email=t@e -c user.name=t commit -q -m '#{message}'")
      sh("git -C #{w} push -q origin #{branch}")
    end
  end

  def push_main_advance(file, content, message)
    Dir.mktmpdir("push-main") do |w|
      sh("git clone -q file://#{bare_remote_dir} #{w}")
      File.write(File.join(w, file), content)
      sh("git -C #{w} add .")
      sh("git -C #{w} -c user.email=t@e -c user.name=t commit -q -m '#{message}'")
      sh("git -C #{w} push -q origin main")
    end
  end

  def push_child_branch_with_file(parent_branch, branch, file, content, message)
    Dir.mktmpdir("push-child") do |w|
      sh("git clone -q file://#{bare_remote_dir} #{w}")
      sh("git -C #{w} checkout -q -b #{branch} origin/#{parent_branch}")
      File.write(File.join(w, file), content)
      sh("git -C #{w} add .")
      sh("git -C #{w} -c user.email=t@e -c user.name=t commit -q -m '#{message}'")
      sh("git -C #{w} push -q origin #{branch}")
    end
  end

  def append_to_branch(branch, file, content, message)
    Dir.mktmpdir("push-branch") do |w|
      sh("git clone -q file://#{bare_remote_dir} #{w}")
      sh("git -C #{w} checkout -q #{branch}")
      File.write(File.join(w, file), content)
      sh("git -C #{w} add .")
      sh("git -C #{w} -c user.email=t@e -c user.name=t commit -q -m '#{message}'")
      sh("git -C #{w} push -q origin #{branch}")
    end
  end

  def sh(cmd)
    out, err, status = Open3.capture3({ "GIT_AUTHOR_NAME" => "T", "GIT_AUTHOR_EMAIL" => "t@e",
                                        "GIT_COMMITTER_NAME" => "T", "GIT_COMMITTER_EMAIL" => "t@e" }, cmd)
    raise "shell failed: #{cmd}\n#{out}\n#{err}" unless status.success?
    out
  end

  class RecordingGitRunner
    attr_reader :commands

    def initialize(before_push: nil, push_error: nil)
      @delegate = GitRunner.new
      @before_push = before_push
      @push_error = push_error
      @commands = []
      @before_push_called = false
    end

    def run(*args, **kwargs)
      @commands << args
      if args.first == "push" && !@before_push_called
        @before_push_called = true
        @before_push&.call
        raise @push_error if @push_error
      end
      @delegate.run(*args, **kwargs)
    end

    # Mirror GitRunner#configure_author via the recording run so the config
    # commands are captured (and executed) just like before it was extracted.
    def configure_author(identity, chdir:)
      run("config", "--local", "user.name", identity.git_name, chdir: chdir)
      run("config", "--local", "user.email", identity.git_email, chdir: chdir)
    end
  end
end
