require "rails_helper"
require "tmpdir"

RSpec.describe WorkflowWorkspace, :ci_only do
  let(:bare_remote_dir) { Pathname.new(Dir.mktmpdir("syrus-wfws-bare")) }
  let(:user) { Factories.user(name: "Ada Lovelace", github_handle: "ada", email_address: "ada@example.com", github_token: "ghp_test_token") }
  let(:repository) do
    Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main")
  end
  let(:job) { Factories.job(repository: repository, issue_number: 7) }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "initial") }

  before(:context) do
    @seed_bare_remote_dir = Pathname.new(Dir.mktmpdir("syrus-wfws-bare-seed"))
    seed_remote(@seed_bare_remote_dir)
  end

  after(:context) do
    FileUtils.rm_rf(@seed_bare_remote_dir) if @seed_bare_remote_dir
  end

  before do
    FileUtils.rm_rf(bare_remote_dir)
    cloned = system(
      "git", "clone", "--local", "--bare",
      @seed_bare_remote_dir.to_s, bare_remote_dir.to_s,
      out: File::NULL, err: File::NULL
    )
    raise "failed to clone seed bare remote" unless cloned
    allow_any_instance_of(Repository).to receive(:remote_url).and_return("file://#{bare_remote_dir}")
    allow_any_instance_of(Repository).to receive(:authenticated_push_url).and_return("file://#{bare_remote_dir}")
    @data_root = Dir.mktmpdir("syrus-wfws-data")
    @previous_data_root = ENV["SYRUS_DATA_ROOT"]
    ENV["SYRUS_DATA_ROOT"] = @data_root
  end

  after do
    ENV["SYRUS_DATA_ROOT"] = @previous_data_root
    FileUtils.rm_rf(bare_remote_dir)
    FileUtils.rm_rf(@data_root) if @data_root
  end

  describe "a pending source retry" do
    let(:ws) { described_class.new(workflow) }
    let(:ref) { "refs/heads/recovery" }
    let(:sha) { GitRunner.new.run("rev-parse", ref, chdir: bare_remote_dir.to_s).strip }

    before do
      seed_remote_branch("recovery", "recovered")
      FileUtils.mkdir_p(ws.path)
      ws.path.join("local.txt").write("unpublished")
    end

    it "sets aside a corrupt checkout and consumes the pin only after verified setup" do
      workflow.set_artifact!("pending_source_retry", { "ref" => ref, "sha" => sha })
      ws.setup
      expect(ws.path.join("integration.txt").read).to eq("recovered")
      expect(ws.path.join("local.txt")).not_to exist
      expect(described_class.scratch_path_for(workflow).glob("replaced-workspaces/*/local.txt").sole.read).to eq("unpublished")
      expect(workflow.reload.artifact("pending_source_retry")).to be_nil
      ws.setup
      expect(ws.path.join("integration.txt").read).to eq("recovered")
    end

    it "keeps the checkout intact while a live process holds its shared lock" do
      workflow.set_artifact!("pending_source_retry", { "ref" => ref, "sha" => sha })
      lock = described_class.lock_path_for(workflow)
      FileUtils.mkdir_p(lock.dirname)
      File.open(lock, "w") do |file|
        file.flock(File::LOCK_SH)
        expect { ws.setup }.to raise_error(described_class::PreparationLockUnavailable)
      end
      expect(ws.path.join("local.txt").read).to eq("unpublished")
      expect(workflow.reload.artifact("pending_source_retry")).to be_present
    end

    it "refuses a PR branch that moves after the operator confirmed a divergence retry" do
      job = Factories.job_record(user:, repository:, state: "failed", issue_number: 8, branch_name: "recovery", pr_number: 31)
      source = { "branch" => job.branch_name, "remote_sha" => sha }
      result = ManualAgenticRun::Enqueuer.call(user:, job:, base: "current_pr_branch", reviewed_source: source,
        reason: "Resolve divergence", instructions: "Repair the reviewed commit")
      git = GitRunner.new
      git.run("update-ref", ref, "refs/heads/main", chdir: bare_remote_dir.to_s)
      checkout = described_class.new(result.workflow)
      expect { checkout.setup }.to raise_error(described_class::RetrySourceUnavailable)
      expect(result.workflow.reload.artifact("pending_source_retry")).to include("sha" => sha)
    end

    it "does not rebase or publish over a PR move after a successful reviewed checkout" do
      job = Factories.job_record(user:, repository:, state: "failed", issue_number: 8, branch_name: "recovery", pr_number: 31)
      result = ManualAgenticRun::Enqueuer.call(user:, job:, base: "current_pr_branch",
        reviewed_source: { "branch" => "recovery", "remote_sha" => sha },
        reason: "Resolve divergence", instructions: "Repair the reviewed commit")
      checkout = described_class.new(result.workflow)
      checkout.setup
      git = GitRunner.new
      expect(git.run("rev-parse", "HEAD", chdir: checkout.path.to_s).strip).to eq(sha)
      git.run("commit", "--allow-empty", "-m", "Repair", chdir: checkout.path.to_s)
      git.run("update-ref", ref, "refs/heads/main", chdir: bare_remote_dir.to_s)
      moved = git.run("rev-parse", ref, chdir: bare_remote_dir.to_s).strip
      step = result.workflow.steps.create!(kind: "push", position: 99)
      push = step.runs.create!(job:, user:, trigger_kind: "manual_agentic_run", agent_provider: "claude")
      expect { Steps::Push.new(push).call }.to raise_error(GitRunner::GitError)
      expect(git.run("rev-parse", ref, chdir: bare_remote_dir.to_s).strip).to eq(moved)
    end

    it "fails closed when the worker fetches a different revision" do
      workflow.update!(cleaned_up_at: Time.current)
      workflow.set_artifact!("pending_source_retry", { "ref" => ref, "sha" => "f" * 40 })
      expect { ws.setup }.to raise_error(described_class::RetrySourceUnavailable) do |error|
        expect(error.declared_problem.code).to eq("workspace_recovery_failed")
      end
      expect(workflow.reload.artifact("pending_source_retry")).to be_present
      expect(workflow.cleaned_up_at).to be_present
    end
  end

  describe ".path_for" do
    it "is keyed on workflow id, lives under workflows/" do
      expect(described_class.path_for(workflow))
        .to eq(Pathname.new(@data_root).join("workflows", workflow.id.to_s))
    end
  end

  describe ".agent_home_for" do
    it "is keyed on job id and provider, outside the git workspace" do
      expect(described_class.agent_home_for(workflow, "codex"))
        .to eq(Pathname.new(@data_root).join("agent_homes", "jobs", job.id.to_s, "codex"))
    end
  end

  # Regression: a workspace rebuilt after its worker was lost lacked an
  # earlier implement iteration's commit, a security review that froze its
  # evidence against that commit failed `git rev-parse`, and the reconciler
  # retried the whole workflow, discarding the implementation.
  describe "#ensure_commits_present!" do
    let(:ws) { described_class.new(workflow) }

    def implement_checkpoint!(position:, base_sha:, commit_sha:, remote_ref:)
      step = workflow.steps.create!(kind: "implement", position: position, state: "succeeded")
      run = step.runs.create!(
        job: job, user: user, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
        state: "succeeded", base_sha: base_sha, head_sha: commit_sha
      )
      RunCheckpoint.create!(
        run: run, workflow: workflow, step: step, job: job, repository: repository, user: user,
        step_kind: "implement", base_sha: base_sha, commit_sha: commit_sha, remote_ref: remote_ref,
        status: "published", published_at: Time.current
      )
    end

    it "fetches an earlier iteration's commit from the checkpoint that descends from it" do
      ws.setup
      checkpoint_ref = "refs/syrus/checkpoints/runs/#{SecureRandom.hex(4)}"
      first_head = second_head = nil
      Dir.mktmpdir("syrus-wfws-iterations") do |work|
        sh("git clone -q #{bare_remote_dir} #{work}")
        File.write(File.join(work, "feature.rb"), "iteration one\n")
        sh("git -C #{work} add feature.rb && git -C #{work} commit -q -m 'iteration one'")
        first_head = sh("git -C #{work} rev-parse HEAD").strip
        File.write(File.join(work, "feature.rb"), "iteration two\n")
        sh("git -C #{work} commit -q -am 'iteration two'")
        second_head = sh("git -C #{work} rev-parse HEAD").strip
        sh("git -C #{work} push -q origin HEAD:#{checkpoint_ref}")
      end
      implement_checkpoint!(position: 10, base_sha: first_head, commit_sha: second_head, remote_ref: checkpoint_ref)
      expect(system("git", "-C", ws.path.to_s, "cat-file", "-e", first_head, err: File::NULL)).to be(false)

      expect(ws.ensure_commits_present!([ first_head ])).to eq([])

      expect(sh("git -C #{ws.path} cat-file -t #{first_head}").strip).to eq("commit")
      expect(sh("git -C #{ws.path} rev-parse #{checkpoint_ref}").strip).to eq(second_head)
    end

    it "returns a commit no durable ref or remote can supply" do
      ws.setup
      unknown = "1" * 40

      expect(ws.ensure_commits_present!([ unknown ])).to eq([ unknown ])
    end

    it "does nothing for commits the checkout already has" do
      git = GitRunner.new
      ws = described_class.new(workflow, git: git)
      ws.setup
      head = sh("git -C #{ws.path} rev-parse HEAD").strip
      allow(git).to receive(:run).and_call_original

      expect(ws.ensure_commits_present!([ head, nil, "" ])).to eq([])
      expect(git).not_to have_received(:run).with("fetch", any_args)
    end
  end

  describe "stack base preparation" do
    let(:parent) { Factories.job_record(repository: repository, state: "implemented", branch_name: "parent", pr_number: 41) }
    let(:job) { Factories.job_record(repository: repository, parent_job: parent, branch_name: "child") }
    let(:ws) { described_class.new(workflow) }

    before do
      sh("git --git-dir=#{bare_remote_dir} branch parent main")
      seed_remote_branch("child", "child work")
    end

    it "records the parent head when the checked-out branch descends from it" do
      ws.setup

      expect(current_branch(ws)).to eq("child")
      expect(workflow.reload.artifact(StackBaseFreshness::PREPARED_ARTIFACT)).to include(
        "sha" => sh("git --git-dir=#{bare_remote_dir} rev-parse parent").strip
      )
    end

    it "records nothing when an existing child branch predates a parent force-push" do
      seed_remote_branch("rewritten", "replacement parent")
      sh("git --git-dir=#{bare_remote_dir} branch -f parent rewritten")

      ws.setup

      expect(current_branch(ws)).to eq("child")
      expect(workflow.reload.artifact(StackBaseFreshness::PREPARED_ARTIFACT)).to be_nil
    end
  end

  describe "preparation lock errors" do
    # Regression: a macOS worker's kernel refused flock on the preparation
    # lock with ENOTSUP while nothing else held it. The raw Errno escaped
    # unclassified, so the step failed and its retry escalated to the
    # operator instead of simply running again.
    let(:ws) { described_class.new(workflow) }

    before { allow(ws).to receive(:sleep) }

    it "retries a refused lock and runs the block once it is granted" do
      lock_path = described_class.preparation_lock_path_for(workflow)
      refused = false
      allow_any_instance_of(File).to receive(:flock).and_wrap_original do |original, mode|
        if !refused && mode == File::LOCK_EX && original.receiver.path == lock_path.to_s
          refused = true
          raise Errno::ENOTSUP
        end

        original.call(mode)
      end
      contender_acquired = nil
      allow(ws).to receive(:setup_locked).and_wrap_original do |prepare|
        contender_acquired = File.open(lock_path, "r+") { |file| file.flock(File::LOCK_EX | File::LOCK_NB) }
        prepare.call
      end

      ws.setup

      expect(refused).to be(true)
      expect(contender_acquired).to be(false), "workspace preparation must hold the lock after a transient refusal"
      expect(current_branch(ws)).to eq(ws.branch_name)
    end

    it "returns the preparation result and closes the file when explicit unlock is unsupported" do
      sentinel = nil
      allow_any_instance_of(File).to receive(:flock).and_wrap_original do |original, mode|
        if mode == File::LOCK_UN && original.receiver.path == described_class.preparation_lock_path_for(workflow).to_s
          sentinel = original.receiver
          raise Errno::ENOTSUP
        end

        original.call(mode)
      end

      allow(ws).to receive(:setup_locked).and_return(:prepared)
      expect(ws.setup).to eq(:prepared)
      expect(sentinel).to be_closed
    end

    it "propagates lock errors raised by the preparation itself" do
      allow(ws).to receive(:setup_locked).and_raise(Errno::ENOTSUP)
      expect { ws.setup }.to raise_error(Errno::ENOTSUP)
    end

    it "declares a retryable Problem when the lock stays refused" do
      allow_any_instance_of(File).to receive(:flock).and_wrap_original do |original, mode|
        raise Errno::ENOTSUP if mode == File::LOCK_EX && original.receiver.path == described_class.preparation_lock_path_for(workflow).to_s

        original.call(mode)
      end

      expect { ws.setup }
        .to raise_error(described_class::PreparationLockUnavailable) { |error|
          expect(error.problem).to have_attributes(code: "workspace_lock_unavailable")
          expect(error.problem.retryable?).to be(true)
          expect(error.problem.default_remediation).to eq(:retry_step)
        }
    end
  end

  describe "a partial clone appearing during setup" do
    let(:git) { GitRunner.new }
    let(:ws) { described_class.new(workflow, git: git) }

    # Simulate debris appearing just after setup checked for a workspace.
    # Observe the destination before remote validation, since the transport
    # also clears the destination and could otherwise hide a missed reclaim.
    def interrupt_before_clone
      allow(ws.path).to receive(:exist?).and_wrap_original do |exists|
        present = exists.call
        unless present
          allow(ws.path).to receive(:exist?).and_call_original
          FileUtils.mkdir_p(ws.path)
          yield if block_given?
        end
        present
      end
      allow(git).to receive(:run).and_call_original
      allow(git).to receive(:run).with("ls-remote", any_args).and_raise(Errno::ENETDOWN)
    end

    it "removes debris left by a dead clone so the retry can proceed" do
      interrupt_before_clone { ws.path.join("partial.tmp").write("half a clone") }

      expect { ws.setup }.to raise_error(Errno::ENETDOWN)
      expect(ws.path).not_to be_directory
    end

    it "reclaims a stale in-workspace lock left over from the old lock location" do
      interrupt_before_clone { ws.path.join(described_class::LOCK_SENTINEL).write("") }

      expect { ws.setup }.to raise_error(Errno::ENETDOWN)
      expect(ws.path).not_to be_directory
    end

    it "leaves an empty directory alone, since git clones into one happily" do
      interrupt_before_clone

      expect { ws.setup }.to raise_error(Errno::ENETDOWN)
      expect(ws.path).to be_directory
    end

    it "refuses to discard a workspace once an agentic step has succeeded" do
      workflow.steps.create!(kind: "implement", state: "succeeded", position: 1)
      interrupt_before_clone { ws.path.join("partial.tmp").write("possible agent work") }

      expect { ws.setup }.to raise_error(GitRunner::GitError) do |error|
        expect(error.command).to include("clone", ws.path.to_s)
      end
      expect(ws.path.join("partial.tmp").read).to eq("possible agent work")
    end
  end

  describe "workspace preparation locking" do
    include FlockContentionHelper

    it "serializes concurrent preparation for the same workflow" do
      first = described_class.new(workflow)
      second = described_class.new(workflow)
      allow(second).to receive(:setup_locked) { :prepared }

      expect_serialized_flock(-> { second.setup }) do |contend|
        allow(first).to receive(:setup_locked) { contend.call }
        first.setup
      end
    end
  end

  describe "clone checkout failure classification" do
    let(:git) { GitRunner.new }
    let(:workspace) { described_class.new(workflow, git: git) }
    let(:diagnostics) { described_class.scratch_path_for(workflow).join("clone-checkout-failures", "attempt-1") }

    def interrupt_checkout(output: "fatal: write error", reconstruction_error: nil)
      allow(git).to receive(:run).and_wrap_original do |run, *args, **options|
        if args.first == "clone"
          run.call("clone", "--no-checkout", "--no-tags", args[-2], args.last, **options)
          raise GitRunner::GitError.new(args, 128, output, kind: :checkout_failed)
        end
        raise reconstruction_error if reconstruction_error && args.first == "fsck"

        run.call(*args, **options)
      end
    end

    def fail_write_probe(errno)
      allow(File).to receive(:open).and_call_original
      allow(File).to receive(:open).with(/\.syrus-write-probe-/, any_args).and_raise(errno)
    end

    def recovery_status
      workflow.reload.artifact(described_class::CLONE_CHECKOUT_RECOVERY_ARTIFACT).fetch("status")
    end

    it "permits one local reconstruction for a corrupt derived index" do
      interrupt_checkout(output: "fatal: index file smaller than expected\nwarning: Clone succeeded, but checkout failed.")
      workspace.setup

      expect(recovery_status).to eq("recovered")
      expect(current_branch(workspace)).to eq(workspace.branch_name)
    end

    it "treats disk exhaustion as transient" do
      fail_write_probe(Errno::ENOSPC)
      interrupt_checkout
      workspace.setup

      expect(recovery_status).to eq("recovered")
    end

    it "does not retry when the filesystem refuses writes" do
      fail_write_probe(Errno::EACCES)
      interrupt_checkout

      expect { workspace.setup }.to raise_error(GitRunner::GitError)
      expect(recovery_status).to eq("failed")
      expect(workspace.path).not_to exist
    end

    it "ignores permission wording in checkout output when the filesystem is writable" do
      interrupt_checkout(output: "error: invalid path 'con/aux'\nerror: Permission denied (a path name)")
      workspace.setup

      expect(recovery_status).to eq("recovered")
    end

    describe "filesystem write probes" do
      it "allows recovery on a writable filesystem and leaves no probe behind" do
        interrupt_checkout
        workspace.setup

        expect(recovery_status).to eq("recovered")
        expect(workspace.path.dirname.glob(".syrus-write-probe-*")).to be_empty
      end

      { Errno::ENOSPC => "capacity", Errno::EDQUOT => "capacity", Errno::EACCES => "failed", Errno::EROFS => "failed" }.each do |errno, status|
        it "records #{status} for #{errno} when reconstruction cannot complete" do
          fail_write_probe(errno)
          interrupt_checkout(reconstruction_error: status == "capacity" ? Errno::EIO : nil)

          expect { workspace.setup }.to raise_error(GitRunner::GitError)
          expect(recovery_status).to eq(status)
          expect(diagnostics.join("worktree").exist?).to eq(status == "failed")
        end
      end
    end

    it "does not block later setups after a capacity failure, and keeps only its logs" do
      fail_write_probe(Errno::ENOSPC)
      interrupt_checkout(output: "disk full", reconstruction_error: Errno::EIO)

      expect { workspace.setup }.to raise_error(GitRunner::GitError)
      expect(recovery_status).to eq("capacity")
      expect(diagnostics.join("worktree")).not_to exist
      expect(diagnostics.join("clone-output.log").read).to include("disk full")

      retry_workspace = described_class.new(workflow)
      retry_workspace.setup
      expect(current_branch(retry_workspace)).to eq(retry_workspace.branch_name)
    end

    it "still blocks later setups after a deterministic failure" do
      interrupt_checkout(output: "invalid path", reconstruction_error: Errno::EINVAL)

      expect { workspace.setup }.to raise_error(GitRunner::GitError)
      expect(recovery_status).to eq("failed")
      expect { described_class.new(workflow).setup }.to raise_error(GitRunner::GitError)
      expect(workspace.path).not_to exist
    end
  end

  # Workspaces live on node-local disk while every Run is claimed by whichever
  # worker is free, so a Workflow resumes on a machine with no workspace all
  # the time. For an ordinary Job the re-clone reproduces the work from the
  # published branch. A merge train's integration branch is built in the
  # workspace and (until it is published) exists nowhere else, so the re-clone
  # used to fall through to `job.branch_name` and hand every later Step a
  # single member branch dressed up as the train.
  describe "required branch" do
    let(:required) { "syrus/job-bundle-99" }

    before { workflow.set_artifact!(described_class::REQUIRED_BRANCH_ARTIFACT, required) }

    it "checks out the required branch rather than the Job's branch" do
      seed_remote_branch(required, "integration work")

      ws = described_class.new(workflow)
      ws.setup

      expect(current_branch(ws)).to eq(required)
      expect(ws.path.join("integration.txt")).to exist
    end

    it "clones a published required branch when the remote has no default branch and reuses it on retry" do
      seed_remote_branch(required, "integration work")
      sh("git --git-dir=#{bare_remote_dir} branch -D main")

      ws = described_class.new(workflow)
      ws.setup

      expect(current_branch(ws)).to eq(required)
      expect(ws.path.join("integration.txt")).to exist

      File.write(ws.path.join("retry-debris.txt"), "discard me")
      described_class.new(workflow).setup

      expect(current_branch(ws)).to eq(required)
      expect(ws.path.join("retry-debris.txt")).not_to exist
    end

    it "refuses to invent the branch when it is not on the remote" do
      ws = described_class.new(workflow)

      expect { ws.setup }
        .to raise_error(described_class::RequiredBranchUnavailable) { |error|
          problem = FailureProblems.for_exception(error)
          expect(problem.code).to eq("base_branch_missing")
          expect(problem.provenance).to eq("structured")
          expect(problem.evidence).to include(branch: required)
        }
    end

    # An existing workspace can be on the wrong branch too -- a crashed Run, or
    # a Step that left a member branch checked out. Moving to a branch that is
    # already in the workspace is safe and silent.
    it "moves an existing workspace onto the required branch when it is present locally" do
      seed_remote_branch(required, "integration work")
      ws = described_class.new(workflow)
      ws.setup
      run_git(ws.path, "checkout", "main")

      described_class.new(workflow).setup

      expect(current_branch(described_class.new(workflow))).to eq(required)
    end

    it "raises rather than continuing when an existing workspace lacks the branch" do
      plain = Workflow.create!(job: job, trigger_kind: "initial")
      ws = described_class.new(plain)
      ws.setup
      FileUtils.mv(ws.path.to_s, described_class.path_for(workflow).to_s)

      expect { described_class.new(workflow).setup }
        .to raise_error(described_class::RequiredBranchUnavailable)
    end

    it "preserves a conflicted rebase so the following agent step can resolve it" do
      seed_remote_branch(required, "integration work")
      ws = described_class.new(workflow)
      ws.setup

      run_git(ws.path, "checkout", "-b", "moved-base", "origin/main")
      File.write(ws.path.join("integration.txt"), "moved base\n")
      run_git(ws.path, "add", "integration.txt")
      run_git(ws.path, "commit", "-m", "'move base'")
      run_git(ws.path, "checkout", required)
      expect(system("git", "-C", ws.path.to_s, "rebase", "moved-base", out: File::NULL, err: File::NULL)).to be(false)

      conflict = ws.path.join("integration.txt").read
      expect(conflict).to include("<<<<<<<")

      expect { described_class.new(workflow).setup }.not_to raise_error
      expect(current_branch(ws)).to eq("HEAD")
      expect(ws.path.join("integration.txt").read).to eq(conflict)
      expect(ws.path.join(".git", "rebase-merge")).to exist
    end
  end

  describe "ordinary clone branch validation" do
    it "fails loudly when a non-empty remote has no configured default branch" do
      seed_remote_branch("coworkers/maya", "coworker home")
      sh("git --git-dir=#{bare_remote_dir} branch -D main")

      expect { described_class.new(workflow).setup }
        .to raise_error(described_class::MissingRemoteBranch) { |error|
          problem = FailureProblems.for_exception(error)
          expect(problem.code).to eq("base_branch_missing")
          expect(problem.provenance).to eq("structured")
          expect(problem.evidence).to include(branch: "main")
        }
    end

    # Regression: an implementation retry on a Job with an open pull request
    # asks for a fresh checkout from the base, and prepare refused it because
    # it had not looked for the published branch it was told to skip.
    it "starts a fresh implementation retry from the base even when the Job has a pull request" do
      job.update!(branch_name: "syrus/published-retry", pr_number: 92)
      retry_workflow = Workflow.create!(job: job, trigger_kind: "retry")
      retry_workflow.set_artifact!("skip_existing_branch_checkout", true)

      expect { described_class.new(retry_workflow).setup }.not_to raise_error
      expect(current_branch(WorkflowWorkspace.new(retry_workflow))).to eq("syrus/published-retry")
    end

    it "refuses to replace a missing published pull-request head with the base tree" do
      job.update!(branch_name: "syrus/published-follow-up", pr_number: 91)
      follow_up = Workflow.create!(job: job, trigger_kind: "pr_comment")

      expect { described_class.new(follow_up).setup }
        .to raise_error(described_class::WorkflowProgressUnavailable)
    end
  end

  describe "#setup" do
    context "fresh workflow (no prior workspace)" do
      it "creates a clone on the workflow's branch" do
        ws = described_class.new(workflow)
        ws.setup
        expect(ws.path).to exist
        head_branch = `git -C #{ws.path} rev-parse --abbrev-ref HEAD`.strip
        expect(head_branch).to eq("syrus/issue-7-#{job.id}")
      end

      it "reconstructs a transient checkout failure from the downloaded objects and retains diagnostics" do
        expected_sha = sh("git --git-dir=#{bare_remote_dir} rev-parse main").strip
        sentinel_secret = "diagnostic-secret-must-not-persist"
        delegate = GitRunner.new
        interrupted = false
        git = Object.new
        git.define_singleton_method(:configure_author) { |*args, **options| delegate.configure_author(*args, **options) }
        git.define_singleton_method(:run) do |*args, **options|
          if args.first == "clone" && args.include?("--branch") && !interrupted
            interrupted = true
            destination = args.last
            source = args[-2]
            delegate.run("clone", "--no-checkout", "--no-tags", source, destination, **options)
            raise GitRunner::GitError.new(
              args[0...-2] + [ "https://x-access-token:#{sentinel_secret}@github.com/acme/widgets.git", destination ],
              128,
              "error: unable to create file app.rb: Resource temporarily unavailable\n" \
                "warning: Clone succeeded, but checkout failed.",
              kind: :checkout_failed
            )
          end
          delegate.run(*args, **options)
        end

        ws = described_class.new(workflow, git: git)
        ws.setup

        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(expected_sha)
        failure_root = described_class.scratch_path_for(workflow).join("clone-checkout-failures", "attempt-1")
        expect(failure_root.join("worktree", ".git")).to exist
        expect(failure_root.join("clone-output.log").read).to include("Resource temporarily unavailable")
        expect(JSON.parse(failure_root.join("metadata.json").read)).to include(
          "branch" => "main",
          "expected_sha" => expected_sha,
          "command" => [ "clone", "--branch", "main", "--no-tags", repository.remote_url, ws.path.to_s ]
        )
        retained_diagnostics = failure_root.glob("**/*", File::FNM_DOTMATCH)
          .select(&:file?)
          .filter_map { |file| file.binread if file.size <= 1.megabyte }
          .join
        expect(retained_diagnostics).not_to include(sentinel_secret)
        expect(workflow.reload.artifact(described_class::CLONE_CHECKOUT_RECOVERY_ARTIFACT)).to include(
          "status" => "recovered",
          "expected_sha" => expected_sha
        )
        expect(sh("git -C #{failure_root.join('worktree')} remote get-url origin").strip).to eq(repository.remote_url)
      end

      it "retains and surfaces a non-retryable checkout failure without cloning again" do
        delegate = GitRunner.new
        clone_calls = 0
        git = Object.new
        git.define_singleton_method(:configure_author) { |*args, **options| delegate.configure_author(*args, **options) }
        git.define_singleton_method(:run) do |*args, **options|
          if args.first == "clone"
            clone_calls += 1
            destination = args.last
            source = args[-2]
            delegate.run("clone", "--no-checkout", "--no-tags", source, destination, **options)
            raise GitRunner::GitError.new(
              args,
              128,
              "error: unable to create file app.rb: Permission denied\n" \
                "warning: Clone succeeded, but checkout failed.",
              kind: :checkout_failed
            )
          end
          delegate.run(*args, **options)
        end

        ws = described_class.new(workflow, git: git)
        allow(ws).to receive(:checkout_filesystem_state).and_return(:permission)
        expect { ws.setup }.to raise_error(GitRunner::GitError)

        expect(clone_calls).to eq(1)
        failure_root = described_class.scratch_path_for(workflow).join("clone-checkout-failures", "attempt-1")
        expect(failure_root.join("worktree", ".git")).to exist
        expect(ws.path).not_to exist
        expect(workflow.reload.artifact(described_class::CLONE_CHECKOUT_RECOVERY_ARTIFACT)).to include(
          "status" => "failed",
          "reason" => "checkout failure is not safely retryable"
        )

        expect { described_class.new(workflow, git: git).setup }
          .to raise_error(GitRunner::GitError)
        expect(clone_calls).to eq(1)
      end

      it "removes the authenticated clone config when origin sanitization fails" do
        sentinel_secret = "clone-origin-secret-must-not-persist"
        authenticated_source = "file://x-access-token:#{sentinel_secret}@localhost#{bare_remote_dir}"
        unauthenticated_source = repository.remote_url
        allow(repository).to receive(:authenticated_url).and_return(authenticated_source)
        delegate = GitRunner.new
        interrupted = false
        git = Object.new
        git.define_singleton_method(:configure_author) { |*args, **options| delegate.configure_author(*args, **options) }
        git.define_singleton_method(:run) do |*args, **options|
          if args.first == "clone" && args.include?("--branch") && !interrupted
            interrupted = true
            delegate.run("clone", "--no-checkout", "--no-tags", args[-2], args.last, **options)
            raise GitRunner::GitError.new(
              args,
              128,
              "error: unable to create file app.rb: Permission denied\n" \
                "warning: Clone succeeded, but checkout failed.",
              kind: :checkout_failed
            )
          end
          if args.first(4) == [ "remote", "set-url", "origin", unauthenticated_source ]
            raise GitRunner::GitError.new(args, 128, "fatal: could not lock config file: Permission denied")
          end

          delegate.run(*args, **options)
        end

        ws = described_class.new(workflow, git: git)
        allow(ws).to receive(:checkout_filesystem_state).and_return(:permission)
        expect { ws.setup }.to raise_error(GitRunner::GitError)

        retained = described_class.scratch_path_for(workflow)
          .join("clone-checkout-failures", "attempt-1", "worktree")
        expect(retained.join(".git", "objects")).to be_directory
        expect(retained.join(".git", "config")).not_to exist
        retained_files = retained.glob("**/*", File::FNM_DOTMATCH)
          .select(&:file?)
          .filter_map { |file| file.binread if file.size <= 1.megabyte }
          .join
        expect(retained_files).not_to include(sentinel_secret)
      end

      it "sanitizes the authenticated origin before diagnostic directory creation" do
        sentinel_secret = "pre-diagnostic-secret-must-not-persist"
        authenticated_source = "file://x-access-token:#{sentinel_secret}@localhost#{bare_remote_dir}"
        allow(repository).to receive(:authenticated_url).and_return(authenticated_source)
        failure_root = described_class.scratch_path_for(workflow).join("clone-checkout-failures")
        allow(FileUtils).to receive(:mkdir_p).and_wrap_original do |original, target, *args|
          raise Errno::ENOSPC, target.to_s if Pathname.new(target) == failure_root

          original.call(target, *args)
        end

        delegate = GitRunner.new
        interrupted = false
        git = Object.new
        git.define_singleton_method(:configure_author) { |*args, **options| delegate.configure_author(*args, **options) }
        git.define_singleton_method(:run) do |*args, **options|
          if args.first == "clone" && args.include?("--branch") && !interrupted
            interrupted = true
            delegate.run("clone", "--no-checkout", "--no-tags", args[-2], args.last, **options)
            raise GitRunner::GitError.new(
              args,
              128,
              "error: unable to create file app.rb: No space left on device\n" \
                "warning: Clone succeeded, but checkout failed.",
              kind: :checkout_failed
            )
          end

          delegate.run(*args, **options)
        end

        ws = described_class.new(workflow, git: git)
        expect { ws.setup }.to raise_error(GitRunner::GitError) { |error| expect(error.cause).to be_a(Errno::ENOSPC) }

        expect(ws.path.join(".git", "objects")).to be_directory
        expect(sh("git -C #{ws.path} remote get-url origin").strip).to eq(repository.remote_url)
        retained_files = ws.path.glob("**/*", File::FNM_DOTMATCH)
          .select(&:file?)
          .filter_map { |file| file.binread if file.size <= 1.megabyte }
          .join
        expect(retained_files).not_to include(sentinel_secret)
      end

      it "recovers a checkout interrupted by a worker restart without another remote clone" do
        ws = described_class.new(workflow)
        FileUtils.mkdir_p(ws.path.dirname)
        sh("git clone -q --no-checkout #{bare_remote_dir} #{ws.path}")
        expected_sha = sh("git --git-dir=#{bare_remote_dir} rev-parse main").strip
        sh("git -C #{ws.path} update-ref -d refs/heads/main")

        expect { ws.setup }.not_to raise_error

        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(expected_sha)
        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq("syrus/issue-7-#{job.id}")
        retained = described_class.scratch_path_for(workflow).join("clone-checkout-failures", "attempt-1")
        expect(retained.join("worktree", ".git")).to exist
        expect(retained.join("clone-output.log").read).to include("worker restarted")
      end

      it "reclones an existing partial workspace before any step has succeeded" do
        ws = described_class.new(workflow)
        FileUtils.mkdir_p(ws.path)
        File.write(ws.path.join("clone-output.tmp"), "partial clone")

        ws.setup

        expect(ws.path.join("clone-output.tmp")).not_to exist
        expect(sh("git -C #{ws.path} rev-parse --verify HEAD").strip).to match(/\A[0-9a-f]{40}\z/)
        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq("syrus/issue-7-#{job.id}")
      end

      it "reclones an invalid workspace when only deterministic steps have succeeded" do
        workflow.steps.create!(kind: "prepare", position: 1, state: "succeeded")

        ws = described_class.new(workflow)
        FileUtils.mkdir_p(ws.path)
        File.write(ws.path.join("clone-output.tmp"), "partial clone after prepare")

        ws.setup

        expect(ws.path.join("clone-output.tmp")).not_to exist
        expect(sh("git -C #{ws.path} rev-parse --verify HEAD").strip).to match(/\A[0-9a-f]{40}\z/)
        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq("syrus/issue-7-#{job.id}")
      end

      it "does not reclone an invalid workspace after an agentic step succeeded" do
        workflow.steps.create!(kind: "implement", position: 1, state: "succeeded")

        ws = described_class.new(workflow)
        FileUtils.mkdir_p(ws.path)
        File.write(ws.path.join("agent-output.tmp"), "possibly unpushed agent output")

        expect { ws.setup }.to raise_error(described_class::RecloneRefused)
        expect(ws.path.join("agent-output.tmp")).to exist
      end

      it "declares the refusal as git_state_corrupt where it is raised" do
        workflow.steps.create!(kind: "implement", position: 1, state: "succeeded")
        ws = described_class.new(workflow)
        FileUtils.mkdir_p(ws.path)
        File.write(ws.path.join("agent-output.tmp"), "possibly unpushed agent output")

        error = begin
          ws.setup
        rescue WorkflowWorkspace::RecloneRefused => e
          e
        end

        expect(error).to be_a(WorkflowWorkspace::RecloneRefused)
        expect(FailureProblems.for_exception(error)).to have_attributes(code: "git_state_corrupt", retryable?: false)
      end

      it "declares the refusal as merge_train_rebuild_required for a merge-train workflow" do
        workflow.update!(trigger_kind: "merge_train")
        workflow.steps.create!(kind: "implement", position: 1, state: "succeeded")
        ws = described_class.new(workflow)
        FileUtils.mkdir_p(ws.path)
        File.write(ws.path.join("agent-output.tmp"), "possibly unpushed agent output")

        error = begin
          ws.setup
        rescue WorkflowWorkspace::RecloneRefused => e
          e
        end

        expect(FailureProblems.for_exception(error).code).to eq("merge_train_rebuild_required")
      end

      it "reclones an invalid checkout from the published source snapshot after agentic work and green graders" do
        checkpoint_ref = "refs/syrus/checkpoints/runs/#{SecureRandom.hex(4)}"
        source_ref = "refs/syrus/source-snapshots/runs/#{SecureRandom.hex(4)}"
        checkpoint_sha = nil
        source_sha = nil
        source_tree_sha = nil

        Dir.mktmpdir("syrus-wfws-source-snapshot") do |work|
          sh("git clone -q #{bare_remote_dir} #{work}")
          File.write(File.join(work, "feature.rb"), "implemented\n")
          sh("git -C #{work} add feature.rb")
          sh("git -C #{work} commit -q -m 'implement feature'")
          checkpoint_sha = sh("git -C #{work} rev-parse HEAD").strip
          sh("git -C #{work} push -q origin HEAD:#{checkpoint_ref}")

          File.write(File.join(work, "generated.rb"), "generated after implement\n")
          sh("git -C #{work} add generated.rb")
          sh("git -C #{work} commit -q -m 'generate derived file'")
          source_sha = sh("git -C #{work} rev-parse HEAD").strip
          source_tree_sha = sh("git -C #{work} rev-parse HEAD^{tree}").strip
          sh("git -C #{work} push -q origin HEAD:#{source_ref}")
        end

        implement_step = workflow.steps.create!(kind: "implement", position: 1, state: "succeeded")
        implement_run = implement_step.runs.create!(
          job: job,
          user: user,
          trigger_kind: workflow.trigger_kind,
          agent_provider: workflow.agent_provider,
          state: "succeeded",
          head_sha: checkpoint_sha
        )
        RunCheckpoint.create!(
          run: implement_run,
          workflow: workflow,
          step: implement_step,
          job: job,
          repository: repository,
          user: user,
          step_kind: "implement",
          commit_sha: checkpoint_sha,
          remote_ref: checkpoint_ref,
          status: "published",
          published_at: 1.minute.ago
        )
        fanout_step = workflow.steps.create!(kind: "grader_fanout", position: 2, state: "succeeded")
        WorkflowSourceSnapshots.record!(
          workflow: workflow,
          creator_step: fanout_step,
          source_sha: source_sha,
          source_ref: source_ref,
          tree_sha: source_tree_sha
        )
        workflow.steps.create!(kind: "grader_collect", position: 3, state: "succeeded")

        ws = described_class.new(workflow)
        FileUtils.mkdir_p(ws.path)
        File.write(ws.path.join("agent-output.tmp"), "corrupt workspace debris after host pressure")

        expect { ws.setup }.not_to raise_error
        expect(ws.path.join("agent-output.tmp")).not_to exist
        expect(ws.path.join("feature.rb").read).to eq("implemented\n")
        expect(ws.path.join("generated.rb").read).to eq("generated after implement\n")
        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(source_sha)
        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq("syrus/issue-7-#{job.id}")
      end

      it "prefers a newer repair checkpoint over an older grader source snapshot" do
        source_ref = "refs/syrus/source-snapshots/runs/#{SecureRandom.hex(4)}"
        repair_checkpoint_ref = "refs/syrus/checkpoints/runs/#{SecureRandom.hex(4)}"
        source_sha = nil
        source_tree_sha = nil
        repair_sha = nil

        Dir.mktmpdir("syrus-wfws-repair-checkpoint") do |work|
          sh("git clone -q #{bare_remote_dir} #{work}")
          File.write(File.join(work, "feature.rb"), "needs repair\n")
          sh("git -C #{work} add feature.rb")
          sh("git -C #{work} commit -q -m 'implement failing feature'")
          source_sha = sh("git -C #{work} rev-parse HEAD").strip
          source_tree_sha = sh("git -C #{work} rev-parse HEAD^{tree}").strip
          sh("git -C #{work} push -q origin HEAD:#{source_ref}")

          File.write(File.join(work, "feature.rb"), "repaired\n")
          sh("git -C #{work} add feature.rb")
          sh("git -C #{work} commit -q -m 'repair failing feature'")
          repair_sha = sh("git -C #{work} rev-parse HEAD").strip
          sh("git -C #{work} push -q origin HEAD:#{repair_checkpoint_ref}")
        end

        workflow.steps.create!(kind: "implement", position: 1, state: "succeeded")
        fanout_step = workflow.steps.create!(kind: "grader_fanout", position: 2, state: "succeeded")
        WorkflowSourceSnapshots.record!(
          workflow: workflow,
          creator_step: fanout_step,
          source_sha: source_sha,
          source_ref: source_ref,
          tree_sha: source_tree_sha,
          published_at: 2.minutes.ago
        )
        workflow.steps.create!(kind: "grader_collect", position: 3, state: "failed")
        repair_step = workflow.steps.create!(kind: "implement", position: 4, state: "succeeded")
        repair_run = repair_step.runs.create!(
          job: job,
          user: user,
          trigger_kind: workflow.trigger_kind,
          agent_provider: workflow.agent_provider,
          state: "succeeded",
          head_sha: repair_sha
        )
        RunCheckpoint.create!(
          run: repair_run,
          workflow: workflow,
          step: repair_step,
          job: job,
          repository: repository,
          user: user,
          step_kind: "implement",
          commit_sha: repair_sha,
          remote_ref: repair_checkpoint_ref,
          status: "published",
          published_at: Time.current
        )

        ws = described_class.new(workflow)
        FileUtils.mkdir_p(ws.path)
        File.write(ws.path.join("agent-output.tmp"), "corrupt workspace debris before next fanout")

        expect { ws.setup }.not_to raise_error
        expect(ws.path.join("feature.rb").read).to eq("repaired\n")
        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(repair_sha)
        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq("syrus/issue-7-#{job.id}")
      end

      it "reclones an invalid merge-train workspace from its published required branch after agentic steps succeeded" do
        required = "syrus/merge-train-epic-99"
        seed_remote_branch(required, "integration work")
        branch_sha = sh("git --git-dir=#{bare_remote_dir} rev-parse #{required}").strip
        epic = Factories.epic(user: user, repository: repository)
        train = MergeTrain.create!(
          epic: epic,
          repository: repository,
          base_branch: "main",
          integration_branch: required,
          integration_sha: branch_sha,
          state: "grading"
        )
        workflow.update!(trigger_kind: "merge_train")
        workflow.set_artifact!(described_class::REQUIRED_BRANCH_ARTIFACT, required)
        workflow.set_artifact!("merge_train_id", train.id)
        workflow.steps.create!(kind: "merge_train_build", position: 1, state: "succeeded")
        workflow.steps.create!(kind: "merge_train_reconcile", position: 2, state: "succeeded")

        ws = described_class.new(workflow)
        FileUtils.mkdir_p(ws.path)
        File.write(ws.path.join("agent-output.tmp"), "corrupt workspace debris")

        expect { ws.setup }.not_to raise_error
        expect(ws.path.join("agent-output.tmp")).not_to exist
        expect(ws.path.join("integration.txt")).to exist
        expect(sh("git -C #{ws.path} rev-parse --verify HEAD").strip).to match(/\A[0-9a-f]{40}\z/)
        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq(required)
      end

      # Regression: a merge-train workspace rebuilt on another worker had the
      # integration branch, but not the commit a later push put on it. The tip
      # check looked only at local objects and checkpoints, so every landing
      # fix failed "not available from the branch or a checkpoint" while the
      # branch on the remote held exactly that commit.
      it "moves an existing merge-train workspace to the integration SHA pushed to its branch since" do
        required = "syrus/merge-train-epic-101"
        seed_remote_branch(required, "first integration")
        epic = Factories.epic(user: user, repository: repository)
        train = MergeTrain.create!(
          epic: epic, repository: repository, base_branch: "main", integration_branch: required,
          integration_sha: sh("git --git-dir=#{bare_remote_dir} rev-parse #{required}").strip, state: "grading"
        )
        workflow.update!(trigger_kind: "merge_train")
        workflow.set_artifact!(described_class::REQUIRED_BRANCH_ARTIFACT, required)
        workflow.set_artifact!("merge_train_id", train.id)
        workflow.steps.create!(kind: "merge_train_build", position: 1, state: "succeeded")
        described_class.new(workflow).setup

        advanced_sha = nil
        Dir.mktmpdir("syrus-wfws-advance-integration") do |work|
          sh("git clone -q #{bare_remote_dir} #{work}")
          sh("git -C #{work} checkout -q #{required}")
          File.write(File.join(work, "rebuilt.txt"), "rebuilt integration\n")
          sh("git -C #{work} add rebuilt.txt")
          sh("git -C #{work} commit -q -m 'rebuild integration'")
          advanced_sha = sh("git -C #{work} rev-parse HEAD").strip
          sh("git -C #{work} push -q origin HEAD:#{required}")
        end
        train.update!(integration_sha: advanced_sha)

        ws = described_class.new(workflow.reload)
        expect { ws.setup }.not_to raise_error
        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(advanced_sha)
        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq(required)
      end

      it "restores a merge-train invalid checkout to the reconciled integration SHA from a checkpoint when the branch is stale" do
        required = "syrus/merge-train-epic-100"
        seed_remote_branch(required, "built integration")
        built_sha = sh("git --git-dir=#{bare_remote_dir} rev-parse #{required}").strip
        checkpoint_ref = "refs/syrus/checkpoints/runs/#{SecureRandom.hex(4)}"
        reconcile_sha = nil

        Dir.mktmpdir("syrus-wfws-reconcile-checkpoint") do |work|
          sh("git clone -q #{bare_remote_dir} #{work}")
          sh("git -C #{work} checkout -q #{required}")
          File.write(File.join(work, "reconcile.txt"), "reconciled integration\n")
          sh("git -C #{work} add reconcile.txt")
          sh("git -C #{work} commit -q -m 'reconcile integration'")
          reconcile_sha = sh("git -C #{work} rev-parse HEAD").strip
          sh("git -C #{work} push -q origin HEAD:#{checkpoint_ref}")
        end

        expect(sh("git --git-dir=#{bare_remote_dir} rev-parse #{required}").strip).to eq(built_sha)
        epic = Factories.epic(user: user, repository: repository)
        train = MergeTrain.create!(
          epic: epic,
          repository: repository,
          base_branch: "main",
          integration_branch: required,
          integration_sha: reconcile_sha,
          state: "grading"
        )
        workflow.update!(trigger_kind: "merge_train")
        workflow.set_artifact!(described_class::REQUIRED_BRANCH_ARTIFACT, required)
        workflow.set_artifact!("merge_train_id", train.id)
        workflow.steps.create!(kind: "merge_train_build", position: 1, state: "succeeded")
        reconcile_step = workflow.steps.create!(kind: "merge_train_reconcile", position: 2, state: "succeeded")
        reconcile_run = reconcile_step.runs.create!(
          job: job,
          user: user,
          trigger_kind: "merge_train",
          agent_provider: workflow.agent_provider,
          state: "succeeded",
          head_sha: reconcile_sha
        )
        RunCheckpoint.create!(
          run: reconcile_run,
          workflow: workflow,
          step: reconcile_step,
          job: job,
          repository: repository,
          user: user,
          step_kind: "merge_train_reconcile",
          commit_sha: reconcile_sha,
          remote_ref: checkpoint_ref,
          status: "published",
          published_at: Time.current
        )

        ws = described_class.new(workflow)
        FileUtils.mkdir_p(ws.path)
        File.write(ws.path.join("agent-output.tmp"), "corrupt workspace debris")

        expect { ws.setup }.not_to raise_error
        expect(ws.path.join("agent-output.tmp")).not_to exist
        expect(ws.path.join("integration.txt").read).to eq("built integration")
        expect(ws.path.join("reconcile.txt").read).to eq("reconciled integration\n")
        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(reconcile_sha)
        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq(required)
      end

      it "creates a fresh branch when the target branch isn't on origin" do
        ws = described_class.new(workflow)
        ws.setup
        expect(`git -C #{ws.path} log --oneline | wc -l`.strip.to_i).to be >= 1
      end

      it "creates a fresh child branch from the parent branch head when stacked" do
        parent = Factories.job(repository: repository, issue_number: 6)
        parent_branch = "syrus/issue-6-#{parent.id}"
        parent_worktree = Pathname.new(@data_root).join("workflows", "_parent")
        sh("git clone -q file://#{bare_remote_dir} #{parent_worktree}")
        sh("git -C #{parent_worktree} checkout -q -b #{parent_branch}")
        File.write(parent_worktree.join("parent.rb"), "PARENT\n")
        sh("git -C #{parent_worktree} add .")
        sh("git -C #{parent_worktree} -c user.email=t@e -c user.name=t commit -q -m 'parent'")
        parent_sha = sh("git -C #{parent_worktree} rev-parse HEAD").strip
        sh("git -C #{parent_worktree} push -q origin #{parent_branch}")
        FileUtils.rm_rf(parent_worktree)
        parent.update!(branch_name: parent_branch, pr_number: 6)
        parent.runs.create!(trigger_kind: "initial", agent_provider: parent.agent_provider, head_sha: parent_sha)
        JobDependency.create!(job: job, depends_on_job: parent, source: "manual", created_by_user: user)

        ws = described_class.new(workflow)
        ws.setup

        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(parent_sha)
        expect(ws.path.join("parent.rb")).to exist
      end

      it "creates a rebase workspace from the captured live PR base branch" do
        live_base_branch = "syrus/live-pr-base"
        live_base_worktree = Pathname.new(@data_root).join("workflows", "_live_base")
        sh("git clone -q file://#{bare_remote_dir} #{live_base_worktree}")
        sh("git -C #{live_base_worktree} checkout -q -b #{live_base_branch}")
        File.write(live_base_worktree.join("live-base.rb"), "LIVE_BASE\n")
        sh("git -C #{live_base_worktree} add .")
        sh("git -C #{live_base_worktree} -c user.email=t@e -c user.name=t commit -q -m 'live base'")
        live_base_sha = sh("git -C #{live_base_worktree} rev-parse HEAD").strip
        sh("git -C #{live_base_worktree} push -q origin #{live_base_branch}")
        FileUtils.rm_rf(live_base_worktree)

        workflow = Workflow.create!(
          job: job,
          trigger_kind: "rebase",
          artifacts: { "rebase_base_branch" => live_base_branch }
        )

        ws = described_class.new(workflow)
        ws.setup

        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(live_base_sha)
        expect(ws.path.join("live-base.rb")).to exist
      end

      it "checks out a durable checkpoint ref when resuming a cleaned-up workflow" do
        checkpoint_ref = "refs/syrus/checkpoints/runs/123"
        checkpoint_worktree = Pathname.new(@data_root).join("workflows", "_checkpoint")
        sh("git clone -q file://#{bare_remote_dir} #{checkpoint_worktree}")
        File.write(checkpoint_worktree.join("checkpoint.rb"), "CHECKPOINT\n")
        sh("git -C #{checkpoint_worktree} add .")
        sh("git -C #{checkpoint_worktree} -c user.email=t@e -c user.name=t commit -q -m 'checkpoint'")
        checkpoint_sha = sh("git -C #{checkpoint_worktree} rev-parse HEAD").strip
        sh("git -C #{checkpoint_worktree} push -q origin HEAD:#{checkpoint_ref}")
        FileUtils.rm_rf(checkpoint_worktree)
        workflow.update!(trigger_kind: "retry", artifacts: { "checkpoint_ref" => checkpoint_ref })

        ws = described_class.new(workflow)
        ws.setup

        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(checkpoint_sha)
        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq("syrus/issue-7-#{job.id}")
        expect(ws.path.join("checkpoint.rb")).to exist
      end

      # Regression: a production retry's visual review was placed on a worker
      # without the workspace. Its branch was not published yet, so setup
      # created it off the parent tip, and four implement rounds vanished:
      # the repair implement re-did one fix on the bare parent, graders
      # validated that, and pr_open found nothing to publish.
      describe "after this Workflow's own mutation succeeded" do
        def succeeded_implement!(head_sha)
          step = workflow.steps.create!(kind: "implement", position: 1, state: "succeeded")
          step.runs.create!(job: job, user: user, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
                            state: "succeeded", head_sha: head_sha, finished_at: Time.current)
        end

        it "rebuilds the unpublished branch from the latest mutation's checkpoint instead of the base tip" do
          checkpoint_ref = "refs/syrus/checkpoints/runs/#{SecureRandom.hex(4)}"
          implemented = nil
          Dir.mktmpdir("syrus-wfws-progress") do |work|
            sh("git clone -q #{bare_remote_dir} #{work}")
            File.write(File.join(work, "feature.rb"), "implemented\n")
            sh("git -C #{work} add feature.rb && git -C #{work} -c user.email=t@e -c user.name=t commit -q -m 'implement'")
            implemented = sh("git -C #{work} rev-parse HEAD").strip
            sh("git -C #{work} push -q origin HEAD:#{checkpoint_ref}")
          end
          run = succeeded_implement!(implemented)
          RunCheckpoint.create!(
            run: run, workflow: workflow, step: run.step, job: job, repository: repository, user: user,
            step_kind: "implement", commit_sha: implemented, remote_ref: checkpoint_ref,
            status: "published", published_at: Time.current
          )

          ws = described_class.new(workflow)
          ws.setup

          expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(implemented)
          expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq("syrus/issue-7-#{job.id}")
          expect(ws.path.join("feature.rb")).to exist
        end

        it "refuses to rebuild from the base tip when no durable ref holds the latest mutation" do
          succeeded_implement!("0123456789abcdef0123456789abcdef01234567")

          expect { described_class.new(workflow).setup }
            .to raise_error(described_class::WorkflowProgressUnavailable)
        end
      end

      it "checks out landed_sha directly for a closed deploy Job, not the current default-branch tip" do
        worktree = Pathname.new(@data_root).join("workflows", "_landed")
        sh("git clone -q file://#{bare_remote_dir} #{worktree}")
        File.write(worktree.join("landed.rb"), "LANDED\n")
        sh("git -C #{worktree} add .")
        sh("git -C #{worktree} -c user.email=t@e -c user.name=t commit -q -m 'landed change'")
        landed_sha = sh("git -C #{worktree} rev-parse HEAD").strip
        sh("git -C #{worktree} push -q origin HEAD:main")

        # main advances further after the Job landed — a fix that checks out
        # base_ref HEAD instead of landed_sha would silently deploy this.
        File.write(worktree.join("drift.rb"), "DRIFT\n")
        sh("git -C #{worktree} add .")
        sh("git -C #{worktree} -c user.email=t@e -c user.name=t commit -q -m 'later drift'")
        sh("git -C #{worktree} push -q origin HEAD:main")
        FileUtils.rm_rf(worktree)

        # The Job's own PR branch was never pushed (mirrors reality: GitHub
        # deletes it right after merge), so a fallback that tries to fetch
        # or branch from it must not be reached. The Workflow row is created
        # while the Job is still open (Workflow#job_must_be_open_on_create
        # rejects new Workflows for an already-closed Job) — the actual
        # launch path for redeploying a closed Job is a separate, later
        # concern; this spec only exercises WorkflowWorkspace once the Job
        # has since closed underneath an already-created deploy Workflow.
        job.update!(branch_name: "syrus/issue-7-#{job.id}", pr_number: 77)
        deploy_workflow = Workflow.create!(job: job, trigger_kind: "deploy")
        job.update_columns(state: "closed", landed_sha: landed_sha)

        ws = described_class.new(deploy_workflow)
        ws.setup

        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(landed_sha)
        expect(ws.path.join("landed.rb")).to exist
        expect(ws.path.join("drift.rb")).not_to exist
      end

      it "creates a fresh branch from the default branch after the dependency merges" do
        parent = Factories.job(repository: repository, issue_number: 9)
        parent_branch = "syrus/issue-9-#{parent.id}"
        parent_worktree = Pathname.new(@data_root).join("workflows", "_parent_merged")
        sh("git clone -q file://#{bare_remote_dir} #{parent_worktree}")
        sh("git -C #{parent_worktree} checkout -q -b #{parent_branch}")
        File.write(parent_worktree.join("parent.rb"), "PARENT\n")
        sh("git -C #{parent_worktree} add .")
        sh("git -C #{parent_worktree} -c user.email=t@e -c user.name=t commit -q -m 'parent'")
        sh("git -C #{parent_worktree} push -q origin #{parent_branch}")
        FileUtils.rm_rf(parent_worktree)
        parent.update!(branch_name: parent_branch, pr_number: 9)
        parent.close_with_reason!("pr_merged")
        JobDependency.create!(job: job, depends_on_job: parent, source: "manual", created_by_user: user)

        ws = described_class.new(workflow)
        ws.setup

        expect(ws.path.join("parent.rb")).not_to exist
        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq("syrus/issue-7-#{job.id}")
      end

      it "branches from the parent's current remote tip even when the parent's stored head_sha is dangling" do
        parent = Factories.job(repository: repository, issue_number: 8)
        parent_branch = "syrus/issue-8-#{parent.id}"
        parent_worktree = Pathname.new(@data_root).join("workflows", "_parent_dangling")
        sh("git clone -q file://#{bare_remote_dir} #{parent_worktree}")
        sh("git -C #{parent_worktree} checkout -q -b #{parent_branch}")
        File.write(parent_worktree.join("first.rb"), "FIRST\n")
        sh("git -C #{parent_worktree} add .")
        sh("git -C #{parent_worktree} -c user.email=t@e -c user.name=t commit -q -m 'first'")
        dangling_sha = sh("git -C #{parent_worktree} rev-parse HEAD").strip
        sh("git -C #{parent_worktree} push -q origin #{parent_branch}")

        # Simulate a force-push that rewrites the parent's branch. The
        # original commit becomes dangling on origin: still recorded
        # in our Run as head_sha, but unreachable from any ref.
        sh("git -C #{parent_worktree} reset -q --hard HEAD~1")
        File.write(parent_worktree.join("second.rb"), "SECOND\n")
        sh("git -C #{parent_worktree} add .")
        sh("git -C #{parent_worktree} -c user.email=t@e -c user.name=t commit -q -m 'second'")
        new_tip = sh("git -C #{parent_worktree} rev-parse HEAD").strip
        sh("git -C #{parent_worktree} push -q --force origin #{parent_branch}")
        FileUtils.rm_rf(parent_worktree)

        parent.update!(branch_name: parent_branch, pr_number: 8)
        parent.runs.create!(trigger_kind: "initial", agent_provider: parent.agent_provider, head_sha: dangling_sha)
        JobDependency.create!(job: job, depends_on_job: parent, source: "manual", created_by_user: user)

        expect(parent.head_sha).to eq(dangling_sha)
        expect(dangling_sha).not_to eq(new_tip)

        ws = described_class.new(workflow)
        expect { ws.setup }.not_to raise_error
        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(new_tip)
        expect(ws.path.join("second.rb")).to exist
        expect(ws.path.join("first.rb")).not_to exist
      end

      it "configures the repository-local Git author for PAT-backed agent commits" do
        ws = described_class.new(workflow)
        ws.setup

        name = `git -C #{ws.path} config --local user.name`.strip
        email = `git -C #{ws.path} config --local user.email`.strip

        expect(name).to eq("Ada Lovelace")
        expect(email).to eq("ada@example.com")
      end

      it "prefers the owner's own PAT over the App bot even when installation auth is active" do
        AppSetting.current.update!(github_app_id: 12_345, github_app_slug: "tkadauke-syrus")
        installation = Factories.installation(user: user, account_login: "acme")
        repository.update!(installation: installation)
        allow_any_instance_of(Installation).to receive(:fresh_token).and_return("ghs_installation")

        ws = described_class.new(workflow)
        ws.setup

        name = `git -C #{ws.path} config --local user.name`.strip
        email = `git -C #{ws.path} config --local user.email`.strip

        expect(name).to eq("Ada Lovelace")
        expect(email).to eq("ada@example.com")
      end

      it "configures the repository-local Git author as the App bot when installation auth is active and the owner has no PAT" do
        AppSetting.current.update!(github_app_id: 12_345, github_app_slug: "tkadauke-syrus")
        user.update!(github_token: nil)
        installation = Factories.installation(user: user, account_login: "acme")
        repository.update!(installation: installation)
        allow_any_instance_of(Installation).to receive(:fresh_token).and_return("ghs_installation")

        ws = described_class.new(workflow)
        ws.setup

        name = `git -C #{ws.path} config --local user.name`.strip
        email = `git -C #{ws.path} config --local user.email`.strip

        expect(name).to eq("tkadauke-syrus[bot]")
        expect(email).to eq("tkadauke-syrus[bot]@users.noreply.github.com")
      end

      it "writes .syrus/ into the git info exclude file" do
        ws = described_class.new(workflow)
        ws.setup

        exclude_entries = ws.path.join(".git", "info", "exclude").read.lines.map(&:chomp)
        expect(exclude_entries).to include(".syrus/")
      end

      it "ignores files under .syrus/" do
        ws = described_class.new(workflow)
        ws.setup
        FileUtils.mkdir_p(ws.path.join(".syrus"))
        File.write(ws.path.join(".syrus", "foo.log"), "grade output\n")

        expect(sh("git -C #{ws.path} status --porcelain")).to be_empty
      end

      it "does not track spilled prompt context" do
        ws = described_class.new(workflow)
        ws.setup
        spill = Prompts::Truncate::Spill.new(workspace_path: ws.path, key: "run-1")

        spill.write("issue body", "untrusted prompt content")

        expect(sh("git -C #{ws.path} status --porcelain")).to be_empty
      end

      it "writes the workspace lock sentinel into the git info exclude file" do
        ws = described_class.new(workflow)
        ws.setup

        exclude_entries = ws.path.join(".git", "info", "exclude").read.lines.map(&:chomp)
        expect(exclude_entries).to include(".workspace.lock")
      end

      it "ignores the workspace lock sentinel file" do
        ws = described_class.new(workflow)
        ws.setup
        File.write(ws.path.join(".workspace.lock"), "")

        expect(sh("git -C #{ws.path} status --porcelain")).to be_empty
      end

      it "checks out an existing branch when one is on origin (follow-up workflow on the same Job)" do
        first_workflow_dir = Pathname.new(@data_root).join("workflows", "_setup")
        sh("git clone -q file://#{bare_remote_dir} #{first_workflow_dir}")
        sh("git -C #{first_workflow_dir} checkout -q -b syrus/issue-7-#{job.id}")
        File.write(first_workflow_dir.join("seeded.rb"), "FROM_PRIOR_WORKFLOW\n")
        sh("git -C #{first_workflow_dir} add .")
        sh("git -C #{first_workflow_dir} -c user.email=t@e -c user.name=t commit -q -m 'seed'")
        sh("git -C #{first_workflow_dir} push -q origin syrus/issue-7-#{job.id}")
        FileUtils.rm_rf(first_workflow_dir)

        job.update!(branch_name: "syrus/issue-7-#{job.id}")
        wf2 = Workflow.create!(job: job, trigger_kind: "pr_comment")
        ws = described_class.new(wf2)
        ws.setup
        expect(ws.path.join("seeded.rb")).to exist
        head_branch = `git -C #{ws.path} rev-parse --abbrev-ref HEAD`.strip
        expect(head_branch).to eq("syrus/issue-7-#{job.id}")
      end

      it "recovers an unpublished direct retry from a missing Syrus base branch" do
        parent = Factories.job_record(
          user: user,
          repository: repository,
          kind: "direct",
          issue_number: nil,
          state: "implemented",
          branch_name: "syrus/direct-missing-parent",
          pr_number: 41
        )
        direct_job = Factories.job_record(
          user: user,
          repository: repository,
          kind: "direct",
          issue_number: nil,
          state: "failed",
          parent_job: parent
        )
        retry_workflow = Workflow.create!(job: direct_job, trigger_kind: "retry")

        ws = described_class.new(retry_workflow)
        expect { ws.setup }.not_to raise_error

        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq("syrus/direct-#{direct_job.id}")
        expect(described_class.base_ref_for(direct_job, workflow: retry_workflow)).to eq("origin/main")
        expect(retry_workflow.reload.artifact("missing_branch_recovery")).to include(
          "kind" => "missing_base_branch",
          "missing_branch" => "syrus/direct-missing-parent",
          "fallback_branch" => "main"
        )
      end

      # Regression: a stacked Workflow pins its parent's branch as its base.
      # The parent landed first and its branch was deleted, so the child's
      # grading Step failed setup as a non-retryable missing branch after the
      # child had already finished implementing and passed review.
      it "continues on the Job's current base when its pinned stack parent closed and its branch is gone" do
        parent = Factories.job_record(
          user: user, repository: repository, state: "closed", branch_name: "syrus/issue-90-landed-parent", pr_number: 52
        )
        child = Factories.job_record(user: user, repository: repository, state: "running", issue_number: 91)
        workflow = Workflow.create!(
          job: child,
          trigger_kind: "initial",
          artifacts: {
            RebaseTarget::BASE_BRANCH_ARTIFACT => "syrus/issue-90-landed-parent",
            "stack_parent_job_id" => parent.id
          }
        )

        ws = described_class.new(workflow)
        expect { ws.setup }.not_to raise_error

        expect(described_class.base_ref_for(child, workflow: workflow.reload)).to eq("origin/main")
        expect(workflow.artifact("missing_branch_recovery")).to include(
          "kind" => "closed_stack_parent_base_branch",
          "missing_branch" => "syrus/issue-90-landed-parent",
          "fallback_branch" => "main"
        )
      end

      it "still refuses a missing pinned base whose stack parent is open" do
        parent = Factories.job_record(
          user: user, repository: repository, state: "approved", branch_name: "syrus/issue-92-open-parent", pr_number: 53
        )
        child = Factories.job_record(user: user, repository: repository, state: "running", issue_number: 93, parent_job: parent)
        workflow = Workflow.create!(
          job: child,
          trigger_kind: "initial",
          artifacts: { RebaseTarget::BASE_BRANCH_ARTIFACT => "syrus/issue-92-open-parent", "stack_parent_job_id" => parent.id }
        )

        expect { described_class.new(workflow).setup }.to raise_error(WorkflowWorkspace::MissingRemoteBranch)
      end

      it "replaces a missing stale branch_name for an unpublished direct retry" do
        direct_job = Factories.job_record(
          user: user,
          repository: repository,
          kind: "direct",
          issue_number: nil,
          state: "failed",
          branch_name: "syrus/direct-156"
        )
        retry_workflow = Workflow.create!(job: direct_job, trigger_kind: "retry")

        ws = described_class.new(retry_workflow)
        expect { ws.setup }.not_to raise_error

        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq("syrus/direct-#{direct_job.id}")
        next_step_workspace = described_class.new(retry_workflow.reload)
        expect(next_step_workspace.branch_name).to eq("syrus/direct-#{direct_job.id}")
        expect(retry_workflow.artifact(RebaseTarget::BRANCH_ARTIFACT)).to eq("syrus/direct-#{direct_job.id}")
        expect(retry_workflow.reload.artifact("missing_branch_recovery")).to include(
          "kind" => "missing_work_branch",
          "missing_branch" => "syrus/direct-156",
          "fallback_branch" => "syrus/direct-#{direct_job.id}"
        )
      end

      it "ignores credential helper diagnostics when an unpublished direct branch is missing" do
        stale_branch = "syrus/direct-stale"
        direct_job = Factories.job_record(
          user: user,
          repository: repository,
          kind: "direct",
          issue_number: nil,
          state: "failed",
          branch_name: stale_branch
        )
        retry_workflow = Workflow.create!(job: direct_job, trigger_kind: "retry")
        diagnostic = <<~TEXT
          warning: failed to save credentials to the store: No such keychain
          fatal: could not write credentials to keychain
        TEXT

        ws = described_class.new(
          retry_workflow,
          git: git_with_ls_remote_stubs("refs/heads/#{stale_branch}" => diagnostic)
        )
        expect { ws.setup }.not_to raise_error

        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq("syrus/direct-#{direct_job.id}")
        expect(retry_workflow.reload.artifact("missing_branch_recovery")).to include(
          "kind" => "missing_work_branch",
          "missing_branch" => stale_branch,
          "fallback_branch" => "syrus/direct-#{direct_job.id}"
        )
      end

      it "accepts a valid ls-remote branch line mixed with credential helper diagnostics" do
        branch = "syrus/issue-7-#{job.id}"
        seed_remote_branch(branch, "prior workflow")
        remote_sha = sh("git --git-dir=#{bare_remote_dir} rev-parse #{branch}").strip
        job.update!(branch_name: branch)
        followup = Workflow.create!(job: job, trigger_kind: "pr_comment")
        diagnostic = <<~TEXT
          warning: failed to save credentials to the store: No such keychain
          #{remote_sha}\trefs/heads/#{branch}
          warning: credential helper could not persist credentials
        TEXT

        ws = described_class.new(
          followup,
          git: git_with_ls_remote_stubs("refs/heads/#{branch}" => diagnostic)
        )

        expect { ws.setup }.not_to raise_error
        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(remote_sha)
        expect(ws.path.join("integration.txt").read).to eq("prior workflow")
      end

      it "keeps a nonzero ls-remote failure as a workspace setup failure" do
        branch = "syrus/issue-7-#{job.id}"
        job.update!(branch_name: branch)
        followup = Workflow.create!(job: job, trigger_kind: "pr_comment")
        failure = GitRunner::GitError.new(
          [ "ls-remote", "--heads", "origin", "refs/heads/#{branch}" ],
          128,
          "fatal: unable to access remote"
        )

        ws = described_class.new(
          followup,
          git: git_with_ls_remote_stubs("refs/heads/#{branch}" => failure)
        )

        expect { ws.setup }.to raise_error(GitRunner::GitError) { |error| expect(error).to equal(failure) }
      end

      it "fails loudly when a published PR job points at a missing base branch" do
        parent = Factories.job_record(
          user: user,
          repository: repository,
          state: "implemented",
          branch_name: "syrus/issue-missing-parent",
          pr_number: 41
        )
        child = Factories.job_record(
          user: user,
          repository: repository,
          state: "failed",
          parent_job: parent,
          pr_number: 42,
          branch_name: "syrus/issue-child"
        )
        retry_workflow = Workflow.create!(job: child, trigger_kind: "retry")

        ws = described_class.new(retry_workflow)

        expect { ws.setup }.to raise_error(described_class::MissingRemoteBranch)
        expect(ws.path).not_to exist
      end

      it "checks out a main_grader workflow at the captured default-branch SHA" do
        main_sha = sh("git --git-dir=#{bare_remote_dir} rev-parse main").strip
        main_grader_job = Job.create!(
          user: user,
          repository: repository,
          kind: "main_grader",
          issue_title: "main_grader:#{main_sha}",
          issue_number: nil
        )
        main_grader_workflow = Workflow.create!(
          job: main_grader_job,
          trigger_kind: "main_grader",
          artifacts: { "main_sha" => main_sha }
        )

        ws = described_class.new(main_grader_workflow)
        expect { ws.setup }.not_to raise_error

        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(main_sha)
        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq("HEAD")
      end

      it "uses the main_grader base-branch artifact without changing the configured repository branch" do
        repository.update!(default_branch: "develop")
        main_sha = sh("git --git-dir=#{bare_remote_dir} rev-parse main").strip
        main_grader_job = Job.create!(
          user: user,
          repository: repository,
          kind: "main_grader",
          issue_title: "main_grader:#{main_sha}",
          issue_number: nil
        )
        main_grader_workflow = Workflow.create!(
          job: main_grader_job,
          trigger_kind: "main_grader",
          artifacts: { "main_sha" => main_sha, RebaseTarget::BASE_BRANCH_ARTIFACT => "main" }
        )

        ws = described_class.new(main_grader_workflow)
        expect { ws.setup }.not_to raise_error

        expect(repository.reload.default_branch).to eq("develop")
        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(main_sha)
      end

      it "clones the repository default branch for main_grader workflows even when delivery tracks land elsewhere" do
        write_bare_config(
          <<~YAML
            delivery:
              tracks:
                default:
                  branch: develop
          YAML
        )
        main_sha = sh("git --git-dir=#{bare_remote_dir} rev-parse main").strip
        main_grader_job = Job.create!(
          user: user,
          repository: repository,
          kind: "main_grader",
          issue_title: "main_grader:#{main_sha}",
          issue_number: nil
        )
        main_grader_workflow = Workflow.create!(
          job: main_grader_job,
          trigger_kind: "main_grader",
          artifacts: { "main_sha" => main_sha }
        )

        ws = described_class.new(main_grader_workflow)
        expect { ws.setup }.not_to raise_error

        expect(main_grader_job.effective_base_branch).to eq("develop")
        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(main_sha)
      end

      it "checks out a continuous-deploy anchor workflow at the resolved default-branch SHA" do
        deploy_sha = sh("git --git-dir=#{bare_remote_dir} rev-parse main").strip
        anchor_job = Job.create!(
          user: user,
          repository: repository,
          kind: "deploy",
          issue_title: "deploy:#{deploy_sha}",
          issue_number: nil
        )
        anchor_workflow = Workflow.create!(
          job: anchor_job,
          trigger_kind: "deploy",
          artifacts: { "deploy_sha" => deploy_sha }
        )

        ws = described_class.new(anchor_workflow)
        expect { ws.setup }.not_to raise_error

        expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(deploy_sha)
        expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq("HEAD")
      end
    end

    context "idempotent re-setup (retry within a step)" do
      it "no-ops on a clean tree" do
        ws = described_class.new(workflow)
        ws.setup
        before_log = `git -C #{ws.path} log --oneline`
        ws.setup
        after_log = `git -C #{ws.path} log --oneline`
        expect(after_log).to eq(before_log)
      end

      it "does not duplicate the .syrus/ git info exclude entry" do
        ws = described_class.new(workflow)
        ws.setup
        ws.setup

        exclude_entries = ws.path.join(".git", "info", "exclude").read.lines.map(&:chomp)
        expect(exclude_entries.count(".syrus/")).to eq(1)
      end

      it "restores the working tree on retry-after-crash (uncommitted edits get blown away)" do
        ws = described_class.new(workflow)
        ws.setup
        File.write(ws.path.join("uncommitted_garbage.rb"), "agent crashed mid-edit")
        File.write(ws.path.join("README.md"), "modified-without-commit") rescue nil
        expect(ws.path.join("uncommitted_garbage.rb")).to exist

        ws.setup  # retry — should restore

        # Untracked file is gone (`git clean -fd`).
        expect(ws.path.join("uncommitted_garbage.rb")).not_to exist
      end

      it "preserves committed work on retry-within-step (the whole point — agent's prior commits survive)" do
        ws = described_class.new(workflow)
        ws.setup
        File.write(ws.path.join("real_work.rb"), "actually committed\n")
        sh("git -C #{ws.path} add real_work.rb")
        sh("git -C #{ws.path} -c user.email=t@e -c user.name=t commit -q -m 'partial work'")

        ws.setup

        expect(ws.path.join("real_work.rb")).to exist
        log = `git -C #{ws.path} log --oneline`
        expect(log).to include("partial work")
      end
    end
  end

  describe "workspace_git_transport preference" do
    let(:mirror_bare_dir) { Pathname.new(Dir.mktmpdir("syrus-wfws-mirror-bare")) }

    after { FileUtils.rm_rf(mirror_bare_dir) }

    def register_transport(url:, register_calls: nil)
      Syrus::PluginRegistry.register_direct(:workspace_git_transport, Class.new do
        include Syrus::Plugin::WorkspaceGitTransport

        define_singleton_method(:available_for?) { |_repository| true }
        define_singleton_method(:build) do |repository:, user:|
          instance = Object.new
          instance.define_singleton_method(:url) { url }
          instance.define_singleton_method(:env) { {} }
          instance.define_singleton_method(:register!) { register_calls&.push(:called) }
          instance
        end
      end)
    end

    it "clones from the registered transport instead of the hosting platform" do
      sh("git clone -q --bare #{bare_remote_dir} #{mirror_bare_dir}")
      Dir.mktmpdir("syrus-wfws-mirror-seed") do |work|
        sh("git clone -q #{mirror_bare_dir} #{work}")
        File.write(File.join(work, "from-mirror.txt"), "mirror content")
        sh("git -C #{work} add from-mirror.txt")
        sh("git -C #{work} -c user.email=t@e -c user.name=t commit -q -m 'mirror-only commit'")
        sh("git -C #{work} push -q origin HEAD:main")
      end
      register_transport(url: "file://#{mirror_bare_dir}")

      ws = described_class.new(workflow)
      ws.setup

      expect(ws.path.join("from-mirror.txt")).to exist
    end

    it "falls back to the hosting platform, after one registration retry, when the transport fails outright" do
      register_calls = []
      register_transport(url: "file://#{mirror_bare_dir}/does-not-exist", register_calls: register_calls)

      ws = described_class.new(workflow)
      ws.setup

      expect(ws.path).to exist
      expect(sh("git -C #{ws.path} rev-parse --abbrev-ref HEAD").strip).to eq("syrus/issue-7-#{job.id}")
      expect(register_calls).to eq([ :called ])
    end

    it "falls back and re-fetches from the hosting platform when the mirror has an older copy of the Job's existing branch" do
      branch = "syrus/issue-7-#{job.id}"
      # The mirror has *a* copy of the branch, just an older one -- the case
      # a push right before this follow-up Workflow starts produces, and one
      # a plain "does a fetch of this ref succeed" check would miss: the
      # fetch itself succeeds, just on the wrong commit.
      sh("git clone -q --bare #{bare_remote_dir} #{mirror_bare_dir}")
      sh("git --git-dir=#{mirror_bare_dir} branch #{branch} main")
      seed_remote_branch(branch, "first push")
      fresh_sha = sh("git --git-dir=#{bare_remote_dir} rev-parse #{branch}").strip
      stale_sha = sh("git --git-dir=#{mirror_bare_dir} rev-parse #{branch}").strip
      expect(stale_sha).not_to eq(fresh_sha)
      register_transport(url: "file://#{mirror_bare_dir}")

      job.update!(branch_name: branch)
      ws = described_class.new(workflow)
      ws.setup

      expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(fresh_sha)
    end

    it "repairs a missing pinned commit from the hosting platform after a stale mirror clone (main_grader)" do
      # The mirror was last synced before this commit landed on the hosting
      # platform's default branch -- exactly the commit this main_grader
      # Workflow pinned to.
      sh("git clone -q --bare #{bare_remote_dir} #{mirror_bare_dir}")
      Dir.mktmpdir("syrus-wfws-later-seed") do |work|
        sh("git clone -q #{bare_remote_dir} #{work}")
        File.write(File.join(work, "later.txt"), "landed after the mirror's last sync")
        sh("git -C #{work} add later.txt")
        sh("git -C #{work} -c user.email=t@e -c user.name=t commit -q -m 'later commit'")
        sh("git -C #{work} push -q origin HEAD:main")
      end
      main_sha = sh("git --git-dir=#{bare_remote_dir} rev-parse main").strip
      register_transport(url: "file://#{mirror_bare_dir}")

      main_grader_job = Job.create!(
        user: user,
        repository: repository,
        kind: "main_grader",
        issue_title: "main_grader:#{main_sha}",
        issue_number: nil
      )
      main_grader_workflow = Workflow.create!(
        job: main_grader_job,
        trigger_kind: "main_grader",
        artifacts: { "main_sha" => main_sha }
      )

      ws = described_class.new(main_grader_workflow)
      ws.setup

      expect(sh("git -C #{ws.path} rev-parse HEAD").strip).to eq(main_sha)
      expect(ws.path.join("later.txt")).to exist
    end
  end

  describe "#setup — auto-initializing an empty/uninitialized remote" do
    it "auto-initializes and pushes the default branch when the remote has zero branches" do
      empty_bare_dir = Pathname.new(Dir.mktmpdir("syrus-wfws-empty-bare"))
      sh("git init -q --bare #{empty_bare_dir}")
      allow_any_instance_of(Repository).to receive(:remote_url).and_return("file://#{empty_bare_dir}")
      allow_any_instance_of(Repository).to receive(:authenticated_push_url).and_return("file://#{empty_bare_dir}")

      ws = described_class.new(workflow)
      expect { ws.setup }.not_to raise_error

      expect(ws.path).to exist
      head_branch = `git -C #{ws.path} rev-parse --abbrev-ref HEAD`.strip
      expect(head_branch).to eq("syrus/issue-7-#{job.id}")
      expect(sh("git -C #{ws.path} log --oneline").lines.count).to be >= 1

      remote_branches = sh("git --git-dir=#{empty_bare_dir} branch --list")
      expect(remote_branches).to include("main")
    ensure
      FileUtils.rm_rf(empty_bare_dir) if empty_bare_dir
    end

    it "streams an auto-init log line through an injected log callback" do
      empty_bare_dir = Pathname.new(Dir.mktmpdir("syrus-wfws-empty-bare"))
      sh("git init -q --bare #{empty_bare_dir}")
      allow_any_instance_of(Repository).to receive(:remote_url).and_return("file://#{empty_bare_dir}")
      allow_any_instance_of(Repository).to receive(:authenticated_push_url).and_return("file://#{empty_bare_dir}")

      messages = []
      ws = described_class.new(workflow, log: ->(message, **) { messages << message })
      ws.setup

      expect(messages).to include(a_string_matching(/auto-initializing/))
    ensure
      FileUtils.rm_rf(empty_bare_dir) if empty_bare_dir
    end

    it "still raises when the clone fails against a non-empty remote with a misconfigured default_branch" do
      repository.update!(default_branch: "does-not-exist")

      ws = described_class.new(workflow)
      expect { ws.setup }.to raise_error(described_class::MissingRemoteBranch) { |error| expect(error.branch).to eq(repository.default_branch) }
    end
  end

  describe "#setup — sibling workspace sweep" do
    it "deletes a prior failed workflow's workspace when starting a fresh clone" do
      prior_workflow = Workflow.create!(job: job, trigger_kind: "initial")
      prior_ws = described_class.new(prior_workflow)
      prior_ws.setup
      prior_workflow.start!; prior_workflow.fail!; prior_workflow.save!
      expect(prior_ws.path).to exist

      # Starting the next workflow should sweep the prior one's workspace.
      new_workflow = Workflow.create!(job: job, trigger_kind: "retry")
      new_ws = described_class.new(new_workflow)
      new_ws.setup

      expect(prior_ws.path).not_to exist
      expect(prior_workflow.reload.cleaned_up_at).to be_present
    end

    it "does not sweep sibling workspaces when the workspace already exists (retry-within-step path)" do
      prior_workflow = Workflow.create!(job: job, trigger_kind: "initial")
      prior_ws = described_class.new(prior_workflow)
      prior_ws.setup
      prior_workflow.start!; prior_workflow.fail!; prior_workflow.save!

      new_workflow = Workflow.create!(job: job, trigger_kind: "retry")
      new_ws = described_class.new(new_workflow)
      new_ws.setup  # fresh clone — sweeps prior

      # Simulate a retry-within-step: the workspace already exists.
      # Setting up again must NOT try to re-sweep (and re-stamp) siblings.
      prior_workflow.update_columns(cleaned_up_at: nil)  # reset to test idempotency
      FileUtils.mkdir_p(prior_ws.path)
      new_ws.setup
      expect(prior_ws.path).to exist
      expect(prior_workflow.reload.cleaned_up_at).to be_nil
    end

    it "does not sweep the current workflow's own workspace" do
      ws = described_class.new(workflow)
      ws.setup
      expect(workflow.reload.cleaned_up_at).to be_nil
      expect(workflow.workflow_workspace_events.where(event_type: "cleaned_up")).to be_empty
    end

    it "stamps cleaned_up_at on swept siblings so retry_available? becomes false" do
      prior_workflow = Workflow.create!(job: job, trigger_kind: "initial")
      prior_ws = described_class.new(prior_workflow)
      prior_ws.setup
      prior_workflow.start!; prior_workflow.fail!; prior_workflow.save!
      expect(prior_workflow.retry_available?).to eq(true)

      new_workflow = Workflow.create!(job: job, trigger_kind: "retry")
      described_class.new(new_workflow).setup

      expect(prior_workflow.reload.retry_available?).to eq(false)
    end

    it "sweeps multiple sibling workspaces (e.g. several failed retries)" do
      prior1 = Workflow.create!(job: job, trigger_kind: "initial")
      prior2 = Workflow.create!(job: job, trigger_kind: "retry")

      described_class.new(prior1).setup
      prior1.start!; prior1.fail!; prior1.save!

      # prior2's setup sweeps prior1 eagerly
      described_class.new(prior2).setup
      prior2.start!; prior2.fail!; prior2.save!

      expect(prior1.reload.cleaned_up_at).to be_present  # swept by prior2's setup

      # prior2's workspace still on disk; only swept when new_workflow starts
      prior2_path = described_class.path_for(prior2)
      expect(prior2_path).to exist

      new_workflow = Workflow.create!(job: job, trigger_kind: "retry")
      described_class.new(new_workflow).setup

      # prior2's path now gone too
      expect(prior2_path).not_to exist
    end
  end

  describe "#cleanup" do
    it "removes the workflow's path" do
      ws = described_class.new(workflow)
      ws.setup
      expect(ws.path).to exist
      ws.cleanup
      expect(ws.path).not_to exist
    end

    it "removes the job-scoped agent home" do
      ws = described_class.new(workflow)
      ws.setup
      agent_home = described_class.agent_home_for(workflow, "codex")
      FileUtils.mkdir_p(agent_home)
      ws.cleanup
      expect(agent_home).not_to exist
    end

    it "is idempotent on a missing path" do
      ws = described_class.new(workflow)
      ws.cleanup
      expect(described_class.path_for(workflow)).not_to exist
    end
  end

  describe ".local_diff_for" do
    it "returns nil when the workspace doesn't exist" do
      expect(described_class.local_diff_for(workflow)).to be_nil
    end

    it "returns nil when the workflow isn't failed (e.g. queued)" do
      # workflow starts in queued state; no workspace needed
      expect(described_class.local_diff_for(workflow)).to be_nil
    end

    it "returns nil when cleaned_up_at is set" do
      ws = described_class.new(workflow)
      ws.setup
      workflow.start!; workflow.fail!; workflow.save!
      workflow.update_columns(cleaned_up_at: Time.current)
      expect(described_class.local_diff_for(workflow)).to be_nil
    end

    it "returns nil when workspace exists but has no changes vs default branch" do
      ws = described_class.new(workflow)
      ws.setup
      workflow.start!; workflow.fail!; workflow.save!
      expect(described_class.local_diff_for(workflow)).to be_nil
    end

    it "returns committed diff when there are commits ahead of the default branch" do
      ws = described_class.new(workflow)
      ws.setup
      File.write(ws.path.join("feature.rb"), "def greet; 'hello'; end\n")
      sh("git -C #{ws.path} add feature.rb")
      sh("git -C #{ws.path} commit -q -m 'Add greeting'")
      workflow.start!; workflow.fail!; workflow.save!

      result = described_class.local_diff_for(workflow)
      expect(result).not_to be_nil
      expect(result[:committed]).to include("feature.rb")
      expect(result[:uncommitted]).to be_empty
    end

    it "returns committed diff when the workspace has no local default-branch ref" do
      parent = Factories.job(repository: repository, issue_number: 6)
      parent_branch = "syrus/issue-6-#{parent.id}"
      parent_worktree = Pathname.new(@data_root).join("workflows", "_diff_parent")
      sh("git clone -q file://#{bare_remote_dir} #{parent_worktree}")
      sh("git -C #{parent_worktree} checkout -q -b #{parent_branch}")
      File.write(parent_worktree.join("parent.rb"), "PARENT\n")
      sh("git -C #{parent_worktree} add .")
      sh("git -C #{parent_worktree} -c user.email=t@e -c user.name=t commit -q -m 'parent'")
      sh("git -C #{parent_worktree} push -q origin #{parent_branch}")
      FileUtils.rm_rf(parent_worktree)
      parent.update!(branch_name: parent_branch, pr_number: 6)
      JobDependency.create!(job: job, depends_on_job: parent, source: "manual", created_by_user: user)

      ws = described_class.new(workflow)
      ws.setup
      expect(sh("git -C #{ws.path} branch --list main").strip).to be_empty

      File.write(ws.path.join("feature.rb"), "def greet; 'hello'; end\n")
      sh("git -C #{ws.path} add feature.rb")
      sh("git -C #{ws.path} commit -q -m 'Add greeting'")
      workflow.start!; workflow.fail!; workflow.save!

      result = described_class.local_diff_for(workflow)
      expect(result).not_to be_nil
      expect(result[:committed]).to include("feature.rb")
    end

    it "returns uncommitted status when there are only unstaged files" do
      ws = described_class.new(workflow)
      ws.setup
      File.write(ws.path.join("wip.rb"), "# work in progress\n")
      workflow.start!; workflow.fail!; workflow.save!

      result = described_class.local_diff_for(workflow)
      expect(result).not_to be_nil
      expect(result[:committed]).to be_empty
      expect(result[:uncommitted]).to include("wip.rb")
    end

    it "returns both committed and uncommitted when both are present" do
      ws = described_class.new(workflow)
      ws.setup
      File.write(ws.path.join("committed.rb"), "# committed\n")
      sh("git -C #{ws.path} add committed.rb")
      sh("git -C #{ws.path} commit -q -m 'Done half'")
      File.write(ws.path.join("wip.rb"), "# wip\n")
      workflow.start!; workflow.fail!; workflow.save!

      result = described_class.local_diff_for(workflow)
      expect(result).not_to be_nil
      expect(result[:committed]).to include("committed.rb")
      expect(result[:uncommitted]).to include("wip.rb")
    end

    it "returns nil (swallows error) when git fails rather than raising" do
      # Workspace dir exists but isn't a git repo — git will error.
      bad_path = described_class.path_for(workflow)
      FileUtils.mkdir_p(bad_path)
      workflow.start!; workflow.fail!; workflow.save!
      expect { described_class.local_diff_for(workflow) }.not_to raise_error
      expect(described_class.local_diff_for(workflow)).to be_nil
    end
  end

  describe "Workflow terminal-state cleanup hook" do
    it "tears the workspace down when the Workflow transitions to succeeded" do
      ws = described_class.new(workflow)
      ws.setup
      expect(ws.path).to exist

      workflow.start!
      workflow.succeed!
      workflow.save!

      expect(ws.path).not_to exist
      expect(workflow.reload.workspace_lifecycle_state).to eq("cleaned_up")
      expect(workflow.workflow_workspace_events.order(:id).pluck(:event_type)).to eq(%w[created cleaned_up])
      expect(workflow.workflow_workspace_events.last).to have_attributes(
        actor: "workflow_workspace",
        reason: "workflow cleanup"
      )
    end

    it "preserves the only copy of a successful mutation when checkpoint publication failed" do
      ws = described_class.new(workflow)
      ws.setup
      File.write(ws.path.join("agent_work.rb"), "class AgentWork; end\n")
      sh("git -C #{ws.path} add agent_work.rb")
      sh("git -C #{ws.path} -c user.name=Test -c user.email=test@example.com commit -q -m 'Agent work'")
      head_sha = sh("git -C #{ws.path} rev-parse HEAD").strip
      step = workflow.steps.create!(kind: "implement", position: 0, state: "succeeded")
      run = step.runs.create!(job: job, user: user, trigger_kind: "initial", state: "succeeded", head_sha: head_sha)
      RunCheckpoint.create!(run: run, workflow: workflow, step: step, job: job, repository: repository,
        user: user, step_kind: "implement", commit_sha: head_sha, remote_ref: RunCheckpoint.remote_ref_for(run),
        status: "failed", error_message: "provider unavailable")

      expect(described_class.cleanup_for(workflow)).to eq(false)
      expect(ws.path.join("agent_work.rb")).to exist
      expect(workflow.reload.cleaned_up_at).to be_nil
    end

    describe "an undurable stack_agent_rebase head" do
      def stack_rebase_workspace
        ws = described_class.new(workflow)
        ws.setup
        step = workflow.steps.create!(kind: "stack_agent_rebase", position: 0, state: "succeeded")
        step.runs.create!(job: job, user: user, trigger_kind: "stack_rebase", state: "succeeded",
                          head_sha: sh("git -C #{ws.path} rev-parse HEAD").strip)
        ws
      end

      it "is cleaned up once the Job is closed" do
        ws = stack_rebase_workspace
        job.update_columns(state: "closed")

        expect(described_class.cleanup_for(workflow.reload)).not_to eq(false)
        expect(ws.path).not_to exist
        expect(workflow.reload.cleaned_up_at).to be_present
      end

      it "is still deferred while the Job is open" do
        ws = stack_rebase_workspace

        expect(described_class.cleanup_for(workflow)).to eq(false)
        expect(ws.path).to exist
        expect(workflow.reload.cleaned_up_at).to be_nil
      end

      it "is removed by a forced local cleanup of an already cleaned-up workflow" do
        ws = stack_rebase_workspace
        workflow.update_columns(cleaned_up_at: 1.hour.ago)

        expect(described_class.cleanup_for(workflow.reload, force_local: true)).not_to eq(false)
        expect(ws.path).not_to exist
      end
    end

    it "does NOT tear the workspace down on Workflow.fail! (deferred for Retry-from-failed-step)" do
      ws = described_class.new(workflow)
      ws.setup
      workflow.start!
      workflow.fail!
      workflow.save!
      # Workspace stays on disk so the operator can use
      # Retry-step command. cleaned_up_at stays nil.
      expect(ws.path).to exist
      expect(workflow.reload.cleaned_up_at).to be_nil
    end

    it "WorkflowWorkspacePruneJob eventually cleans up failed workflows past retention" do
      ws = described_class.new(workflow)
      ws.setup
      workflow.start!
      workflow.fail!
      workflow.update!(finished_at: (WorkflowWorkspacePruneJob::RETAIN_AFTER_FAILURE + 1.day).ago)
      WorkflowWorkspacePruneJob.perform_now
      expect(ws.path).not_to exist
      expect(workflow.reload.cleaned_up_at).to be_present
      expect(workflow.workflow_workspace_events.last.event_type).to eq("cleaned_up")
    end

    it "tears the workspace down on Workflow.cancel!" do
      ws = described_class.new(workflow)
      ws.setup
      workflow.cancel!
      workflow.save!
      expect(ws.path).not_to exist
    end

    it "logs cleanup start/end to the latest run's JobLog when a run exists" do
      step = workflow.steps.create!(kind: "implement", position: 0)
      run  = step.runs.create!(job: job, trigger_kind: "initial", state: "succeeded",
                               started_at: 1.minute.ago, finished_at: Time.current)

      ws = described_class.new(workflow)
      ws.setup
      workflow.start!
      workflow.succeed!
      workflow.save!

      log_chunks = run.job_logs.reload.pluck(:chunk)
      expect(log_chunks).to include(a_string_matching(/cleanup starting/))
      expect(log_chunks).to include(a_string_matching(/cleanup complete/))
    end

    it "cleanup_for does not stamp cleaned_up_at when rm_rf silently leaves the directory" do
      ws = described_class.new(workflow)
      ws.setup
      ws_path = ws.path

      # Simulate rm_rf running without actually removing the directory.
      allow(FileUtils).to receive(:rm_rf).and_call_original
      allow(FileUtils).to receive(:rm_rf).with(ws_path.to_s) { nil }

      described_class.cleanup_for(workflow)

      expect(ws_path).to exist
      expect(workflow.reload.cleaned_up_at).to be_nil
    end

    it "cleanup_for does not remove a workspace while a spawned process is still running" do
      step = workflow.steps.create!(kind: "implement", position: 0, state: "succeeded",
                                    started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      run = step.runs.create!(job: job, trigger_kind: "initial", state: "succeeded",
                              started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      SpawnedProcess.create!(
        kind: "agent",
        command: "codex exec",
        hostname: "worker-a",
        started_at: 2.minutes.ago,
        run: run,
        workflow: workflow
      )
      ws = described_class.new(workflow)
      ws.setup

      expect(described_class.cleanup_for(workflow)).to eq(false)

      expect(ws.path).to exist
      expect(workflow.reload.cleaned_up_at).to be_nil
    end

    it "defers rm_rf while a live process still holds the workspace's advisory lock" do
      # Simulates the race the fix closes: a subprocess (e.g. mid `git
      # push`) is still alive on disk even though its Run/Step/Workflow
      # rows already look terminal to cleanup_blocked_by_active_descendants?
      # (a stale-heartbeat reconciler repair, or a plain race). The OS-level
      # flock is the only signal left that can catch this.
      ws = described_class.new(workflow)
      ws.setup

      lock_path = described_class.lock_path_for(workflow)
      # ProcessRunner mkdir_p's the lock directory before opening the sentinel;
      # the lock lives beside the workspaces rather than inside one, so that
      # directory is not created by setup.
      FileUtils.mkdir_p(lock_path.dirname)
      lock_file = File.open(lock_path, File::CREAT | File::RDWR)
      lock_file.flock(File::LOCK_EX)

      begin
        expect(described_class.cleanup_for(workflow)).to eq(false)
        expect(ws.path).to exist
        expect(workflow.reload.cleaned_up_at).to be_nil
      ensure
        lock_file.flock(File::LOCK_UN)
        lock_file.close
      end

      expect(described_class.cleanup_for(workflow)).not_to eq(false)
      expect(ws.path).not_to exist
      expect(workflow.reload.cleaned_up_at).to be_present
    end

    # setup takes a per-Workflow preparation lock beside the workspaces. Cleanup
    # removed the workspace and its advisory lock file but left this one, so
    # every Workflow that ever prepared a workspace kept an empty file under
    # .preparation-locks forever: unbounded inode growth on every worker.
    it "removes the Workflow's preparation lock file with its workspace" do
      ws = described_class.new(workflow)
      ws.setup
      preparation_lock = described_class.preparation_lock_path_for(workflow)
      expect(preparation_lock).to exist

      expect(described_class.cleanup_for(workflow)).not_to eq(false)

      expect(ws.path).not_to exist
      expect(preparation_lock).not_to exist
    end

    it "holds the exclusive lock through rm_rf itself, not just the pre-delete check" do
      # Closes a check-then-act gap: if cleanup_for released the lock right
      # after confirming no one held it, a new ProcessRunner could acquire
      # the shared lock and start operating on the directory in the window
      # between that check and the actual delete. Prove the lock is still
      # held (a fresh exclusive attempt fails) at the moment rm_rf runs.
      ws = described_class.new(workflow)
      ws.setup
      ws_path = ws.path
      lock_path = described_class.lock_path_for(workflow)
      lock_held_during_delete = nil

      allow(FileUtils).to receive(:rm_rf).and_wrap_original do |original, *args|
        if args.first == ws_path.to_s
          probe = File.open(lock_path, File::CREAT | File::RDWR)
          lock_held_during_delete = !probe.flock(File::LOCK_EX | File::LOCK_NB)
          probe.close
        end
        original.call(*args)
      end

      expect(described_class.cleanup_for(workflow)).not_to eq(false)

      expect(lock_held_during_delete).to eq(true)
      expect(ws_path).not_to exist
      expect(workflow.reload.cleaned_up_at).to be_present
    end

    it "doesn't blow up the state transition if cleanup raises" do
      ws = described_class.new(workflow)
      ws.setup
      ws_path = ws.path.to_s
      # Scope the failure narrowly to the workspace path so the test's
      # own teardown (which also rm_rf's tmp directories) isn't
      # affected.
      allow(FileUtils).to receive(:rm_rf).and_call_original
      allow(FileUtils).to receive(:rm_rf).with(ws_path).and_raise(StandardError, "permissions")
      workflow.start!
      expect { workflow.succeed!; workflow.save! }.not_to raise_error
      expect(workflow.reload).to be_succeeded
    end
  end

  def seed_remote(bare_path)
    Dir.mktmpdir("syrus-wfws-seed") do |seed|
      sh("git init -q -b main #{seed}")
      sh("git -C #{seed} commit --allow-empty -q -m 'initial' --author='Seed <s@e>'")
      FileUtils.mkdir_p(bare_path.dirname)
      sh("git clone -q --bare #{seed} #{bare_path}")
    end
  end

  # Publishes a branch on the fixture remote, the way merge_train_build now
  # publishes an integration branch it has just assembled.
  def seed_remote_branch(branch, message)
    Dir.mktmpdir("syrus-wfws-branch") do |work|
      sh("git clone -q #{bare_remote_dir} #{work}")
      sh("git -C #{work} checkout -q -b #{branch}")
      File.write(File.join(work, "integration.txt"), message)
      sh("git -C #{work} add integration.txt")
      sh("git -C #{work} commit -q -m '#{message}'")
      sh("git -C #{work} push -q origin #{branch}")
    end
  end

  def git_with_ls_remote_stubs(stubs)
    real_git = GitRunner.new
    Object.new.tap do |git|
      git.define_singleton_method(:run) { |*args, **kwargs| real_git.run(*args, **kwargs) }
      git.define_singleton_method(:configure_author) { |identity, chdir:| real_git.configure_author(identity, chdir: chdir) }

      allow(git).to receive(:run) do |*args, **kwargs|
        if args.first == "ls-remote"
          ref = args.find { |arg| arg.to_s.start_with?("refs/") }
          if stubs.key?(ref)
            stubbed = stubs.fetch(ref)
            raise stubbed if stubbed.is_a?(Exception)

            stubbed
          else
            real_git.run(*args, **kwargs)
          end
        else
          real_git.run(*args, **kwargs)
        end
      end
    end
  end

  def write_bare_config(syrus_yml)
    Dir.mktmpdir("syrus-wfws-config") do |work|
      sh("git init -q -b main #{work}")
      File.write(File.join(work, ".syrus.yml"), syrus_yml)
      sh("git -C #{work} add .syrus.yml")
      sh("git -C #{work} commit -q -m 'configure delivery'")

      clone_path = RepositoryBareClone.path_for(repository)
      FileUtils.rm_rf(clone_path)
      FileUtils.mkdir_p(clone_path.dirname)
      sh("git clone -q --bare #{work} #{clone_path}")
      sh("git --git-dir=#{clone_path} remote set-url origin #{repository.remote_url}")
    end
  end

  def run_git(path, *args)
    sh("git -C #{path} #{args.join(' ')}")
  end

  def current_branch(workspace)
    sh("git -C #{workspace.path} rev-parse --abbrev-ref HEAD").strip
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

  describe ".base_ref_for" do
    it "uses origin/<default> for a non-fork job" do
      expect(described_class.base_ref_for(job)).to eq("origin/main")
    end

    it "uses origin/<effective_base_branch> for a stacked non-fork job" do
      parent = Factories.job_record(repository: repository, state: "implemented", branch_name: "syrus/direct-parent", pr_number: 41)
      child = Factories.job_record(repository: repository, parent_job: parent)

      expect(child.effective_base_branch).to eq("syrus/direct-parent")
      expect(described_class.base_ref_for(child)).to eq("origin/syrus/direct-parent")
    end

    it "uses the fetched upstream ref for a fork job basing on its upstream" do
      upstream = Factories.repository(user: user, owner: "upstream-org", name: "widgets", default_branch: "main")
      fork_repo = Factories.repository(user: user, owner: "fork-user", name: "widgets", default_branch: "main", upstream_repository: upstream)
      fork_job = Factories.job_record(repository: fork_repo)

      expect(fork_job.base_on_upstream_default?).to be(true)
      expect(described_class.base_ref_for(fork_job)).to eq("upstream/main")
    end

    it "uses the open parent branch when RebaseTarget would stack a job with a target_branch override" do
      parent = Factories.job_record(repository: repository, state: "implemented", branch_name: "syrus/direct-parent", pr_number: 41)
      child = Factories.job_record(repository: repository, parent_job: parent, target_branch: "release/4.2")

      expect(child.effective_base_branch).to eq("release/4.2")
      expect(RebaseTarget.branch_for(job: child)).to eq("syrus/direct-parent")
      expect(described_class.base_ref_for(child)).to eq("origin/syrus/direct-parent")
    end

    it "does not use a foreign dependency branch as the base ref" do
      other_repo = Factories.repository(user: user, owner: "other", name: "api")
      dependency = Factories.job_record(
        repository: other_repo,
        state: "implemented",
        branch_name: "syrus/direct-parent",
        pr_number: 41
      )
      dependency.runs.create!(trigger_kind: "initial", state: "succeeded", head_sha: "a" * 40)
      child = Factories.job_record(repository: repository, parent_job: dependency)
      Factories.legacy_job_dependency(job: child, depends_on_job: dependency)

      expect(child.effective_base_branch).to eq(repository.default_branch)
      expect(RebaseTarget.branch_for(job: child)).to eq(repository.default_branch)
      expect(described_class.base_ref_for(child)).to eq("origin/#{repository.default_branch}")
    end
  end

  describe ".cleanable_here? / worker affinity" do
    def live_worker!(hostname)
      InstanceVersion.create!(hostname: hostname, role: "worker", version: "x",
                              started_at: Time.current, last_heartbeat_at: Time.current)
    end

    def live_worker_queue!(queue_name, hostname: "worker-other")
      ensure_solid_queue_test_tables!
      SolidQueue::Process.create!(
        hostname: hostname,
        kind: "worker",
        last_heartbeat_at: Time.current,
        metadata: { "queues" => [ queue_name, "runs" ] },
        name: "#{hostname}:1",
        pid: 456,
        created_at: Time.current
      )
    end

    it "is cleanable when no worker hostname was recorded (legacy / single-worker)" do
      expect(described_class.cleanable_here?(workflow)).to be(true)
    end

    it "is cleanable on the pod that ran the workflow" do
      allow(SyrusVersion).to receive(:hostname).and_return("worker-me")
      workflow.update_column(:worker_hostname, "worker-me")

      expect(described_class.cleanable_here?(workflow)).to be(true)
    end

    it "is NOT cleanable when another LIVE worker pod owns it (local-disk multi-worker)" do
      allow(SyrusVersion).to receive(:hostname).and_return("worker-me")
      workflow.update_column(:worker_hostname, "worker-other")
      live_worker!("worker-other")

      expect(described_class.cleanable_here?(workflow)).to be(false)
    end

    it "is NOT cleanable when another live storage root owns it" do
      allow(WorkerStorageIdentity).to receive(:queue_key).and_return("storage-me")
      workflow.update_column(:worker_storage_key, "storage-other")
      live_worker_queue!("resume-storage-other")

      expect(described_class.cleanable_here?(workflow)).to be(false)
    end

    it "is NOT cleanable while a remote owner is only briefly past the liveness window" do
      allow(WorkerStorageIdentity).to receive(:queue_key).and_return("storage-me")
      workflow.update_columns(worker_hostname: "worker-other", worker_storage_key: "storage-other")
      InstanceVersion.create!(hostname: "worker-other", role: "worker", version: "x",
                              started_at: 1.hour.ago, last_heartbeat_at: 4.minutes.ago)

      expect(described_class.cleanable_here?(workflow)).to be(false)
    end

    it "is cleanable once the remote owner has been silent past the gone-after window" do
      allow(WorkerStorageIdentity).to receive(:queue_key).and_return("storage-me")
      workflow.update_columns(worker_hostname: "worker-other", worker_storage_key: "storage-other")
      InstanceVersion.create!(hostname: "worker-other", role: "worker", version: "x",
                              started_at: 2.hours.ago, last_heartbeat_at: 45.minutes.ago)

      expect(described_class.cleanable_here?(workflow)).to be(true)
    end

    it "is cleanable when this storage root owns it even if the pod hostname changed" do
      allow(SyrusVersion).to receive(:hostname).and_return("worker-new")
      allow(WorkerStorageIdentity).to receive(:queue_key).and_return("storage-shared")
      workflow.update_columns(worker_hostname: "worker-old", worker_storage_key: "storage-shared")

      expect(described_class.cleanable_here?(workflow)).to be(true)
    end

    it "IS cleanable when the recorded host is not a live worker (single-host recreate / dead pod)" do
      # Docker-compose: the worker container is recreated on update with a new
      # hostname, but the shared volume + workspace persist and must be cleaned.
      allow(SyrusVersion).to receive(:hostname).and_return("worker-new")
      workflow.update_column(:worker_hostname, "worker-old-container")

      expect(described_class.cleanable_here?(workflow)).to be(true)
    end

    it "cleanup_for skips (no rm_rf, no cleaned_up_at stamp) only for another live pod's workflow" do
      allow(SyrusVersion).to receive(:hostname).and_return("worker-me")
      workflow.update_column(:worker_hostname, "worker-other")
      live_worker!("worker-other")
      dir = described_class.path_for(workflow)
      FileUtils.mkdir_p(dir)

      described_class.cleanup_for(workflow)

      expect(dir).to exist
      expect(workflow.reload.cleaned_up_at).to be_nil
    end
  end
end
