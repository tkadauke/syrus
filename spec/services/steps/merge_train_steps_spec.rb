require "rails_helper"
require "ostruct"
require "tmpdir"

RSpec.describe "Steps::MergeTrain*", :ci_only do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", auto_merge_enabled: true) }
  let(:epic) { Factories.epic(user: user, repository: repository) }

  def member_job(issue_number:, state: "landing", kind: "issue")
    identifier = issue_number || 900
    Factories.job_record(
      user: user, repository: repository, epic: epic,
      issue_number: issue_number, state: state, kind: kind,
      pr_number: 500 + identifier, branch_name: "syrus/issue-#{identifier}"
    ).tap do |job|
      job.runs.create!(trigger_kind: "initial", agent_provider: job.agent_provider, head_sha: "member-head-#{identifier}")
    end
  end

  def build_train(members)
    train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master",
                              integration_branch: "syrus/merge-train-epic-#{epic.id}-x")
    members.each_with_index { |job, i| MergeTrainMember.create!(merge_train: train, job: job, position: i) }
    train
  end

  # Simulates Steps::MergeTrainBuild#record_member_commits! having already
  # run for this member, which is what Steps::MergeTrainLand#reconcile_members!
  # now requires as positive evidence before closing a member pr_merged.
  def record_landed_commit!(job, sha:)
    LandedCommit.create!(landable: job, sha: sha, kind: "implementation", position: 0)
  end

  def step_handler(klass, kind, train, owner_job)
    artifacts = { "merge_train_id" => train.id }
    artifacts["merge_train_base_sha"] = "basesha123" if kind == "merge_train_land"
    workflow = Workflow.create!(job: owner_job, trigger_kind: "merge_train", artifacts: artifacts)
    step = Step.create!(workflow: workflow, kind: kind, position: 0)
    run = Run.create!(job: owner_job, step: step, trigger_kind: "merge_train")
    klass.new(run)
  end

  def select_count(table)
    queries = 0
    subscriber = lambda do |event|
      queries += 1 if event.payload[:sql].match?(/\bFROM ["`]?#{table}\b/i) && !event.payload[:cached]
    end
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { yield }
    queries
  end

  def stub_git(handler, head: "intsha999", base: "basesha123")
    workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "x")
    git = instance_double(GitRunner)
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(handler).to receive(:quiet_git).and_return(git) if handler.respond_to?(:quiet_git, true)
    # Per-member LandedCommit capture calls "rev-parse <integration branch>"
    # before/after each member is integrated; default both calls to the same
    # unstubbed value so previous_tip == new_tip and no commit gets recorded
    # unless a spec stubs a specific sequence to exercise that behavior.
    allow(git).to receive(:run) do |*args|
      args.first == "rev-parse" ? "unstubbed-rev-parse-sha\n" : nil
    end
    allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/ws").and_return("#{head}\n")
    allow(git).to receive(:run).with("rev-parse", "HEAD^{tree}", chdir: "/tmp/ws").and_return("treesha123\n")
    allow(git).to receive(:run).with("rev-parse", "FETCH_HEAD", chdir: "/tmp/ws").and_return("#{base}\n")
    git
  end

  def stub_reconcile_handler(handler, head_values:, status: "", step_diff: "")
    workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "x")
    git = instance_double(GitRunner)
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(handler).to receive(:head_sha).and_return(*head_values)
    allow(handler).to receive(:run_agent)
    allow(handler).to receive(:assert_branch_history_intact!)
    allow(handler).to receive(:diff_against_sha).and_return(step_diff)
    allow(RunCheckpointPublisher).to receive(:publish!)
    allow(git).to receive(:run)
    allow(git).to receive(:configure_author)
    allow(git).to receive(:run).with("status", "--porcelain", chdir: "/tmp/ws").and_return(status)
    git
  end

  def octokit_error(error_class, status:, message:)
    error_class.new(status: status, body: { message: message })
  end

  describe Steps::MergeTrainAssemble do
    it "validates members are landing and names the integration branch" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
      [ a, b ].each_with_index { |j, i| MergeTrainMember.create!(merge_train: train, job: j, position: i) }

      step_handler(described_class, "merge_train_assemble", train, b).call

      expect(train.reload.integration_branch).to eq("syrus/merge-train-epic-#{epic.id}-#{train.id}")
    end

    # The dispatcher locks members into :landing, but this step's Run can be
    # claimed a while later and plenty can move one out in between. Failing the
    # train outright routed through LandingFailureHandler's else branch and
    # cleared every remaining member's approval -- seventeen trains, and an
    # operator re-approving Jobs that were never the problem. Nothing is
    # published at assemble time, so the honest outcome is "rebuild".
    it "asks for a rebuild when a member is no longer in :landing" do
      a = member_job(issue_number: 1, state: "approved")
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
      MergeTrainMember.create!(merge_train: train, job: a, position: 0)

      expect { step_handler(described_class, "merge_train_assemble", train, a).call }
        .to raise_error(Steps::Base::StepFailed) { |error|
          expect(error.problem.code).to eq("merge_train_rebuild_required")
          expect(error.evidence).to include(rebuild_reason: "members_not_landing", "member_job_ids" => [ a.id ])
        }
    end

    it "declares a rebuild-required problem so members keep their approval" do
      a = member_job(issue_number: 1, state: "approved")
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
      MergeTrainMember.create!(merge_train: train, job: a, position: 0)

      error = begin
        step_handler(described_class, "merge_train_assemble", train, a).call
      rescue Steps::Base::StepFailed => e
        e
      end

      expect(error.problem&.code).to eq("merge_train_rebuild_required")
      expect(error.problem.evidence).to include(rebuild_reason: "members_not_landing")
    end

    it "refuses a stale train when an upstream Epic dependency is incomplete" do
      upstream = Factories.epic(user: user, repository: repository, state: "in_progress", title: "Upstream")
      EpicDependency.create!(epic: epic, depends_on_epic: upstream, derived: false)
      a = member_job(issue_number: 1)
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
      MergeTrainMember.create!(merge_train: train, job: a, position: 0)

      error = begin
        step_handler(described_class, "merge_train_assemble", train, a).call
      rescue Steps::Base::StepFailed => e
        e
      end

      expect(error.problem&.code).to eq("merge_train_rebuild_required")
      expect(error.problem.evidence).to include(rebuild_reason: "epic_dependencies_incomplete", "epic_id" => epic.id)
    end

    it "refuses to run against a terminal train" do
      a = member_job(issue_number: 1, state: "approved")
      train = MergeTrain.create!(
        epic: epic,
        repository: repository,
        base_branch: "master",
        state: "failed",
        failure_reason: "merge_train failed",
        finished_at: 1.minute.ago
      )
      MergeTrainMember.create!(merge_train: train, job: a, position: 0, state: "failed")

      expect { step_handler(described_class, "merge_train_assemble", train, a).call }
        .to raise_error(Steps::Base::StepFailed) { |error|
          expect(error.problem.evidence).to include(rebuild_reason: "train_terminal", state: "failed")
        }
    end

    it "fails when an epic sibling is open but not yet approved" do
      a = member_job(issue_number: 1)
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
      MergeTrainMember.create!(merge_train: train, job: a, position: 0)
      straggler = Factories.job_record(
        user: user, repository: repository, epic: epic,
        issue_number: 2, state: "running", pr_number: 502
      )

      handler = step_handler(described_class, "merge_train_assemble", train, a)
      expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
        # The blocking job ID is exposed only in the operator diagnostic.
        expect(error.message).to match(/\b#{straggler.id}\b/)
      end
      expect(train.reload.integration_branch).to be_nil

      handler.workflow.set_artifact!("ejected_job_ids", [ straggler.id ])
      handler.call
      expect(train.reload.integration_branch).to be_present
    end

    it "does not block when the only non-member sibling is closed" do
      a = member_job(issue_number: 1)
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
      MergeTrainMember.create!(merge_train: train, job: a, position: 0)
      Factories.job_record(
        user: user, repository: repository, epic: epic,
        issue_number: 2, state: "closed", pr_number: 502
      )

      expect { step_handler(described_class, "merge_train_assemble", train, a).call }.not_to raise_error
      expect(train.reload.integration_branch).to be_present
    end

    it "does not block when the only non-member sibling is approved (waiting for a future train)" do
      a = member_job(issue_number: 1)
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
      MergeTrainMember.create!(merge_train: train, job: a, position: 0)
      Factories.job_record(
        user: user, repository: repository, epic: epic,
        issue_number: 2, state: "approved", pr_number: 502
      )

      expect { step_handler(described_class, "merge_train_assemble", train, a).call }.not_to raise_error
    end

    it "assembles a bundle-backed train without requiring an Epic" do
      a = Factories.job_record(
        user: user,
        repository: repository,
        epic: nil,
        issue_number: 1,
        state: "landing",
        pr_number: 501,
        branch_name: "syrus/issue-1"
      )
      b = Factories.job_record(
        user: user,
        repository: repository,
        epic: nil,
        issue_number: 2,
        state: "landing",
        pr_number: 502,
        branch_name: "syrus/issue-2"
      )
      train = MergeTrain.create!(repository: repository, base_branch: "master", priority: "medium")
      [ a, b ].each_with_index { |job, index| MergeTrainMember.create!(merge_train: train, job: job, position: index) }

      expect { step_handler(described_class, "merge_train_assemble", train, b).call }.not_to raise_error
      expect(train.reload.integration_branch).to eq("syrus/job-bundle-#{train.id}")
    end

    it "blocks on any unapproved Epic sibling" do
      a = member_job(issue_number: 1)
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
      MergeTrainMember.create!(merge_train: train, job: a, position: 0)
      sibling = Factories.job_record(
        user: user,
        repository: repository,
        epic: epic,
        issue_number: nil,
        kind: "direct",
        issue_title: "Reconciliation: #{epic.title}",
        state: "implemented"
      )

      handler = step_handler(described_class, "merge_train_assemble", train, a)
      expect { handler.call }.to raise_error(Steps::Base::StepFailed)
      expect(train.reload.integration_branch).to be_nil

      sibling.approve!(via: "operator")
      handler.call
      expect(train.reload.integration_branch).to be_present
    end
  end

  describe Steps::MergeTrainBuild do
    include RuntimeSourceHelpers

    let(:authenticated_fetch_url) { "https://token.example/acme/widgets.git" }

    before do
      client = GithubClient.new(user: user, access_token: "ghs_train")
      allow(GithubClient).to receive(:for).and_return(client)
      allow_any_instance_of(Repository).to receive(:authenticated_push_url).and_call_original
      allow_any_instance_of(Repository).to receive(:authenticated_push_url)
        .with("ghs_train")
        .and_return(authenticated_fetch_url)
    end

    # Regression. `integrate!` leaves a conflicted rebase in progress on
    # purpose when it hands a member to the agent. An attempt that dies before
    # that rebase is resolved leaves the index unmerged in a workspace later
    # attempts reuse, and from then on the build's first `git checkout -B`
    # exits 1 with "you need to resolve your current index first" -- naming
    # db/schema.rb, the file nearly every migration touches. This was the
    # largest single cause of merge-train failures, and because the checkout
    # dies before any member is touched it was still attributed to the
    # members' code.
    #
    # Real git here rather than the double: the point is that git itself
    # refuses the checkout in this state, which a stub cannot express.
    it "recovers a workspace whose index was left unmerged by an abandoned rebase" do
      Dir.mktmpdir("merge-train-poisoned-index") do |dir|
        sh = ->(cmd) { raise "setup failed: git #{cmd}" unless system("git -C #{dir} #{cmd} >/dev/null 2>&1") }
        system("git init --quiet -b main #{dir} >/dev/null 2>&1")
        sh.call("config user.email t@example.com")
        sh.call("config user.name T")
        FileUtils.mkdir_p(File.join(dir, "db"))

        File.write(File.join(dir, "db/schema.rb"), "base\n")
        sh.call("add .")
        sh.call("commit --quiet -m base")
        sh.call("checkout --quiet -b member")
        File.write(File.join(dir, "db/schema.rb"), "member\n")
        sh.call("commit --quiet -am member")
        sh.call("checkout --quiet main")
        File.write(File.join(dir, "db/schema.rb"), "main\n")
        sh.call("commit --quiet -am main")

        # Leave a conflicted rebase in flight, as an abandoned agent-assisted
        # member integration does.
        system("git -C #{dir} rebase member >/dev/null 2>&1")
        expect(File.read(File.join(dir, "db/schema.rb"))).to include("<<<<<<<")

        git = GitRunner.new
        expect { git.run("checkout", "-B", "syrus/job-bundle-x", "HEAD", chdir: dir) }
          .to raise_error(GitRunner::GitError) { |error| expect(error.exit_status).to eq(1) }

        job = member_job(issue_number: 1)
        train = build_train([ job ])
        handler = step_handler(described_class, "merge_train_build", train, job)
        allow(handler).to receive(:workspace).and_return(prepared_step_workspace(handler.workflow, path: Pathname.new(dir)))
        # Fetch both refs locally so recovery and the subsequent checkout use real git.
        sh.call("branch master main")
        sh.call("branch #{job.branch_name} main")
        allow_any_instance_of(Repository).to receive(:authenticated_push_url).and_return(dir)
        allow(git).to receive(:run).and_call_original
        allow(git).to receive(:run).with("push", any_args)
        allow(handler).to receive(:streaming_git).and_return(git)

        handler.call

        expect(train.reload.state).to eq("grading")
        expect(git.run("ls-files", "--unmerged", chdir: dir)).to be_blank

        expect { git.run("checkout", "-B", "syrus/job-bundle-x", "HEAD", chdir: dir) }.not_to raise_error
      end
    end

    it "refuses a changed fetched head on a confirmed repair" do
      job = member_job(issue_number: 1)
      train = build_train([ job ])
      train.members.first.update!(head_sha: "verified")
      handler = step_handler(described_class, "merge_train_build", train, job)
      handler.workflow.set_artifact!("rebuilt_from_train_id", 99)
      stub_git(handler, base: "changed")
      expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
        expect(error.problem.code).to eq("branch_diverged")
        expect(error.problem.evidence).to include(member_job_id: job.id, expected_sha: "verified", fetched_sha: "changed")
      end
      expect(train.members.first.head_sha).to eq("verified")
    end

    it "discards an unmerged index before starting the integration branch" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_build", train, a)
      git = stub_git(handler)
      allow(git).to receive(:run).with("ls-files", "--unmerged", chdir: "/tmp/ws")
        .and_return("100644 abc123 1\tdb/schema.rb\n100644 def456 2\tdb/schema.rb\n")
      allow(handler).to receive(:run_agent)

      handler.call

      expect(git).to have_received(:run).with("rebase", "--abort", chdir: "/tmp/ws")
      expect(git).to have_received(:run).with("merge", "--abort", chdir: "/tmp/ws")
      expect(git).to have_received(:run).with("cherry-pick", "--abort", chdir: "/tmp/ws")
      expect(git).to have_received(:run).with("reset", "--hard", chdir: "/tmp/ws")
      expect(git).to have_received(:run).with("checkout", "-B", train.integration_branch, "FETCH_HEAD", chdir: "/tmp/ws")
    end

    # The other half of the contract: a clean workspace must not be touched,
    # so this stays clear of the step's own deliberate abort_rebase! calls.
    it "leaves a clean workspace alone" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_build", train, a)
      git = stub_git(handler)
      allow(git).to receive(:run).with("ls-files", "--unmerged", chdir: "/tmp/ws").and_return("")
      allow(handler).to receive(:run_agent)

      handler.call

      expect(train.members.first.head_sha).to eq("basesha123")
      expect(git).not_to have_received(:run).with("reset", "--hard", chdir: "/tmp/ws")
      expect(git).not_to have_received(:run).with("merge", "--abort", chdir: "/tmp/ws")
    end

    def with_member_branches(handler, jobs, stacked: false)
      Dir.mktmpdir do |dir|
        remote = File.join(dir, "remote")
        checkout = File.join(dir, "checkout")
        git!(dir, "init", "-q", "-b", "master", remote)
        git!(remote, "commit", "--allow-empty", "-m", "base")
        jobs.each do |job|
          git!(remote, "checkout", "-b", job.branch_name, stacked ? "HEAD" : "master")
          write_file(remote, job.slug, job.branch_name)
          git!(remote, "add", job.slug)
          git!(remote, "commit", "-m", job.slug)
        end
        git!(dir, "init", "-q", checkout)
        git!(checkout, "config", "user.email", "t@example.test")
        git!(checkout, "config", "user.name", "Test")
        allow_any_instance_of(Repository).to receive(:authenticated_push_url).with("ghs_train").and_return(remote)
        allow(handler).to receive(:workspace).and_return(prepared_step_workspace(handler.workflow, path: Pathname.new(checkout)))
        allow(handler).to receive(:run_agent)
        result = yield remote

        train = MergeTrain.find(handler.workflow.artifact("merge_train_id"))
        expect(git!(remote, "rev-parse", train.integration_branch).strip).to eq(train.integration_sha)
        expect(handler.workflow.artifact("merge_train_base_sha")).to eq(git!(remote, "rev-parse", train.base_branch).strip)
        expect(git!(remote, "rev-list", "--merges", "master..#{train.integration_branch}")).to be_empty
        jobs.each do |job|
          expect(train.members.find_by!(job: job).head_sha).to eq(git!(remote, "rev-parse", job.branch_name).strip)
          expect(git!(remote, "show", "#{train.integration_branch}:#{job.slug}")).to eq(job.branch_name)
          commits = LandedCommit.where(landable: job).pluck(:sha)
          expect(commits).to include(git!(remote, "log", "-1", "--format=%H", train.integration_branch, "--", job.slug).strip)
        end
        expect(handler).not_to have_received(:run_agent)
        result
      end
    end

    it "rebases each member onto the integration tip (mechanically) and marks the train grading" do
      single = member_job(issue_number: 3)
      small = step_handler(described_class, "merge_train_build", build_train([ single ]), single)
      baseline = with_member_branches(small, [ single ]) { select_count("merge_train_members") { small.call } }

      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      handler = step_handler(described_class, "merge_train_build", train, b)
      with_member_branches(handler, [ a, b ]) do
        expect(select_count("merge_train_members") { handler.call }).to be <= baseline
      end
      expect(train.reload.state).to eq("grading")
    end

    # The integration branch is assembled in a workspace on node-local disk,
    # but the Runs that grade and land it are claimed by whichever worker is
    # free. Leaving the branch unpublished meant a Workflow that hopped
    # workers re-cloned, found nothing to check out, silently fell back to a
    # member branch, and graded that instead.
    it "publishes the integration branch and records it as the workspace's required branch" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_build", train, a)
      git = stub_git(handler)
      allow(handler).to receive(:run_agent)
      allow(git).to receive(:run)
        .with("ls-remote", "--heads", authenticated_fetch_url,
              "refs/heads/#{train.integration_branch}", chdir: "/tmp/ws")
        .and_return("previous123\trefs/heads/#{train.integration_branch}\n")
      BranchPublication.record!(branch_name: train.integration_branch, sha: "previous123")

      handler.call

      expect(git).to have_received(:run).with(
        "push", "--force-with-lease=refs/heads/#{train.integration_branch}:previous123", authenticated_fetch_url,
        "#{train.integration_branch}:refs/heads/#{train.integration_branch}", chdir: "/tmp/ws"
      )
      expect(git).to have_received(:run).with(
        "update-ref", "refs/remotes/origin/#{train.integration_branch}", "intsha999", chdir: "/tmp/ws"
      )
      expect(handler.workflow.artifact(WorkflowWorkspace::REQUIRED_BRANCH_ARTIFACT))
        .to eq(train.integration_branch)
    end

    it "refuses to publish when the integration branch moved to unrecorded work" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_build", train, a)
      git = stub_git(handler)
      allow(handler).to receive(:run_agent)
      allow(git).to receive(:run)
        .with("ls-remote", "--heads", authenticated_fetch_url,
              "refs/heads/#{train.integration_branch}", chdir: "/tmp/ws")
        .and_return("concurrent123\trefs/heads/#{train.integration_branch}\n")
      allow(BranchTruth).to receive(:classify).and_return(
        BranchTruth::Result.new(
          relation: :diverged, outcome: :ambiguous, local_sha: "intsha999", remote_sha: "concurrent123",
          base_sha: nil, local_fresh: nil, remote_fresh: nil, evidence: {}
        )
      )

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("merge_train_rebuild_required")
        expect(error.problem.evidence).to include(rebuild_reason: "integration_head_foreign", relation: "diverged")
      }
      expect(git).not_to have_received(:run).with("push", any_args)
    end

    it "records per-member LandedCommit rows with no cross-member bleed" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      handler = step_handler(described_class, "merge_train_build", train, b)
      git = stub_git(handler)
      allow(handler).to receive(:run_agent)
      # member a is integrated first (previous tip -> a's new tip), then
      # member b (a's tip -> b's new tip) - four rev-parse calls in order.
      allow(git).to receive(:run)
        .with("rev-parse", train.integration_branch, chdir: "/tmp/ws")
        .and_return("base000\n", "a222\n", "a222\n", "b444\n")
      allow(git).to receive(:run)
        .with("rev-list", "--reverse", "base000..a222", chdir: "/tmp/ws")
        .and_return("a-commit-1\na-commit-2\n")
      allow(git).to receive(:run)
        .with("rev-list", "--reverse", "a222..b444", chdir: "/tmp/ws")
        .and_return("b-commit-1\n")

      handler.call

      a_rows = LandedCommit.where(landable: a).order(:position)
      b_rows = LandedCommit.where(landable: b).order(:position)
      expect(a_rows.pluck(:sha, :position)).to eq([ [ "a-commit-1", 0 ], [ "a-commit-2", 1 ] ])
      expect(b_rows.pluck(:sha, :position)).to eq([ [ "b-commit-1", 0 ] ])
      expect(a_rows.pluck(:kind).uniq).to eq([ "implementation" ])
      expect(b_rows.pluck(:kind).uniq).to eq([ "implementation" ])
      expect(LandedCommit.where(sha: %w[a-commit-1 a-commit-2 b-commit-1]).map(&:landable)).to match_array([ a, a, b ])
    end

    it "does not fail the build when recording landed commits errors" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_build", train, a)
      git = stub_git(handler)
      allow(handler).to receive(:run_agent)
      allow(git).to receive(:run)
        .with("rev-parse", train.integration_branch, chdir: "/tmp/ws")
        .and_return("base000\n", "a222\n")
      allow(git).to receive(:run)
        .with("rev-list", "--reverse", "base000..a222", chdir: "/tmp/ws")
        .and_raise(GitRunner::GitError.new([ "rev-list" ], 1, "boom"))

      expect { handler.call }.not_to raise_error
      expect(LandedCommit.where(landable: a)).to be_empty
      expect(train.reload.state).to eq("grading")
    end

    it "does not treat a successful landing no-op as a replayable repair" do
      a = member_job(issue_number: 1)
      workflow = Workflow.create!(job: a, trigger_kind: "merge_train")
      repair_step = workflow.steps.create!(kind: "landing_fix", position: 1, state: "succeeded")
      repair_step.runs.create!(
        job: a,
        trigger_kind: "merge_train",
        state: "succeeded",
        base_sha: "unchanged-head",
        head_sha: "unchanged-head"
      )

      expect(MergeTrainFixReplay.successful_repair_runs(workflow)).to be_empty
    end

    it "replays successful repairs after terminal grader exhaustion using the repository failure rung" do
      AppSetting.current.update!(merge_train_failure_policy: "restart")
      stub_repository_content(repository, files: {
        SyrusYml::CONFIG_FILE => "merge_train:\n  failure_policy:\n    - keep_fixes\n    - keep_assembly\n    - restart\n"
      })
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      source_train = MergeTrain.create!(
        epic: epic,
        repository: repository,
        base_branch: "master",
        integration_branch: "syrus/merge-train-old",
        integration_sha: "oldint999",
        state: "failed",
        failure_reason: "loop_exhausted_after_grader_failure",
        finished_at: Time.current
      )
      [ a, b ].each_with_index { |job, i| MergeTrainMember.create!(merge_train: source_train, job: job, position: i) }
      source_workflow = Workflow.create!(
        job: b,
        trigger_kind: "merge_train",
        state: "failed",
        artifacts: {
          "merge_train_id" => source_train.id,
          "merge_train_base_sha" => "oldbase123"
        },
        failure_reason: source_train.failure_reason
      )
      [
        [ "old-member-b", "repair-1" ],
        [ "repair-1", "repair-2" ],
        [ "repair-2", "repair-3" ],
        [ "repair-3", "detached-repair" ]
      ].each_with_index do |(base_sha, head_sha), index|
        repair_step = source_workflow.steps.create!(kind: "landing_fix", position: index + 1, state: "succeeded")
        repair_step.runs.create!(job: b, trigger_kind: "merge_train", state: "succeeded",
          base_sha: base_sha, head_sha: head_sha)
      end
      failed_step = source_workflow.steps.create!(kind: "grader_collect", position: 5, state: "failed")
      failed_run = failed_step.runs.create!(job: b, trigger_kind: "merge_train", state: "failed",
        agent_outcome: "grader_failure")
      RunFailureClassification.create!(run: failed_run, classification: "grader_failure", retryable: false,
        classified_at: Time.current)
      LandedCommit.create!(landable: a, sha: "old-member-a", kind: "implementation", position: 0)
      LandedCommit.create!(landable: b, sha: "old-member-b", kind: "implementation", position: 0)
      train = build_train([ a, b ])
      handler = step_handler(described_class, "merge_train_build", train, b)
      handler.workflow.set_artifact!(MergeTrainFixReplay::SOURCE_TRAIN_ARTIFACT, source_train.id)
      git = stub_git(handler, base: "newbase456")
      allow(handler).to receive(:run_agent)
      allow(git).to receive(:run)
        .with("rev-list", "--reverse", "oldbase123..oldint999", chdir: "/tmp/ws")
        .and_return("old-member-a\nold-member-b\nrepair-1\nunrelated\nrepair-2\nrepair-3\n")

      handler.call

      expect(git).to have_received(:run).with("fetch", authenticated_fetch_url, "refs/heads/master", chdir: "/tmp/ws")
      expect(git).to have_received(:run).with("fetch", authenticated_fetch_url, "refs/heads/syrus/merge-train-old", chdir: "/tmp/ws")
      %w[repair-1 repair-2 repair-3].each do |sha|
        expect(git).to have_received(:run).with("cherry-pick", sha, chdir: "/tmp/ws")
      end
      expect(git).not_to have_received(:run).with("cherry-pick", "unrelated", chdir: "/tmp/ws")
      expect(handler.workflow.artifact(MergeTrainFixReplay::STATUS_ARTIFACT)).to include(
        "status" => "replayed",
        "source_train_id" => source_train.id,
        "commit_shas" => %w[repair-1 repair-2 repair-3],
        "discovered" => include(
          hash_including("sha" => "repair-1", "reason" => "successful landing_fix run head"),
          hash_including("sha" => "repair-2", "reason" => "successful landing_fix run head"),
          hash_including("sha" => "repair-3", "reason" => "successful landing_fix run head")
        ),
        "skipped" => include(hash_including("sha" => "unrelated", "reason" => "not produced by a successful landing_fix run"))
      )
      expect(handler.workflow.artifact(MergeTrainFixReplay::STATUS_ARTIFACT).fetch("rejected")).to include(
        hash_including(
          "sha" => "detached-repair",
          "reason" => "successful landing_fix run head is not reachable from the recorded source integration range"
        )
      )
      expect(train.reload.integration_sha).to eq("intsha999")
    end

    it "aborts a conflicting repair replay and leaves the rebuilt member assembly clean" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_fixes")
      a = member_job(issue_number: 1)
      source_train = MergeTrain.create!(
        epic: epic,
        repository: repository,
        base_branch: "master",
        integration_branch: "syrus/merge-train-old",
        integration_sha: "oldint999",
        state: "failed",
        failure_reason: "merge_train: base moved from oldbase123 to newbase456; rebuild required",
        finished_at: Time.current
      )
      MergeTrainMember.create!(merge_train: source_train, job: a, position: 0)
      source_workflow = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        state: "failed",
        artifacts: {
          "merge_train_id" => source_train.id,
          "merge_train_base_sha" => "oldbase123",
          "merge_train_stale_base" => { "reason" => "base_moved" }
        },
        failure_reason: source_train.failure_reason
      )
      repair_step = source_workflow.steps.create!(kind: "landing_fix", position: 1, state: "succeeded")
      repair_step.runs.create!(job: a, trigger_kind: "merge_train", state: "succeeded",
        base_sha: "old-member-a", head_sha: "repair-2")
      LandedCommit.create!(landable: a, sha: "old-member-a", kind: "implementation", position: 0)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_build", train, a)
      handler.workflow.set_artifact!(MergeTrainFixReplay::SOURCE_TRAIN_ARTIFACT, source_train.id)
      git = stub_git(handler, base: "newbase456")
      allow(handler).to receive(:run_agent)
      allow(git).to receive(:run)
        .with("rev-list", "--reverse", "oldbase123..oldint999", chdir: "/tmp/ws")
        .and_return("old-member-a\nrepair-1\nrepair-2\n")
      allow(git).to receive(:run)
        .with("cherry-pick", "repair-1", chdir: "/tmp/ws")
        .and_return(nil)
      allow(git).to receive(:run)
        .with("cherry-pick", "repair-2", chdir: "/tmp/ws")
        .and_raise(GitRunner::GitError.new([ "cherry-pick", "repair-2" ], 1, "conflict"))

      handler.call

      expect(git).to have_received(:run).with("cherry-pick", "--abort", chdir: "/tmp/ws")
      expect(git).to have_received(:run).with("reset", "--hard", "intsha999", chdir: "/tmp/ws")
      expect(handler.workflow.artifact(MergeTrainFixReplay::STATUS_ARTIFACT)).to include(
        "status" => "conflicted"
      )
      expect(train.reload.state).to eq("grading")
    end

    it "does not replay previous repairs when the rebuilt member set changed" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_fixes")
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      source_train = MergeTrain.create!(
        epic: epic,
        repository: repository,
        base_branch: "master",
        integration_branch: "syrus/merge-train-old",
        integration_sha: "oldint999",
        state: "failed",
        failure_reason: "merge_train: base moved from oldbase123 to newbase456; rebuild required",
        finished_at: Time.current
      )
      MergeTrainMember.create!(merge_train: source_train, job: a, position: 0)
      source_workflow = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        state: "failed",
        artifacts: {
          "merge_train_id" => source_train.id,
          "merge_train_base_sha" => "oldbase123",
          "merge_train_stale_base" => { "reason" => "base_moved" }
        },
        failure_reason: source_train.failure_reason
      )
      repair_step = source_workflow.steps.create!(kind: "landing_fix", position: 1, state: "succeeded")
      repair_step.runs.create!(job: a, trigger_kind: "merge_train", state: "succeeded",
        base_sha: "old-member-a", head_sha: "repair-1")
      train = build_train([ a, b ])
      handler = step_handler(described_class, "merge_train_build", train, b)
      handler.workflow.set_artifact!(MergeTrainFixReplay::SOURCE_TRAIN_ARTIFACT, source_train.id)
      git = stub_git(handler, base: "newbase456")
      allow(handler).to receive(:run_agent)

      handler.call

      expect(git).not_to have_received(:run).with("cherry-pick", anything, any_args)
      expect(handler.workflow.artifact(MergeTrainFixReplay::STATUS_ARTIFACT)).to include(
        "status" => "skipped",
        "reason" => "member set changed"
      )
    end

    it "refreshes the installation token and retries when GitHub rejects an authenticated fetch" do
      AppSetting.current.update!(github_app_id: 123, github_app_private_key_pem: "stub-pem")
      allow(GithubAppClient).to receive(:app_jwt).and_return("app-jwt")
      installation = Factories.installation(
        user: user,
        github_installation_id: 987,
        cached_token: "ghs_expired",
        cached_token_expires_at: 30.minutes.from_now
      )
      repository.update!(installation: installation)
      expired_url = "https://x-access-token:expired@github.com/acme/widgets.git"
      fresh_url = "https://x-access-token:fresh@github.com/acme/widgets.git"
      allow(GithubClient).to receive(:active_installation_for)
        .with(repository: repository, user: user)
        .and_return(installation)
      stub_request(:post, "https://api.github.com/app/installations/987/access_tokens")
        .with(headers: { "Authorization" => "Bearer app-jwt" })
        .to_return(status: 201, headers: { "Content-Type" => "application/json" },
                   body: { token: "ghs_fresh", expires_at: 1.hour.from_now.iso8601 }.to_json)
      allow_any_instance_of(Repository).to receive(:authenticated_push_url)
        .with("ghs_expired")
        .and_return(expired_url)
      allow_any_instance_of(Repository).to receive(:authenticated_push_url)
        .with("ghs_fresh")
        .and_return(fresh_url)

      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_build", train, a)
      git = stub_git(handler)
      allow(handler).to receive(:run_agent)
      auth_error = GitRunner::GitError.new(
        [ "fetch", expired_url, "refs/heads/master" ],
        128,
        "remote: Invalid username or token.\nfatal: Authentication failed for 'https://github.com/acme/widgets.git/'",
        kind: :auth_denied
      )
      allow(git).to receive(:run)
        .with("fetch", expired_url, "refs/heads/master", chdir: "/tmp/ws")
        .and_raise(auth_error)

      handler.call

      expect(installation.reload.cached_token).to eq("ghs_fresh")
      expect(git).to have_received(:run).with("fetch", expired_url, "refs/heads/master", chdir: "/tmp/ws").once
      expect(git).to have_received(:run).with("fetch", fresh_url, "refs/heads/master", chdir: "/tmp/ws").once
      expect(git).to have_received(:run).with("fetch", fresh_url, "refs/heads/syrus/issue-1", chdir: "/tmp/ws").once
      expect(train.reload.state).to eq("grading")
    end

    it "does not refresh the installation token when the fetched ref is missing" do
      AppSetting.current.update!(github_app_id: 123, github_app_private_key_pem: "stub-pem")
      allow(GithubAppClient).to receive(:app_jwt).and_return("app-jwt")
      installation = Factories.installation(user: user, cached_token: "ghs_cached", cached_token_expires_at: 30.minutes.from_now)
      repository.update!(installation: installation)
      refresh = stub_request(:post, "https://api.github.com/app/installations/#{installation.github_installation_id}/access_tokens")
        .to_return(status: 201, body: { token: "ghs_fresh", expires_at: 1.hour.from_now.iso8601 }.to_json)
      cached_url = repository.authenticated_push_url(installation.cached_token)

      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_build", train, a)
      git = stub_git(handler)
      fetch_error = GitRunner::GitError.new(
        [ "fetch", cached_url, "refs/heads/master" ], 128, "fatal: couldn't find remote ref refs/heads/master", kind: :ref_missing
      )
      allow(git).to receive(:run).with("fetch", anything, "refs/heads/master", any_args).and_raise(fetch_error)

      expect { handler.call }.to raise_error(fetch_error)
      expect(git).to have_received(:run).with("fetch", cached_url, "refs/heads/master", any_args)
      expect(refresh).not_to have_been_requested
      expect(installation.reload.cached_token).to eq("ghs_cached")
    end

    it "leaves reconciliation queued when the built integration SHA already passed grading" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      prior = Workflow.create!(job: b, trigger_kind: "merge_train")
      Step.create!(workflow: prior, kind: "merge_train_land", position: 0)
      workflow = Workflows::MergeTrain.instantiate(job: b, artifacts: { "merge_train_id" => train.id })
      build_step = workflow.steps.find_by!(kind: "merge_train_build")
      run = Run.create!(job: b, step: build_step, trigger_kind: "merge_train")
      handler = described_class.new(run)
      allow(GraderConclusionCache).to receive(:fingerprint_for_plan).and_return("fp")

      # The second member already descends from the first, so its tip is the exact validated head.
      with_member_branches(handler, [ a, b ], stacked: true) do |remote|
        head = git!(remote, "rev-parse", b.branch_name).strip
        LandingValidationCache.record!(workflow: prior, head_sha: head, base_ref: train.base_branch,
          base_sha: git!(remote, "rev-parse", train.base_branch).strip, grader_fingerprint: "fp",
          changed_files_fingerprint: LandingValidationCache.changed_files_fingerprint([ a.slug, b.slug ]))

        handler.call

        expect(train.reload.integration_sha).to eq(head)
        decisions = workflow.reload.artifact(LandingThroughputMetrics::ARTIFACT_KEY).fetch("validation_decisions")
        expect(decisions).to include(hash_including("match_type" => "exact_head", "source_workflow_id" => prior.id))
      end
      expect(workflow.steps.order(:position).pluck(:kind, :state)).to include(
        [ "merge_train_reconcile", "queued" ],
        [ "prepare", "queued" ],
        [ "grader_fanout", "queued" ],
        [ "grader_collect", "queued" ],
        [ "merge_train_land", "queued" ]
      )
    end

    it "defers same-tree cached-validation skips until after reconciliation" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      prior = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        artifacts: {
          LandingValidationCache::ARTIFACT_KEY => {
            "required_graders_passed" => true,
            "head_sha" => "oldint111",
            "tree_sha" => "treesha123",
            "base_sha" => "basesha123",
            "base_ref" => "master",
            "grader_fingerprint" => "fp",
            "changed_files_fingerprint" => LandingValidationCache.changed_files_fingerprint([ "app/models/job.rb" ])
          }
        }
      )
      Step.create!(workflow: prior, kind: "merge_train_land", position: 0)

      workflow = Workflows::MergeTrain.instantiate(job: a, artifacts: { "merge_train_id" => train.id })
      build_step = workflow.steps.find_by!(kind: "merge_train_build")
      run = Run.create!(job: a, step: build_step, trigger_kind: "merge_train")
      handler = described_class.new(run)
      git = stub_git(handler, head: "newint222")
      allow(handler).to receive(:run_agent)
      allow(TargetGraph::Compiler).to receive(:compile).with(Pathname.new("/tmp/ws")).and_return(TargetGraph.new)
      allow(GraderConclusionCache).to receive(:fingerprint_for_plan).and_return("fp")
      allow(git).to receive(:run).with("diff", "--name-only", "basesha123...HEAD", chdir: "/tmp/ws").and_return("app/models/job.rb\n")

      handler.call

      expect(workflow.steps.find_by!(kind: "prepare")).to be_queued
      expect(workflow.steps.find_by!(kind: "grader_fanout")).to be_queued
      expect(workflow.steps.find_by!(kind: "grader_collect")).to be_queued
      expect(workflow.steps.find_by!(kind: "merge_train_land")).to be_queued
      expect(run.job_logs.pluck(:chunk).join("\n")).to include("deferring skip decision until merge_train_reconcile")
    end

    it "runs graders when the built integration branch has a different base" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      prior = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        artifacts: {
          LandingValidationCache::ARTIFACT_KEY => {
            "required_graders_passed" => true,
            "head_sha" => "intsha999",
            "tree_sha" => "treesha123",
            "base_sha" => "oldbase",
            "base_ref" => "master",
            "grader_fingerprint" => "fp",
            "changed_files_fingerprint" => LandingValidationCache.changed_files_fingerprint([ "app/models/job.rb" ])
          }
        }
      )
      Step.create!(workflow: prior, kind: "merge_train_land", position: 0)

      workflow = Workflows::MergeTrain.instantiate(job: a, artifacts: { "merge_train_id" => train.id })
      build_step = workflow.steps.find_by!(kind: "merge_train_build")
      run = Run.create!(job: a, step: build_step, trigger_kind: "merge_train")
      handler = described_class.new(run)
      stub_git(handler, base: "newbase")
      allow(handler).to receive(:run_agent)
      allow(GraderConclusionCache).to receive(:fingerprint_for_plan).and_return("fp")

      handler.call

      expect(workflow.steps.find_by!(kind: "grader_fanout")).to be_queued
      expect(run.job_logs.pluck(:chunk).join("\n")).to include("merge_train: landing graders will run - base SHA changed")
    end

    it "hands the in-progress rebase to the agent on conflict, then verifies by end-state and integrates" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_build", train, a)
      git = stub_git(handler)
      allow(git).to receive(:run)
        .with("rebase", train.integration_branch, chdir: "/tmp/ws")
        .and_raise(GitRunner::GitError.new([ "rebase" ], 1, "CONFLICT (content)"))
      # Agent completed: checkout of the scratch branch succeeds, clean
      # tree, integration is an ancestor (all default-stub success).
      allow(handler).to receive(:run_agent)

      handler.call

      expect(handler).to have_received(:run_agent).once
      # End-state verification, not rebase-internal refs.
      expect(git).not_to have_received(:run).with("rev-parse", "-q", "--verify", "REBASE_HEAD", chdir: "/tmp/ws")
      expect(git).to have_received(:run).with("checkout", "__mt_member_#{a.id}", chdir: "/tmp/ws")
      expect(git).to have_received(:run).with("merge-base", "--is-ancestor", train.integration_branch, "__mt_member_#{a.id}", chdir: "/tmp/ws")
      expect(train.reload.state).to eq("grading")
    end

    it "fails (and aborts) when the rebase is still mid-flight (scratch checkout refused)" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_build", train, a)
      git = stub_git(handler)
      allow(git).to receive(:run)
        .with("rebase", train.integration_branch, chdir: "/tmp/ws")
        .and_raise(GitRunner::GitError.new([ "rebase" ], 1, "CONFLICT (content)"))
      allow(git).to receive(:run)
        .with("checkout", "__mt_member_#{a.id}", chdir: "/tmp/ws")
        .and_raise(GitRunner::GitError.new([ "checkout" ], 1, "rebase in progress"))
      allow(handler).to receive(:run_agent)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
        expect(error.problem.code).to eq("merge_train_rebase_conflict")
        expect(error.problem.evidence).to include(member_job_id: a.id, branch: a.branch_name)
      end
      expect(git).to have_received(:run).with("rebase", "--abort", chdir: "/tmp/ws")
      expect(train.reload.state).not_to eq("grading")
    end

    it "fails when the result was rebased onto the wrong base (integration not an ancestor)" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_build", train, a)
      git = stub_git(handler)
      allow(git).to receive(:run)
        .with("rebase", train.integration_branch, chdir: "/tmp/ws")
        .and_raise(GitRunner::GitError.new([ "rebase" ], 1, "CONFLICT (content)"))
      allow(git).to receive(:run)
        .with("merge-base", "--is-ancestor", train.integration_branch, "__mt_member_#{a.id}", chdir: "/tmp/ws")
        .and_raise(GitRunner::GitError.new([ "merge-base" ], 1, "not an ancestor"))
      allow(handler).to receive(:run_agent)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
        expect(error.problem.code).to eq("merge_train_rebase_conflict")
        expect(error.evidence).to include(member_job_id: a.id, branch: a.branch_name)
      end
      expect(train.reload.state).not_to eq("grading")
    end
  end

  describe Steps::MergeTrainReconcile do
    it "treats no reconciliation diff as success and records the integration SHA" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_sha: "intsha999")
      handler = step_handler(described_class, "merge_train_reconcile", train, a)
      git = stub_reconcile_handler(handler, head_values: %w[intsha999 intsha999], step_diff: "")

      handler.call

      expect(git).to have_received(:run).with("checkout", "-B", train.integration_branch, "intsha999", chdir: "/tmp/ws")
      expect(handler).to have_received(:run_agent).with(prompt: handler.run.reload.prompt)
      expect(handler).to have_received(:assert_branch_history_intact!)
      expect(handler.run.reload.head_sha).to eq("intsha999")
      expect(handler.run.agent_diff).to eq("")
      expect(train.reload.integration_sha).to eq("intsha999")
      expect(RunCheckpointPublisher).to have_received(:publish!).with(hash_including(run: handler.run, workspace: have_attributes(path: Pathname.new("/tmp/ws"))))
      expect(handler.run.job_logs.pluck(:chunk).join("\n")).to include("merge_train_reconcile: no reconciliation changes needed")
      expect(LandedCommit.where(landable: epic, kind: "reconcile")).to be_empty
    end

    it "commits focused reconciliation changes onto the integration branch" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      train.update!(integration_sha: "oldsha123")
      handler = step_handler(described_class, "merge_train_reconcile", train, b)
      diff = "diff --git a/app/shared.rb b/app/shared.rb\n+consistent"
      git = stub_reconcile_handler(handler, head_values: %w[oldsha123 newsha456], step_diff: diff)
      allow(handler).to receive(:commit_agent_changes)

      handler.call

      expect(git).to have_received(:run).with("checkout", "-B", train.integration_branch, train.integration_sha, chdir: "/tmp/ws")
      expect(handler).to have_received(:commit_agent_changes).with("Syrus merge-train reconciliation")
      expect(handler).to have_received(:assert_branch_history_intact!)
      expect(handler.run.reload.base_sha).to eq("oldsha123")
      expect(handler.run.head_sha).to eq("newsha456")
      expect(handler.run.agent_diff).to eq(diff)
      expect(handler.run.step_agent_diff).to eq(diff)
      expect(train.reload.integration_sha).to eq("newsha456")
      expect(handler.run.job_logs.pluck(:chunk).join("\n")).to include("merge_train_reconcile: committed reconciliation changes")
      rows = LandedCommit.where(landable: epic, kind: "reconcile")
      expect(rows.pluck(:sha)).to eq([ "newsha456" ])
    end

    it "records a reconcile LandedCommit attributed to the MergeTrain (not an Epic) for a bundle-backed train" do
      a = Factories.job_record(
        user: user, repository: repository, epic: nil,
        issue_number: 1, state: "landing", pr_number: 501, branch_name: "syrus/issue-1"
      )
      train = MergeTrain.create!(repository: repository, base_branch: "master", priority: "medium",
                                  integration_branch: "syrus/job-bundle-1")
      MergeTrainMember.create!(merge_train: train, job: a, position: 0)
      train.update!(integration_sha: "oldsha123")
      handler = step_handler(described_class, "merge_train_reconcile", train, a)
      diff = "diff --git a/app/shared.rb b/app/shared.rb\n+consistent"
      stub_reconcile_handler(handler, head_values: %w[oldsha123 newsha456], step_diff: diff)
      allow(handler).to receive(:commit_agent_changes)

      handler.call

      rows = LandedCommit.where(kind: "reconcile")
      expect(rows.pluck(:sha, :landable_type, :landable_id)).to eq([ [ "newsha456", "MergeTrain", train.id ] ])
    end

    it "skips downstream validation after a no-op reconciliation when the same head is already validated" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      prior = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        artifacts: {
          LandingValidationCache::ARTIFACT_KEY => {
            "required_graders_passed" => true,
            "head_sha" => "intsha999"
          }
        }
      )
      Step.create!(workflow: prior, kind: "merge_train_land", position: 0)
      workflow = Workflows::MergeTrain.instantiate(job: a, artifacts: { "merge_train_id" => train.id })
      reconcile_step = workflow.steps.find_by!(kind: "merge_train_reconcile")
      run = Run.create!(job: a, step: reconcile_step, trigger_kind: "merge_train")
      handler = described_class.new(run)
      stub_reconcile_handler(handler, head_values: %w[intsha999 intsha999], step_diff: "")

      handler.call

      expect(workflow.steps.order(:position).pluck(:kind, :state)).to include(
        [ "grader_fanout", "skipped" ],
        [ "grader_collect", "skipped" ],
        [ "merge_train_land", "queued" ]
      )
    end

    it "skips downstream validation after a no-op reconciliation when the same tree is already validated" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      prior = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        artifacts: {
          LandingValidationCache::ARTIFACT_KEY => {
            "required_graders_passed" => true,
            "head_sha" => "oldint111",
            "tree_sha" => "treesha123",
            "base_sha" => "basesha123",
            "base_ref" => "master",
            "grader_fingerprint" => "fp",
            "changed_files_fingerprint" => LandingValidationCache.changed_files_fingerprint([ "app/models/job.rb" ])
          }
        }
      )
      Step.create!(workflow: prior, kind: "merge_train_land", position: 0)
      workflow = Workflows::MergeTrain.instantiate(
        job: a,
        artifacts: { "merge_train_id" => train.id, "merge_train_base_sha" => "basesha123" }
      )
      reconcile_step = workflow.steps.find_by!(kind: "merge_train_reconcile")
      run = Run.create!(job: a, step: reconcile_step, trigger_kind: "merge_train")
      handler = described_class.new(run)
      git = stub_reconcile_handler(handler, head_values: %w[newint222 newint222], step_diff: "")
      allow(git).to receive(:run).with("rev-parse", "HEAD^{tree}", chdir: "/tmp/ws").and_return("treesha123\n")
      allow(git).to receive(:run).with("diff", "--name-only", "basesha123...HEAD", chdir: "/tmp/ws").and_return("app/models/job.rb\n")
      allow(TargetGraph::Compiler).to receive(:compile).with(Pathname.new("/tmp/ws")).and_return(TargetGraph.new)
      allow(GraderConclusionCache).to receive(:fingerprint_for_plan).and_return("fp")

      handler.call

      expect(workflow.steps.order(:position).pluck(:kind, :state)).to include(
        [ "grader_fanout", "skipped" ],
        [ "grader_collect", "skipped" ],
        [ "merge_train_land", "queued" ]
      )
      expect(run.job_logs.pluck(:chunk).join("\n")).to include("merge_train_reconcile: reusing cached grading validation (same_tree)")
      # The skipped grader_collect is a retry_until barrier, and StepDispatcher
      # gates everything after a loop on its latest barrier having succeeded.
      # Carrying the grade forward retires the loop, so the barrier has to say
      # it is superseded -- otherwise merge_train_land is never ready, never
      # gets a Run, and the train stalls with nothing marked failed.
      expect(workflow.steps.find_by!(kind: "grader_collect")).to be_retry_until_barrier_superseded
    end

    it "lets no-op reconciliation proceed to validation when the head is not already validated" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = Workflows::MergeTrain.instantiate(job: a, artifacts: { "merge_train_id" => train.id })
      reconcile_step = workflow.steps.find_by!(kind: "merge_train_reconcile")
      run = Run.create!(job: a, step: reconcile_step, trigger_kind: "merge_train")
      handler = described_class.new(run)
      stub_reconcile_handler(handler, head_values: %w[intsha999 intsha999], step_diff: "")
      allow(LandingValidationCache).to receive(:valid_head_for?).with(job: a, head_sha: "intsha999").and_return(false)

      handler.call

      expect(workflow.steps.order(:position).pluck(:kind, :state)).to include(
        [ "grader_fanout", "queued" ],
        [ "grader_collect", "queued" ],
        [ "merge_train_land", "queued" ]
      )
      expect(run.reload.step_agent_diff).to eq("")
      expect(train.reload.integration_sha).to eq("intsha999")
    end

    it "requeues cached-validation skips when reconciliation commits a real diff" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      train.update!(integration_sha: "assembled999")
      workflow = Workflows::MergeTrain.instantiate(job: b, artifacts: { "merge_train_id" => train.id })
      %w[grader_fanout grader_collect].each do |kind|
        workflow.steps.find_by!(kind: kind).skip_with_reason!("landing_validation_cached")
      end
      reconcile_step = workflow.steps.find_by!(kind: "merge_train_reconcile")
      run = Run.create!(job: b, step: reconcile_step, trigger_kind: "merge_train")
      handler = described_class.new(run)
      diff = "diff --git a/app/shared.rb b/app/shared.rb\n+agent reconciliation"
      stub_reconcile_handler(handler, head_values: %w[assembled999 reconciled123], step_diff: diff)
      allow(handler).to receive(:commit_agent_changes)

      handler.call

      expect(workflow.steps.order(:position).pluck(:kind, :state)).to include(
        [ "grader_fanout", "queued" ],
        [ "grader_collect", "queued" ],
        [ "merge_train_land", "queued" ]
      )
      %w[grader_fanout grader_collect].each do |kind|
        expect(workflow.steps.find_by!(kind: kind).details).not_to include("skip_reason" => "landing_validation_cached")
      end
      expect(train.reload.integration_sha).to eq("reconciled123")
    end

    it "keeps an agent reconciliation commit as the integration head that graders will validate" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      train.update!(integration_sha: "assembled999")
      workflow = Workflows::MergeTrain.instantiate(job: b, artifacts: { "merge_train_id" => train.id })
      reconcile_step = workflow.steps.find_by!(kind: "merge_train_reconcile")
      run = Run.create!(job: b, step: reconcile_step, trigger_kind: "merge_train")
      handler = described_class.new(run)
      diff = "diff --git a/app/shared.rb b/app/shared.rb\n+agent reconciliation"
      stub_reconcile_handler(handler, head_values: %w[assembled999 reconciled123], step_diff: diff)
      allow(handler).to receive(:commit_agent_changes)

      handler.call

      expect(handler).to have_received(:commit_agent_changes).with("Syrus merge-train reconciliation")
      expect(run.reload.base_sha).to eq("assembled999")
      expect(run.head_sha).to eq("reconciled123")
      expect(run.step_agent_diff).to eq(diff)
      expect(train.reload.integration_sha).to eq("reconciled123")
      expect(workflow.steps.order(:position).pluck(:kind, :state)).to include(
        [ "prepare", "queued" ],
        [ "grader_fanout", "queued" ],
        [ "grader_collect", "queued" ],
        [ "merge_train_land", "queued" ]
      )
    end

    it "fails when reconciliation leaves the working tree dirty" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_reconcile", train, a)
      stub_reconcile_handler(handler, head_values: %w[oldsha oldsha], status: " M app.rb", step_diff: "")

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
        expect(error.problem.code).to eq("merge_train_rebase_conflict")
      end
    end

    it "fails actionably when the recorded integration SHA is unavailable" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_sha: "missing123")
      handler = step_handler(described_class, "merge_train_reconcile", train, a)
      workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "x")
      git = instance_double(GitRunner)
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(git).to receive(:run)
      allow(git).to receive(:run)
        .with("checkout", "-B", train.integration_branch, "missing123", chdir: "/tmp/ws")
        .and_raise(GitRunner::GitError.new([ "checkout" ], 128, "fatal: reference is not a tree"))
      allow(handler).to receive(:run_agent)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
        expect(error.problem.code).to eq("merge_train_rebuild_required")
        expect(error.evidence).to include(rebuild_reason: "integration_branch_unavailable", integration_sha: "missing123")
      end
      expect(handler).not_to have_received(:run_agent)
    end

    it "runs reconciliation after assembling a nonlinear fan-in integration branch" do
      authenticated_fetch_url = "https://token.example/acme/widgets.git"
      client = GithubClient.new(user: user, access_token: "ghs_train")
      allow(GithubClient).to receive(:for).and_return(client)
      allow_any_instance_of(Repository).to receive(:authenticated_push_url)
        .with("ghs_train")
        .and_return(authenticated_fetch_url)

      root = member_job(issue_number: 1)
      leaf_a = member_job(issue_number: 2)
      leaf_b = member_job(issue_number: 3)
      leaf_a.update!(parent_job: root)
      leaf_b.update!(parent_job: root)
      train = build_train([ root, leaf_a, leaf_b ])
      build_handler = step_handler(Steps::MergeTrainBuild, "merge_train_build", train, leaf_b)
      build_git = stub_git(build_handler, head: "assembled999", base: "base111")
      allow(build_handler).to receive(:run_agent)

      build_handler.call

      expect(build_git).to have_received(:run).with("fetch", authenticated_fetch_url, "refs/heads/syrus/issue-1", chdir: "/tmp/ws")
      expect(build_git).to have_received(:run).with("fetch", authenticated_fetch_url, "refs/heads/syrus/issue-2", chdir: "/tmp/ws")
      expect(build_git).to have_received(:run).with("fetch", authenticated_fetch_url, "refs/heads/syrus/issue-3", chdir: "/tmp/ws")
      expect(train.reload.integration_sha).to eq("assembled999")

      reconcile_handler = step_handler(described_class, "merge_train_reconcile", train, leaf_b)
      reconcile_git = stub_reconcile_handler(
        reconcile_handler,
        head_values: %w[assembled999 reconciled123],
        step_diff: "diff --git a/app/reconcile.rb b/app/reconcile.rb\n+merged leaves"
      )
      allow(reconcile_handler).to receive(:commit_agent_changes)

      reconcile_handler.call

      expect(reconcile_git).to have_received(:run).with("checkout", "-B", train.integration_branch, "assembled999", chdir: "/tmp/ws")
      expect(reconcile_handler).to have_received(:run_agent).with(prompt: reconcile_handler.run.reload.prompt)
      expect(reconcile_handler.run.prompt).to include(root.slug, leaf_a.slug, leaf_b.slug)
      expect(train.reload.integration_sha).to eq("reconciled123")
      expect(reconcile_handler.run.reload.step_agent_diff).to include("merged leaves")
    end
  end

  describe Steps::MergeTrainLand do
    let(:client) { GithubClient.new(user: user, access_token: "token") }

    before do
      allow(GithubClient).to receive(:for).and_return(client)
      allow(repository).to receive(:authenticated_push_url).and_return("https://push.example/repo.git")
      allow(client).to receive(:open_pull_request_for_head).and_return(nil)
      allow(client).to receive(:create_pull_request).and_return(OpenStruct.new(number: 777))
      allow(client).to receive(:update_pull_request_body)
      allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true, sha: "trainsha789"))
      allow(client).to receive(:add_issue_comment)
      allow(client).to receive(:close_pull_request)
      allow(client).to receive(:branch_head_sha).and_return("member-head")
      allow(client).to receive(:fetch_issue).and_return(OpenStruct.new(state: "open"))
      allow(client).to receive(:close_issue)
      allow(client).to receive(:delete_branch).and_return(true)
    end

    # The unverified-member fallback below shells out through
    # BranchPatchPresence, which clones into WorkflowWorkspace.data_root. Pin
    # it to a throwaway tmpdir so an unstubbed run doesn't touch ~/.syrus.
    around do |example|
      original = ENV["SYRUS_DATA_ROOT"]
      Dir.mktmpdir("syrus-merge-train-land") do |dir|
        ENV["SYRUS_DATA_ROOT"] = dir
        example.run
      end
    ensure
      ENV["SYRUS_DATA_ROOT"] = original
    end

    # Epic 294 landed its integration PR and then marked all 11 members failed,
    # stranding their Jobs in `landing` and sending two more trains to re-land
    # commits already on main. `ancestor_of_integration` rescued EVERY
    # GitRunner::GitError as "not an ancestor", with workspace.setup inside the
    # rescue -- so a workspace that would not clone read as "this work did not
    # land". Only a clean exit 1 is an answer; every other status means git
    # could not tell, whatever the message happens to say.
    # A bare `--force-with-lease` leases against the remote-tracking ref, and we
    # push to a URL rather than a named remote, so git has no tracking
    # namespace to read and rejects with "stale info". It only ever worked
    # because the integration branch did not exist remotely until this push --
    # nothing to protect, so git allowed it. Publishing at build time removed
    # that accident and took four trains down with it.
    # Epic #296 spent 01:59-03:38 Eastern across 26 consecutive single-member
    # trains, every one of them failing with GitHub's 422 "No commits between",
    # because the member's commit was already on main. Each failure reverted
    # the member and queued another train that would be just as empty. It is
    # the single largest cause of merge-train failure on this instance.
    describe "an integration branch with nothing ahead of base" do
      def empty_integration_train(issue_number:)
        a = member_job(issue_number: issue_number)
        train = build_train([ a ])
        handler = step_handler(described_class, "merge_train_land", train, a)
        allow(handler).to receive(:repository).and_return(repository)
        handler.workflow.set_artifact!(described_class::BASE_SHA_ARTIFACT, "basesha123")
        git = stub_git(handler)
        allow(git).to receive(:run)
          .with("rev-list", "--count", "basesha123..HEAD", chdir: "/tmp/ws")
          .and_return("0\n")
        [ handler, a, train, git ]
      end

      it "settles the members instead of asking GitHub to open an empty PR" do
        handler, a, train, _git = empty_integration_train(issue_number: 61)
        record_landed_commit!(a, sha: "a-landed-1")

        handler.call

        expect(client).not_to have_received(:create_pull_request)
        expect(train.reload.state).to eq("succeeded")
      end

      # The same per-member verification the normal path uses -- a member whose
      # commits cannot be shown to be on base is still routed through
      # handle_unverified_member! rather than closed on an assumption.
      it "still verifies each member before closing it" do
        handler, a, train, git = empty_integration_train(issue_number: 62)
        record_landed_commit!(a, sha: "a-landed-1")
        allow(git).to receive(:run)
          .with("merge-base", "--is-ancestor", "a-landed-1", "basesha123", chdir: "/tmp/ws")
          .and_raise(GitRunner::GitError.new([ "merge-base" ], 1, "not an ancestor"))

        handler.call

        expect(a.reload.state).not_to eq("closed")
        expect(train.reload.state).to eq("succeeded")
        expect(client).not_to have_received(:close_issue).with(repository.slug, a.issue_number)
      end

      it "closes a member whose commits are on base" do
        handler, a, train, _git = empty_integration_train(issue_number: 63)
        record_landed_commit!(a, sha: "a-landed-1")

        handler.call

        apply_pending_job_closures!
        expect(a.reload).to be_closed
        expect(a.closure_reason).to eq("pr_merged")
        expect(train.members.find_by(job: a).state).to eq("merged")
      end
    end

    describe "the integration push lease" do
      it "names the remote tip explicitly rather than leaning on a tracking ref" do
        a = member_job(issue_number: 51)
        train = build_train([ a ])
        record_landed_commit!(a, sha: "a-landed-1")
        handler = step_handler(described_class, "merge_train_land", train, a)
        allow(handler).to receive(:repository).and_return(repository)
        git = stub_git(handler)
        allow(git).to receive(:run)
          .with("ls-remote", "--heads", anything, "refs/heads/#{train.integration_branch}", hash_including(:chdir))
          .and_return("remotetip123\trefs/heads/#{train.integration_branch}\n")

        handler.call

        expect(git).to have_received(:run).with(
          "push", "--force-with-lease=refs/heads/#{train.integration_branch}:remotetip123",
          anything, "HEAD:refs/heads/#{train.integration_branch}", hash_including(:chdir)
        )
      end

      it "leases on the train's recorded head without classifying it" do
        a = member_job(issue_number: 53)
        train = build_train([ a ])
        train.update!(integration_sha: "recorded123")
        record_landed_commit!(a, sha: "a-landed-1")
        handler = step_handler(described_class, "merge_train_land", train, a)
        allow(handler).to receive(:repository).and_return(repository)
        git = stub_git(handler)
        allow(git).to receive(:run)
          .with("ls-remote", "--heads", anything, "refs/heads/#{train.integration_branch}", hash_including(:chdir))
          .and_return("recorded123\trefs/heads/#{train.integration_branch}\n")
        expect(BranchTruth).not_to receive(:classify)

        handler.call

        expect(git).to have_received(:run).with(
          "push", "--force-with-lease=refs/heads/#{train.integration_branch}:recorded123",
          anything, "HEAD:refs/heads/#{train.integration_branch}", hash_including(:chdir)
        )
      end

      # Regression: the lease used to name whatever the remote held when the
      # step looked, so a head nobody in Syrus recorded or published was
      # force-pushed over without ever being classified.
      it "refuses to overwrite an unrecorded remote head that carries other work" do
        a = member_job(issue_number: 54)
        train = build_train([ a ])
        record_landed_commit!(a, sha: "a-landed-1")
        handler = step_handler(described_class, "merge_train_land", train, a)
        allow(handler).to receive(:repository).and_return(repository)
        git = stub_git(handler)
        allow(git).to receive(:run)
          .with("ls-remote", "--heads", anything, "refs/heads/#{train.integration_branch}", hash_including(:chdir))
          .and_return("strangertip\trefs/heads/#{train.integration_branch}\n")
        allow(BranchTruth).to receive(:classify).and_return(
          BranchTruth::Result.new(relation: :diverged, outcome: :ambiguous, local_sha: "local", remote_sha: "strangertip",
                                  base_sha: nil, local_fresh: nil, remote_fresh: nil, evidence: {})
        )

        expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |e|
          expect(e.problem.code).to eq("merge_train_rebuild_required")
        }
        expect(git).not_to have_received(:run).with("push", any_args)
      end

      it "pushes without a lease when the branch is not on the remote yet" do
        a = member_job(issue_number: 52)
        train = build_train([ a ])
        record_landed_commit!(a, sha: "a-landed-1")
        handler = step_handler(described_class, "merge_train_land", train, a)
        allow(handler).to receive(:repository).and_return(repository)
        git = stub_git(handler)
        allow(git).to receive(:run)
          .with("ls-remote", "--heads", anything, "refs/heads/#{train.integration_branch}", hash_including(:chdir))
          .and_return("")

        handler.call

        expect(git).to have_received(:run).with(
          "push", anything, "HEAD:refs/heads/#{train.integration_branch}", hash_including(:chdir)
        )
        expect(git).not_to have_received(:run).with("push", a_string_including("--force-with-lease"), any_args)
      end
    end

    describe "verifying a member actually landed" do
      def land_with_ancestry_error(status)
        a = member_job(issue_number: 41)
        train = build_train([ a ])
        handler = step_handler(described_class, "merge_train_land", train, a)
        # Recorded after the workflow exists, the way merge_train_build does
        # it: build-time evidence is only trusted when this workflow wrote it.
        record_landed_commit!(a, sha: "a-landed-1")
        allow(handler).to receive(:repository).and_return(repository)
        git = stub_git(handler)
        allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true, sha: "trainsha789"))
        allow(git).to receive(:run).with("merge-base", "--is-ancestor", anything, anything, hash_including(:chdir))
          .and_raise(GitRunner::GitError.new([ "merge-base" ], status, "boom"))
        [ handler, a, train ]
      end

      it "treats a clean exit 1 as a genuine 'did not land' and does not close the member" do
        handler, a, _train = land_with_ancestry_error(1)

        handler.call

        expect(a.reload.state).not_to eq("closed")
      end

      # The important half: an error that is not an answer must not be read as
      # "did not land", because that silently discards merged work. The
      # missing-object messages have their own coverage below; this is the
      # general case -- any status other than 1, whatever git printed.
      it "does not mark a member unlanded when the check could not run at all" do
        handler, a, train = land_with_ancestry_error(128)

        handler.call

        apply_pending_job_closures!
        expect(a.reload).to be_closed
        expect(a.closure_reason).to eq("pr_merged")
        expect(train.members.find_by(job: a).state).to eq("merged")
      end

      # Trust has a limit: build-time evidence is only trustworthy when *this*
      # workflow wrote it. A row carried over from an earlier attempt proves
      # nothing about this train, so an unanswerable check leaves it unclosed.
      it "still fails a stale carryover member when the check could not run" do
        handler, a, train = land_with_ancestry_error(128)
        LandedCommit.where(landable: a).update_all(created_at: handler.workflow.created_at - 1.hour)

        handler.call

        expect(a.reload.state).not_to eq("closed")
        expect(train.members.find_by(job: a).state).not_to eq("merged")
        expect(train.reload.state).to eq("succeeded")
      end

      it "does not swallow a workspace that will not clone" do
        a = member_job(issue_number: 42)
        train = build_train([ a ])
        record_landed_commit!(a, sha: "a-landed-1")
        handler = step_handler(described_class, "merge_train_land", train, a)
        allow(handler).to receive(:repository).and_return(repository)
        stub_git(handler)
        allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true, sha: "trainsha789"))
        failing_workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "x")
        allow(failing_workspace).to receive(:setup)
          .and_raise(GitRunner::GitError.new([ "clone" ], 128, "destination path already exists"))
        allow(handler).to receive(:workspace).and_return(failing_workspace)

        expect { handler.call }.to raise_error(GitRunner::GitError) { |error| expect(error.command).to eq([ "clone" ]) }
      end
    end

    # A member's most recently recorded LandedCommit can point at a rebase
    # whose integration branch was later discarded, even though that
    # member's actual diff already reached the base branch through an
    # earlier, different build that landed successfully. Ancestry alone
    # cannot see that -- the two commits share content, not lineage -- so it
    # failed the same member on every subsequent single-member train,
    # forever, with no way to escape the loop short of an operator noticing
    # and manually reconciling it. Patch equivalence (the same git-cherry
    # check ClosedPullRequestResolution already trusts for "this PR was
    # closed unmerged, but did the work land anyway?") can see it.
    # Regression: merge_train_rebase rewrites every member's integrated
    # commits when it replays the integration branch onto a moved base, but
    # their LandedCommit rows keep the pre-rebase SHAs. The land-after-rebase
    # step then found each member "not reachable", failed its landing, and
    # left the reconciler to close it as merged a minute later -- 12 trains
    # in a week, up to 7 members each.
    describe "after merge_train_rebase rewrote the integration branch" do
      def land_after_rebase(integration_patch_ids, identities = {})
        a = member_job(issue_number: 44)
        train = build_train([ a ])
        handler = step_handler(described_class, "merge_train_land", train, a)
        handler.workflow.set_artifact!("merge_train_rebase_new_base_sha", "newbase222")
        record_landed_commit!(a, sha: "a-prerebase-1")
        allow(handler).to receive(:repository).and_return(repository)
        git = stub_git(handler)
        allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true, sha: "trainsha789"))
        allow(git).to receive(:run).with("merge-base", "--is-ancestor", anything, anything, hash_including(:chdir))
          .and_raise(GitRunner::GitError.new([ "merge-base" ], 1, "not an ancestor"))
        allow(git).to receive(:run).with("rev-list", start_with("newbase222.."), hash_including(:chdir))
          .and_return(integration_patch_ids.keys.join("\n"))
        allow(git).to receive(:run).with("diff-tree", "-p", "--no-color", anything, hash_including(:chdir)) { |*args, **| "diff of #{args[3]}" }
        patch_ids = integration_patch_ids.merge("a-prerebase-1" => "pid-a")
        allow(git).to receive(:run).with("patch-id", "--stable", hash_including(:stdin_data)) do |*_, stdin_data:, **|
          sha = stdin_data.delete_prefix("diff of ")
          "#{patch_ids.fetch(sha)} #{sha}\n"
        end
        allow(git).to receive(:run).with("log", "--no-walk=unsorted", start_with("--format="), "--date=raw", any_args) do |*args, **|
          args.drop(4).filter_map { |sha| "#{sha}\x00#{identities[sha]}\n\x1e" if identities[sha] }.join("\n")
        end
        # The member's original branch is not patch-equivalent to base (a
        # landing fix changed it), so only the rebased-integration check can
        # tell that it landed.
        allow(git).to receive(:run)
          .with("clone", "--branch", "master", "--no-tags", anything, anything, hash_including(:env)).and_return("")
        allow(git).to receive(:run)
          .with("fetch", anything, "refs/heads/#{a.branch_name}:refs/remotes/syrus-closed-pr/head", hash_including(:chdir)).and_return("")
        allow(git).to receive(:run)
          .with("cherry", "-v", "origin/master", "refs/remotes/syrus-closed-pr/head", hash_including(:chdir))
          .and_return("+ abc still unique\n")
        [ handler, a, train, git ]
      end

      it "recognises the member's rebased commit in the integration it just landed" do
        handler, a, train = land_after_rebase("rebased-1" => "pid-other", "rebased-2" => "pid-a")

        handler.call

        apply_pending_job_closures!
        expect(a.reload).to be_closed
        expect(a.closure_reason).to eq("pr_merged")
        expect(train.members.find_by(job: a).state).to eq("merged")
      end

      # Regression: diff-tree ran through streaming_git, so every line of every
      # rewritten commit's patch became a job log write; a landed Epic train
      # held its landing lane for over a quarter of an hour after the merge.
      it "computes patch ids without streaming patch output into the job log" do
        handler, a, _, quiet = land_after_rebase("rebased-1" => "pid-other", "rebased-2" => "pid-a")
        loud = instance_double(GitRunner)
        allow(loud).to receive(:run) { |*args, **kwargs| quiet.run(*args, **kwargs) }
        allow(handler).to receive(:streaming_git).and_return(loud)

        handler.call

        apply_pending_job_closures!
        expect(a.reload).to be_closed
        expect(loud).not_to have_received(:run).with("diff-tree", any_args)
        expect(loud).not_to have_received(:run).with("patch-id", any_args)
      end

      # Regression: when the mechanical rebase conflicted, the agent's
      # resolution landed inside the member's own replayed commit, so its
      # patch-id changed and the member was failed on a train that had just
      # merged it. The replayed commit keeps its author, author date and
      # message; that identity is what recognises it.
      it "recognises a member whose replayed commit the conflict resolution changed" do
        identity = "Ada\x00ada@example.com\x001795932274 -0500\x00Add member work"
        handler, a, train = land_after_rebase(
          { "rebased-1" => "pid-other", "rebased-2" => "pid-resolved" },
          {
            "a-prerebase-1" => identity,
            "rebased-1" => "Bob\x00bob@example.com\x001795930000 -0500\x00Other work",
            "rebased-2" => identity
          }
        )

        handler.call

        apply_pending_job_closures!
        expect(a.reload).to be_closed
        expect(a.closure_reason).to eq("pr_merged")
        expect(train.members.find_by(job: a).state).to eq("merged")
        expect(train.reload.state).to eq("succeeded")
      end

      # The identity read against a real repository: a conflicted replay
      # (here, the same commit re-applied with different content) keeps the
      # identity, while a separate commit with the same message does not.
      it "reads commit identities that survive a rewrite of the commit's content" do
        Dir.mktmpdir do |dir|
          git = GitRunner.new(env: { "GIT_AUTHOR_NAME" => "Ada", "GIT_AUTHOR_EMAIL" => "ada@example.com",
                                     "GIT_COMMITTER_NAME" => "Ada", "GIT_COMMITTER_EMAIL" => "ada@example.com" })
          git.run("init", "-q", chdir: dir)
          File.write(File.join(dir, "a.txt"), "one\n")
          git.run("add", "a.txt", chdir: dir)
          git.run("commit", "-q", "-m", "Add member work\n\nWith a body.", chdir: dir, env: { "GIT_AUTHOR_DATE" => "1795932274 -0500" })
          original = git.run("rev-parse", "HEAD", chdir: dir).strip
          File.write(File.join(dir, "a.txt"), "one, resolved\n")
          git.run("add", "a.txt", chdir: dir)
          git.run("commit", "-q", "--amend", "--no-edit", chdir: dir)
          replayed = git.run("rev-parse", "HEAD", chdir: dir).strip
          git.run("commit", "-q", "--allow-empty", "-m", "Add member work\n\nWith a body.", chdir: dir)
          lookalike = git.run("rev-parse", "HEAD", chdir: dir).strip

          handler = step_handler(described_class, "merge_train_land", build_train([ member_job(issue_number: 45) ]), Job.last)
          identities = handler.send(:commit_identities, git, [ original, replayed, lookalike ], dir)

          expect(identities.keys).to contain_exactly(original, replayed, lookalike)
          expect(identities[replayed]).to eq(identities[original])
          expect(identities[original]).to include("Add member work\n\nWith a body.")
          expect(identities[lookalike]).not_to eq(identities[original])
        end
      end

      it "does not match a different commit that only shares the author and message" do
        handler, a, train = land_after_rebase(
          { "rebased-1" => "pid-other" },
          {
            "a-prerebase-1" => "Ada\x00ada@example.com\x001795932274 -0500\x00Add member work",
            "rebased-1" => "Ada\x00ada@example.com\x001795939999 -0500\x00Add member work"
          }
        )

        handler.call

        expect(a.reload.state).not_to eq("closed")
        expect(train.members.find_by(job: a).state).to eq("failed")
      end

      it "still fails a member none of whose patches reached the integration" do
        handler, a, train = land_after_rebase("rebased-1" => "pid-other")

        handler.call

        expect(a.reload.state).not_to eq("closed")
        expect(train.members.find_by(job: a).state).to eq("failed")
      end
    end

    describe "when ancestry says no but the member's branch is patch-equivalent to base" do
      def land_with_stale_ancestry(cherry_output)
        a = member_job(issue_number: 43)
        train = build_train([ a ])
        handler = step_handler(described_class, "merge_train_land", train, a)
        record_landed_commit!(a, sha: "a-landed-1")
        allow(handler).to receive(:repository).and_return(repository)
        git = stub_git(handler)
        allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true, sha: "trainsha789"))
        allow(git).to receive(:run).with("merge-base", "--is-ancestor", anything, anything, hash_including(:chdir))
          .and_raise(GitRunner::GitError.new([ "merge-base" ], 1, "not an ancestor"))
        allow(git).to receive(:run)
          .with("clone", "--branch", "master", "--no-tags", anything, anything, hash_including(:env))
          .and_return("")
        allow(git).to receive(:run)
          .with("fetch", anything, "refs/heads/#{a.branch_name}:refs/remotes/syrus-closed-pr/head", hash_including(:chdir))
          .and_return("")
        allow(git).to receive(:run)
          .with("cherry", "-v", "origin/master", "refs/remotes/syrus-closed-pr/head", hash_including(:chdir))
          .and_return(cherry_output)
        [ handler, a, train ]
      end

      it "closes the member instead of failing the train again" do
        handler, a, train = land_with_stale_ancestry("- abc already applied\n")

        handler.call

        apply_pending_job_closures!
        expect(a.reload).to be_closed
        expect(a.closure_reason).to eq("pr_merged")
        expect(train.members.find_by(job: a).state).to eq("merged")
      end

      it "still fails the member when its branch genuinely has unmerged commits" do
        handler, a, train = land_with_stale_ancestry("+ abc still unique\n")

        handler.call

        expect(a.reload.state).not_to eq("closed")
        expect(train.reload.state).to eq("succeeded")
      end
    end

    it "opens + merges an integration PR atomically, closes member PRs, and marks Jobs merged" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      record_landed_commit!(a, sha: "a-landed-1")
      record_landed_commit!(b, sha: "b-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, b)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))

      handler.call

      expect(client).to have_received(:create_pull_request)
        .with("acme/widgets", hash_including(
          base: "master",
          head: train.integration_branch,
          body: a_string_including("Closes #1", "Closes #2")
        ))
      expect(client).to have_received(:merge_pull_request)
        .with("acme/widgets", 777, hash_including(merge_method: "merge", sha: "intsha999"))
      expect(client).to have_received(:close_pull_request).with("acme/widgets", a.pr_number)
      expect(client).to have_received(:close_pull_request).with("acme/widgets", b.pr_number)
      expect(client).to have_received(:close_issue).with("acme/widgets", a.issue_number)
      expect(client).to have_received(:close_issue).with("acme/widgets", b.issue_number)
      apply_pending_job_closures!
      expect(a.reload).to be_closed
      expect(a.closure_reason).to eq("pr_merged")
      apply_pending_job_closures!
      expect(b.reload).to be_closed
      expect(train.reload.state).to eq("succeeded")
      expect(train.members.pluck(:state).uniq).to eq([ "merged" ])
    end

    it "builds the integration PR body without an extra Job lookup per member" do
      loads = [ [ 1 ], [ 2, 3, 4, 5 ] ].map do |issues|
        jobs = issues.map { |number| member_job(issue_number: number) }
        train = build_train(jobs)
        handler = step_handler(described_class, "merge_train_land", train, jobs.last)
        stub_git(handler)
        allow(handler).to receive(:member_landed?).and_return(true)
        # Stop at publication so per-member reconciliation is outside the budget.
        allow(client).to receive(:create_pull_request) { |_, body:, **| throw :published, body }
        select_count("jobs") do
          body = catch(:published) { handler.call }
          jobs.each { |job| expect(body).to include(job.branch_name, "Closes ##{job.issue_number}") }
        end
      end

      expect(loads.last).to be <= loads.first
    end

    it "does not call the issue API for a non-issue member" do
      direct = member_job(issue_number: nil, kind: "direct")
      train = build_train([ direct ])
      record_landed_commit!(direct, sha: "direct-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, direct)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)

      handler.call

      expect(client).not_to have_received(:fetch_issue)
      expect(client).not_to have_received(:close_issue)
    end

    # Member verification ran only when an integration SHA was known; a merge
    # response without one marked every member merged and closed its Job with
    # no evidence. formal/SyrusModel/TrainEvidence.lean.
    it "does not mark members merged when GitHub's merge response carries no SHA" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      record_landed_commit!(a, sha: "a-landed-1")
      record_landed_commit!(b, sha: "b-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, b)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true, sha: nil))
      allow(client).to receive(:pull_request).with("acme/widgets", 777).and_return(OpenStruct.new(merge_commit_sha: nil))

      begin
        handler.call
      rescue Steps::Base::StepFailed
        nil
      end

      apply_pending_job_closures!
      expect(train.reload.members.pluck(:state)).not_to include("merged")
      expect(a.reload).not_to be_closed
      expect(b.reload).not_to be_closed
    end

    it "reads the merge commit from the merged PR when the merge response omits it" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      record_landed_commit!(a, sha: "a-landed-1")
      record_landed_commit!(b, sha: "b-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, b)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true, sha: nil))
      allow(client).to receive(:pull_request).with("acme/widgets", 777).and_return(OpenStruct.new(merge_commit_sha: "trainsha789"))

      handler.call

      expect(train.reload.members.pluck(:state).uniq).to eq([ "merged" ])
      apply_pending_job_closures!
      expect(a.reload).to be_closed
    end

    it "refuses to merge an integration SHA without SHA-bound validation evidence", :real_landing_validation_gate do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      handler = step_handler(described_class, "merge_train_land", train, b)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("landing_validation_unproven")
      }

      expect(client).not_to have_received(:merge_pull_request)
      expect(train.reload.state).not_to eq("landing")
      expect(handler.workflow.artifact("landing_parity_gate")).to include("ok" => false)
    end

    it "lands a bundle-backed train without requiring an Epic" do
      a = Factories.job_record(
        user: user,
        repository: repository,
        epic: nil,
        issue_number: 1,
        state: "landing",
        pr_number: 501,
        branch_name: "syrus/issue-1"
      )
      b = Factories.job_record(
        user: user,
        repository: repository,
        epic: nil,
        issue_number: 2,
        state: "landing",
        pr_number: 502,
        branch_name: "syrus/issue-2"
      )
      train = MergeTrain.create!(
        repository: repository,
        base_branch: "master",
        priority: "medium",
        integration_branch: "syrus/job-bundle-123"
      )
      [ a, b ].each_with_index { |job, index| MergeTrainMember.create!(merge_train: train, job: job, position: index) }
      record_landed_commit!(a, sha: "a-landed-1")
      record_landed_commit!(b, sha: "b-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, b)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))

      handler.call

      expect(client).to have_received(:create_pull_request)
        .with("acme/widgets", hash_including(title: "Land job bundle ##{train.id}: 2 approved Jobs"))
      expect(client).to have_received(:merge_pull_request)
        .with("acme/widgets", 777, hash_including(commit_title: "Merge job bundle ##{train.id} via Syrus merge-train"))
      apply_pending_job_closures!
      expect(a.reload).to be_closed
      apply_pending_job_closures!
      expect(b.reload).to be_closed
      expect(train.reload.state).to eq("succeeded")
    end

    it "does not close a stale carryover member as merged when it has no recorded landed commits" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      # `b` was genuinely integrated by this train's build step; `a` is a
      # stale MergeTrainMember carried over from a different train (e.g. a
      # prior failed bundle) whose branch was never actually rebased into
      # THIS train's integration branch.
      record_landed_commit!(b, sha: "b-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, b)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))

      handler.call

      expect(a.reload).not_to be_closed
      expect(a.landed_sha).to be_nil
      expect(a.state).to eq("implemented")
      expect(client).to have_received(:create_pull_request).with(
        repository.slug,
        hash_including(body: satisfy { |body|
          !body.include?("Closes ##{a.issue_number}") && body.include?("Closes ##{b.issue_number}")
        })
      )
      expect(client).not_to have_received(:close_pull_request).with("acme/widgets", a.pr_number)
      expect(client).not_to have_received(:close_issue).with("acme/widgets", a.issue_number)
      expect(client).not_to have_received(:delete_branch).with("acme/widgets", a.branch_name)
      apply_pending_job_closures!
      expect(b.reload).to be_closed
      expect(b.closure_reason).to eq("pr_merged")
      expect(b.landed_sha).to eq("trainsha789")

      member_a = train.members.find_by(job: a)
      expect(member_a.state).to eq("failed")
      expect(member_a.reason).to include("not reachable")
      member_b = train.members.find_by(job: b)
      expect(member_b.state).to eq("merged")
      expect(train.reload.state).to eq("succeeded")
      expect(train.failure_reason).to be_nil
      expect(handler.workflow.artifact(described_class::MEMBER_RECONCILIATION_ARTIFACT)).to include(
        "status" => "partial",
        "unresolved_job_ids" => [ a.id ]
      )

      logs = handler.run.job_logs.pluck(:chunk).join("\n")
      expect(logs).to include("#{a.slug}'s landed commits are not reachable")
      expect(logs).to include("could not verify 1/2 member")
    end

    it "does not close a member as merged when its recorded landed commit is not an ancestor of the integration SHA" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      record_landed_commit!(a, sha: "a-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, a)
      allow(handler).to receive(:repository).and_return(repository)
      git = stub_git(handler)
      allow(git).to receive(:run)
        .with("merge-base", "--is-ancestor", "a-landed-1", "trainsha789", chdir: "/tmp/ws")
        .and_raise(GitRunner::GitError.new([ "merge-base" ], 1, "not an ancestor"))
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))

      handler.call

      expect(a.reload).not_to be_closed
      expect(train.members.find_by(job: a).state).to eq("failed")
      expect(train.reload.state).to eq("succeeded")
      expect(train.failure_reason).to be_nil
    end

    it "keeps the landing successful when member bookkeeping raises after the integration merged" do
      a = member_job(issue_number: 3)
      train = build_train([ a ])
      record_landed_commit!(a, sha: "a-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, a)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))
      allow(MergeTrainMemberLandedCleanup).to receive(:call)
        .and_raise(Octokit::ServiceUnavailable, "temporary cleanup failure")

      handler.call

      expect(train.reload.state).to eq("succeeded")
      expect(train.failure_reason).to be_nil
      expect(a.reload).not_to be_closed
      expect(train.members.find_by(job: a).state).to eq("failed")
      expect(handler.workflow.artifact(described_class::MEMBER_RECONCILIATION_ARTIFACT)).to include(
        "status" => "partial",
        "unresolved_job_ids" => [ a.id ]
      )
    end

    def missing_object_error(command, missing_sha)
      GitRunner::GitError.new(command, 128, "fatal: Not a valid object name #{missing_sha}^{commit}")
    end

    def missing_commit_error(command, missing_sha)
      GitRunner::GitError.new(command, 128, "fatal: Not a valid commit name #{missing_sha}")
    end

    it "fetches the base branch to pull in the newly-merged integration commit before checking member ancestry" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_land", train, a)
      allow(handler).to receive(:repository).and_return(repository)
      git = stub_git(handler)
      record_landed_commit!(a, sha: "a-landed-1")
      # This workspace never fetched the merge commit GitHub just created via
      # the API, so a plain existence check for it fails locally...
      allow(git).to receive(:run)
        .with("cat-file", "-e", "trainsha789^{commit}", chdir: "/tmp/ws")
        .and_raise(missing_object_error([ "cat-file", "-e", "trainsha789^{commit}" ], "trainsha789"))
      merged = false
      fetched_merge = false
      allow(client).to receive(:merge_pull_request) do
        merged = true
        OpenStruct.new(merged: true, sha: "trainsha789")
      end
      allow(git).to receive(:run).with("fetch", "https://push.example/repo.git", "refs/heads/master", any_args) do
        fetched_merge = true if merged
      end
      allow(git).to receive(:run).with("merge-base", "--is-ancestor", "a-landed-1", "trainsha789", any_args) do
        raise missing_commit_error([ "merge-base" ], "trainsha789") unless fetched_merge
      end

      handler.call

      expect(fetched_merge).to be(true)
      apply_pending_job_closures!
      expect(a.reload).to be_closed
      expect(a.closure_reason).to eq("pr_merged")
      expect(train.members.find_by(job: a).state).to eq("merged")
    end

    it "does not fail a member solely because the land workspace is missing the integration merge commit locally (fatal: Not a valid commit name)" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_land", train, a)
      allow(handler).to receive(:repository).and_return(repository)
      git = stub_git(handler)
      # Recorded by *this* workflow's own merge_train_build step, moments
      # before this land step runs -- created after the workflow itself.
      record_landed_commit!(a, sha: "a-landed-1")
      allow(git).to receive(:run)
        .with("cat-file", "-e", "trainsha789^{commit}", chdir: "/tmp/ws")
        .and_raise(missing_object_error([ "cat-file", "-e", "trainsha789^{commit}" ], "trainsha789"))
      # Even after the fetch attempt, this workspace still can't resolve the
      # commit (e.g. the fetch itself failed, or objects were pruned) --
      # production evidence: a real merge train logged exactly this message
      # for every member.
      allow(git).to receive(:run)
        .with("merge-base", "--is-ancestor", "a-landed-1", "trainsha789", chdir: "/tmp/ws")
        .and_raise(missing_commit_error([ "merge-base", "--is-ancestor", "a-landed-1", "trainsha789" ], "trainsha789"))
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))

      handler.call

      apply_pending_job_closures!
      expect(a.reload).to be_closed
      expect(a.closure_reason).to eq("pr_merged")
      expect(train.members.find_by(job: a).state).to eq("merged")
      logs = handler.run.job_logs.pluck(:chunk).join("\n")
      expect(logs).to include("could not verify")
      expect(logs).to include("trusting this workflow's own build-time record")
    end

    it "still fails a genuinely stale carryover member even when the ancestry check reports a missing local object" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      # A LandedCommit row left over from an earlier (different) train
      # attempt, predating this workflow -- not positive evidence for
      # *this* landing, unlike the case above.
      travel_to(1.hour.ago) { record_landed_commit!(a, sha: "a-landed-1") }
      handler = step_handler(described_class, "merge_train_land", train, a)
      allow(handler).to receive(:repository).and_return(repository)
      git = stub_git(handler)
      allow(git).to receive(:run)
        .with("cat-file", "-e", "trainsha789^{commit}", chdir: "/tmp/ws")
        .and_raise(missing_object_error([ "cat-file", "-e", "trainsha789^{commit}" ], "trainsha789"))
      allow(git).to receive(:run)
        .with("merge-base", "--is-ancestor", "a-landed-1", "trainsha789", chdir: "/tmp/ws")
        .and_raise(missing_commit_error([ "merge-base", "--is-ancestor", "a-landed-1", "trainsha789" ], "trainsha789"))
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))

      handler.call

      expect(a.reload).not_to be_closed
      expect(train.members.find_by(job: a).state).to eq("failed")
      expect(train.reload.state).to eq("succeeded")
      expect(train.failure_reason).to be_nil
    end

    it "stores the integration merge SHA as landed_sha on all member Jobs" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      record_landed_commit!(a, sha: "a-landed-1")
      record_landed_commit!(b, sha: "b-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, b)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))

      handler.call

      expect(a.reload.landed_sha).to eq("trainsha789")
      expect(b.reload.landed_sha).to eq("trainsha789")
    end

    it "records one LandedCommit row for the integration merge, attributed to the Epic (not a member Job)" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      record_landed_commit!(a, sha: "a-landed-1")
      record_landed_commit!(b, sha: "b-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, b)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))

      handler.call

      rows = LandedCommit.where(kind: "integration_merge")
      expect(rows.pluck(:sha, :landable_type, :landable_id)).to eq([ [ "trainsha789", "Epic", epic.id ] ])
      expect(LandedCommit.where(landable: a, kind: "integration_merge")).to be_empty
      expect(LandedCommit.where(landable: b, kind: "integration_merge")).to be_empty
    end

    it "records one LandedCommit row for the integration merge, attributed to the MergeTrain (not a member Job), for a bundle-backed train" do
      a = Factories.job_record(
        user: user, repository: repository, epic: nil,
        issue_number: 1, state: "landing", pr_number: 501, branch_name: "syrus/issue-1"
      )
      train = MergeTrain.create!(
        repository: repository, base_branch: "master", priority: "medium",
        integration_branch: "syrus/job-bundle-1"
      )
      MergeTrainMember.create!(merge_train: train, job: a, position: 0)
      record_landed_commit!(a, sha: "a-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, a)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))

      handler.call

      rows = LandedCommit.where(kind: "integration_merge")
      expect(rows.pluck(:sha, :landable_type, :landable_id)).to eq([ [ "trainsha789", "MergeTrain", train.id ] ])
      expect(LandedCommit.where(landable: a, kind: "integration_merge")).to be_empty
    end

    it "deletes the integration branch and each member branch after landing" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      record_landed_commit!(a, sha: "a-landed-1")
      record_landed_commit!(b, sha: "b-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, b)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))

      handler.call

      expect(client).to have_received(:delete_branch).with("acme/widgets", train.integration_branch)
      expect(client).to have_received(:delete_branch).with("acme/widgets", a.branch_name)
      expect(client).to have_received(:delete_branch).with("acme/widgets", b.branch_name)
      expect(a.reload.branch_deleted_at).to be_present
      expect(b.reload.branch_deleted_at).to be_present
    end

    it "retargets a stacked child outside the train onto the train base before deleting its parent branch" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      b.update_columns(parent_job_id: a.id)
      child = member_job(issue_number: 3, state: "implemented")
      child.update_columns(parent_job_id: b.id)
      train = build_train([ a, b ])
      record_landed_commit!(a, sha: "a-landed-1")
      record_landed_commit!(b, sha: "b-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, b)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))
      calls = []
      allow(client).to receive(:update_pull_request_base) { |_slug, number, base:| calls << [ :retarget, number, base ] }
      allow(client).to receive(:delete_branch) { |_slug, branch| calls << [ :delete, branch ] }

      handler.call

      # GitHub closes an open PR the moment its base branch is deleted, so the
      # child must already point at the train base when b's branch goes.
      expect(calls).to include([ :retarget, child.pr_number, "master" ])
      expect(calls.index([ :retarget, child.pr_number, "master" ])).to be < calls.index([ :delete, b.branch_name ])
      # b landed in the same train as a; its PR is closed, so it is not retargeted.
      expect(calls).not_to include([ :retarget, b.pr_number, anything ])
    end

    it "skips member branch deletion when branch_name is absent" do
      a = member_job(issue_number: 1)
      a.update!(branch_name: nil)
      train = build_train([ a ])
      record_landed_commit!(a, sha: "a-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, a)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))

      handler.call

      expect(client).not_to have_received(:delete_branch).with("acme/widgets", nil)
      apply_pending_job_closures!
      expect(a.reload).to be_closed
      expect(a.branch_deleted_at).to be_nil
    end

    it "does not fail a landed train when branch cleanup is left for later" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      record_landed_commit!(a, sha: "a-landed-1")
      record_landed_commit!(b, sha: "b-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, b)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))
      allow(client).to receive(:delete_branch)
        .with("acme/widgets", train.integration_branch)
        .and_return(false)
      allow(client).to receive(:delete_branch)
        .with("acme/widgets", a.branch_name)
        .and_return(false)

      handler.call

      expect(train.reload.state).to eq("succeeded")
      apply_pending_job_closures!
      expect(a.reload).to be_closed
      expect(a.branch_deleted_at).to be_nil
      expect(b.reload.branch_deleted_at).to be_present
    end

    it "does not fail a landed train when member PR cleanup fails" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      record_landed_commit!(a, sha: "a-landed-1")
      record_landed_commit!(b, sha: "b-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, b)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))
      allow(client).to receive(:add_issue_comment)
        .with("acme/widgets", a.pr_number, anything)
        .and_raise(octokit_error(Octokit::ServerError, status: 504, message: "Gateway Timeout"))
      allow(client).to receive(:close_pull_request)
        .with("acme/widgets", b.pr_number)
        .and_raise(octokit_error(Octokit::ServerError, status: 504, message: "Gateway Timeout"))

      expect { handler.call }.not_to raise_error

      expect(train.reload.state).to eq("succeeded")
      expect(train.members.pluck(:state).uniq).to eq([ "merged" ])
      apply_pending_job_closures!
      expect(a.reload).to be_closed
      apply_pending_job_closures!
      expect(b.reload).to be_closed
    end

    it "fails landing when GitHub does not report the integration PR merged" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_land", train, a)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: false))

      expect { handler.call }.to raise_error(Steps::Base::StepFailed)
      expect(client).to have_received(:merge_pull_request).at_least(:once)
      expect(train.reload.state).to eq("landing")
      expect(handler.workflow.pending_job_closures_by_id).to be_empty
      expect(a.reload).not_to be_closed
    end

    it "reuses an already-open integration PR on retry" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      record_landed_commit!(a, sha: "a-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, a)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))
      existing_pr = OpenStruct.new(number: 888, state: "open")
      allow(client).to receive(:open_pull_request_for_head).and_return(existing_pr)

      handler.call

      expect(client).not_to have_received(:create_pull_request)
      expect(client).to have_received(:update_pull_request_body)
        .with("acme/widgets", 888, a_string_including("Closes #1"))
      expect(client).to have_received(:merge_pull_request).with("acme/widgets", 888, hash_including(merge_method: "merge"))
      expect(handler.workflow.artifact("merge_train_pr_number")).to eq(888)
      apply_pending_job_closures!
      expect(a.reload).to be_closed
    end

    it "recovers when GitHub reports the integration PR already exists during creation" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      record_landed_commit!(a, sha: "a-landed-1")
      handler = step_handler(described_class, "merge_train_land", train, a)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_return(OpenStruct.new(merged: true, sha: "trainsha789"))
      existing_pr = OpenStruct.new(number: 888, state: "open")
      allow(client).to receive(:open_pull_request_for_head).and_return(nil, existing_pr)
      allow(client).to receive(:create_pull_request)
        .and_raise(Octokit::UnprocessableEntity.new(status: 422, body: { message: "A pull request already exists" }))

      handler.call

      expect(client).to have_received(:create_pull_request)
      expect(client).to have_received(:merge_pull_request).with("acme/widgets", 888, hash_including(merge_method: "merge"))
      expect(handler.workflow.artifact("merge_train_pr_number")).to eq(888)
      apply_pending_job_closures!
      expect(a.reload).to be_closed
    end

    context "with the merge lock" do
      let(:lock_key) { "merge:repository:#{repository.id}" }

      before do
        Steps::MergeLockControl.merge_lock_wait = 0
        Steps::MergeLockControl.merge_lock_poll = 0
      end

      after do
        Steps::MergeLockControl.merge_lock_wait = nil
        Steps::MergeLockControl.merge_lock_poll = nil
      end

      def holder_unit
        other = member_job(issue_number: 90)
        other_workflow = Workflows::AutoMerge.instantiate(job: other)
        attach_work_unit(other_workflow, state: "running")
      end

      it "fails without merging when another landing holds the lock past the wait budget" do
        a = member_job(issue_number: 1)
        train = build_train([ a ])
        handler = step_handler(described_class, "merge_train_land", train, a)
        handler.workflow.set_artifact!("merge_train_base_sha", "basesha123")
        allow(handler).to receive(:repository).and_return(repository)
        stub_git(handler)
        attach_work_unit(handler.workflow, state: "running")
        lock = holder_unit.work_unit_locks.create!(lock_key: lock_key)

        expect { handler.call }.to raise_error(Steps::Base::StepFailed)
        expect(client).not_to have_received(:create_pull_request)
        expect(client).not_to have_received(:merge_pull_request)
        expect(WorkUnitLock.active).to include(lock)
      end

      it "waits for the holder, then takes the base-moved path and releases the lock" do
        a = member_job(issue_number: 1)
        train = build_train([ a ])
        handler = step_handler(described_class, "merge_train_land", train, a)
        handler.workflow.set_artifact!("merge_train_base_sha", "oldbase111")
        allow(handler).to receive(:repository).and_return(repository)
        stub_git(handler, base: "newbase222")
        unit = attach_work_unit(handler.workflow, state: "running")
        holder_lock = holder_unit.work_unit_locks.create!(lock_key: lock_key)
        Steps::MergeLockControl.merge_lock_wait = 30
        Steps::MergeLockControl.merge_lock_poll = 0.001
        # The holder finishes its merge while this landing is waiting.
        allow(handler).to receive(:sleep) { holder_lock.release! }

        expect { handler.call }.to raise_error(Steps::MergeTrainLand::BaseMoved)

        expect(holder_lock.reload.released_at).to be_present
        expect(unit.work_unit_locks.where(lock_key: lock_key)).to exist
        expect(unit.work_unit_locks.active.where(lock_key: lock_key)).to be_empty
      end
    end

    it "raises BaseMoved (not StepFailed) and sets failure_code when the base branch moved after build" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_land", train, a)
      handler.workflow.set_artifact!("merge_train_base_sha", "oldbase111")
      allow(handler).to receive(:repository).and_return(repository)
      git = stub_git(handler, base: "newbase222")

      expect { handler.call }.to raise_error(Steps::MergeTrainLand::BaseMoved) { |error|
        expect(error.problem.code).to eq("merge_train_rebuild_required")
        expect(error.problem.evidence).to include(
          rebuild_reason: "base_moved", built_base_sha: "oldbase111", current_base_sha: "newbase222"
        )
      }
      expect(git).to have_received(:run).with("fetch", "https://push.example/repo.git", "refs/heads/master", chdir: "/tmp/ws")
      expect(git).not_to have_received(:run).with("push", anything, any_args)
      expect(client).not_to have_received(:create_pull_request)
      expect(client).not_to have_received(:close_pull_request)
      expect(handler.step.reload.details["failure_code"]).to eq(Steps::MergeTrainLand::BaseMoved::FAILURE_CODE)
      expect(handler.workflow.artifact("merge_train_stale_base")).to include(
        "built_base_sha" => "oldbase111",
        "current_base_sha" => "newbase222"
      )
    end

    it "fails before pushing when an old land workflow has no recorded base SHA" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_land", train, a)
      handler.workflow.update!(artifacts: { "merge_train_id" => train.id })
      allow(handler).to receive(:repository).and_return(repository)
      git = stub_git(handler, base: "currentbase333")

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.evidence).to include(rebuild_reason: "built_base_unknown", current_base_sha: "currentbase333")
      }
      expect(git).to have_received(:run).with("fetch", "https://push.example/repo.git", "refs/heads/master", chdir: "/tmp/ws")
      expect(git).not_to have_received(:run).with("push", anything, any_args)
      expect(client).not_to have_received(:create_pull_request)
      expect(handler.workflow.artifact("merge_train_stale_base")).to include(
        "built_base_sha" => nil,
        "current_base_sha" => "currentbase333",
        "reason" => "missing_built_base_sha"
      )
    end

    it "closes the integration PR and fails genuinely when GitHub refuses a same-base merge" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_land", train, a)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(client).to receive(:merge_pull_request)
        .and_raise(octokit_error(Octokit::MethodNotAllowed, status: 405, message: "Pull Request has merge conflicts"))

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
        expect(error.problem.code).to eq("merge_train_rebase_conflict")
        expect(error.evidence).to include(pr_number: 777)
      end
      expect(client).to have_received(:create_pull_request)
      expect(client).to have_received(:add_issue_comment).with("acme/widgets", 777, include("could not be merged cleanly"))
      expect(client).to have_received(:close_pull_request).with("acme/widgets", 777)
      expect(handler.workflow.artifact("merge_train_stale_base")).to be_nil
      expect(a.reload).not_to be_closed
    end

    # Regression: GitHub answered a fully graded train's merge with 405 "Base
    # branch was modified" while the base was unchanged. Syrus called it a
    # conflict, closed the integration PR and discarded four rounds of fixes.
    it "retries a merge GitHub refuses as base-modified while the base is unchanged" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_land", train, a)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      delays = []
      allow(described_class).to receive(:merge_retry_sleeper).and_return(->(seconds) { delays << seconds })
      calls = 0
      allow(client).to receive(:merge_pull_request) do
        calls += 1
        raise octokit_error(Octokit::MethodNotAllowed, status: 405, message: "Base branch was modified. Review and try the merge again.") if calls == 1

        # A real merge response carries the merge commit; without one the land
        # step asks GitHub for it before trusting the merge.
        OpenStruct.new(merged: true, sha: "trainsha789")
      end

      handler.call

      expect(train.reload.state).to eq("succeeded")
      expect(delays).to be_present.and all(be_positive)
      expect(client).not_to have_received(:add_issue_comment).with("acme/widgets", 777, include("could not be merged cleanly"))
      expect(client).not_to have_received(:close_pull_request).with("acme/widgets", 777)
    end

    # The retry is decided from the unchanged base SHA, not the refusal text.
    it "retries a merge GitHub refuses with unrelated text while the base is unchanged" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_land", train, a)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      delays = []
      allow(described_class).to receive(:merge_retry_sleeper).and_return(->(seconds) { delays << seconds })
      calls = 0
      allow(client).to receive(:merge_pull_request) do
        calls += 1
        raise octokit_error(Octokit::MethodNotAllowed, status: 405, message: "Required status checks expected") if calls == 1

        OpenStruct.new(merged: true, sha: "trainsha789")
      end

      handler.call

      expect(train.reload.state).to eq("succeeded")
      expect(delays).to be_present.and all(be_positive)
      expect(client).not_to have_received(:close_pull_request).with("acme/widgets", 777)
    end

    it "fails as before once GitHub keeps reporting the base as modified" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_land", train, a)
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)
      allow(described_class).to receive(:merge_retry_sleeper).and_return(->(_seconds) { })
      allow(client).to receive(:merge_pull_request)
        .and_raise(octokit_error(Octokit::MethodNotAllowed, status: 405, message: "Base branch was modified. Review and try the merge again."))

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
        expect(error.problem.code).to eq("merge_train_rebase_conflict")
        expect(error.evidence).to include(pr_number: 777)
      end
      expect(client).to have_received(:merge_pull_request).at_least(:twice)
      expect(client).to have_received(:close_pull_request).with("acme/widgets", 777)
    end

    it "closes the integration PR and raises BaseMoved when GitHub refuses after the base moved" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      handler = step_handler(described_class, "merge_train_land", train, a)
      handler.workflow.set_artifact!("merge_train_base_sha", "oldbase111")
      allow(handler).to receive(:repository).and_return(repository)
      git = stub_git(handler, base: "oldbase111")
      allow(git).to receive(:run)
        .with("rev-parse", "FETCH_HEAD", chdir: "/tmp/ws")
        .and_return("oldbase111\n", "newbase222\n")
      allow(client).to receive(:merge_pull_request)
        .and_raise(octokit_error(Octokit::MethodNotAllowed, status: 405, message: "Pull Request has merge conflicts"))

      expect { handler.call }.to raise_error(Steps::MergeTrainLand::BaseMoved)
      expect(client).to have_received(:add_issue_comment).with("acme/widgets", 777, include("will attempt incremental rebase"))
      expect(client).to have_received(:close_pull_request).with("acme/widgets", 777)
      expect(handler.step.reload.details["failure_code"]).to eq(Steps::MergeTrainLand::BaseMoved::FAILURE_CODE)
      expect(handler.workflow.artifact("merge_train_stale_base")).to include(
        "built_base_sha" => "oldbase111",
        "current_base_sha" => "newbase222",
        "reason" => "base_moved"
      )
    end
  end

  describe Steps::MergeTrainRebase do
    let(:client) { GithubClient.new(user: user, access_token: "token") }

    before do
      allow(GithubClient).to receive(:for).and_return(client)
      allow(repository).to receive(:authenticated_push_url).and_return("https://push.example/repo.git")
    end

    def rebase_step_handler(train)
      workflow = Workflow.create!(
        job: train.member_jobs.last,
        trigger_kind: "merge_train",
        artifacts: {
          "merge_train_id" => train.id,
          Steps::MergeTrainLand::BASE_SHA_ARTIFACT => "oldbase111"
        }
      )
      step = Step.create!(workflow: workflow, kind: "merge_train_rebase", position: 0)
      run = Run.create!(job: train.member_jobs.last, step: step, trigger_kind: "merge_train")
      described_class.new(run)
    end

    # `loop_id` mirrors StepDispatcher#materialize_branch_steps!, which gives the
    # Try branch's grade loop its own id -- that is what makes the branch's
    # grader_collect a retry_until barrier.
    def append_recovery_steps(handler, loop_id: nil)
      rebase_step = handler.step
      agent_rebase = Step.create!(workflow: handler.workflow, kind: "merge_train_agent_rebase", position: 1)
      prepare = Step.create!(workflow: handler.workflow, kind: "prepare", position: 2)
      fanout = Step.create!(workflow: handler.workflow, kind: "grader_fanout", position: 3, loop_id: loop_id, iteration: 1)
      collect = Step.create!(workflow: handler.workflow, kind: "grader_collect", position: 4, loop_id: loop_id, iteration: 1)
      land = Step.create!(workflow: handler.workflow, kind: "merge_train_land_after_rebase", position: 5)
      rebase_step.update!(next_step: agent_rebase)
      agent_rebase.update!(next_step: prepare)
      prepare.update!(next_step: fanout)
      fanout.update!(next_step: collect)
      collect.update!(next_step: land)
    end

    it "rebases the integration branch onto the new base and updates the base SHA artifact" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_branch: "syrus/merge-train-epic-#{epic.id}-x", integration_sha: "intsha111")

      handler = rebase_step_handler(train)
      append_recovery_steps(handler)
      allow(handler).to receive(:repository).and_return(repository)
      workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "x")
      git = instance_double(GitRunner)
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(git).to receive(:run)
      allow(git).to receive(:run).with("rev-parse", "FETCH_HEAD", chdir: "/tmp/ws").and_return("newbase222\n")
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/ws").and_return("newintsha999\n")
      # After `git rebase`, the integration branch ref moves with HEAD -- which
      # is what lets publish_integration_head! push it without re-checkout.
      allow(git).to receive(:run).with("rev-parse", "--verify", "refs/heads/#{train.integration_branch}", chdir: "/tmp/ws").and_return("newintsha999\n")
      allow(git).to receive(:run)
        .with("ls-remote", "--heads", "https://push.example/repo.git", "refs/heads/#{train.integration_branch}", chdir: "/tmp/ws")
        .and_return("remotetip111\trefs/heads/#{train.integration_branch}\n")

      handler.call

      expect(git).to have_received(:run).with("checkout", "-B", train.integration_branch, "intsha111", chdir: "/tmp/ws")
      expect(git).to have_received(:run).with("fetch", "https://push.example/repo.git", "refs/heads/master", chdir: "/tmp/ws")
      expect(git).to have_received(:run).with("rebase", "FETCH_HEAD", chdir: "/tmp/ws")
      expect(handler.workflow.steps.find_by!(kind: "merge_train_agent_rebase")).to be_skipped
      expect(handler.workflow.artifact(Steps::MergeTrainLand::BASE_SHA_ARTIFACT)).to eq("newbase222")
      expect(train.reload.integration_sha).to eq("newintsha999")
      # The rebase rewrites the integration branch, so until it is pushed the
      # new head exists on one worker's disk and nowhere else -- and the land
      # step that needs it is not pinned to that worker. A production train
      # was lost exactly there, its land step refusing with
      # RequiredBranchUnavailable on a different node.
      expect(git).to have_received(:run).with(
        "push", "--force-with-lease=refs/heads/#{train.integration_branch}:remotetip111",
        "https://push.example/repo.git", "HEAD:refs/heads/#{train.integration_branch}", chdir: "/tmp/ws"
      )
      expect(handler.workflow.artifact(WorkflowWorkspace::REQUIRED_BRANCH_ARTIFACT)).to eq(train.integration_branch)
    end

    it "recreates and checks out the integration branch from integration_sha before rebasing" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_branch: "syrus/job-bundle-4705", integration_sha: "intsha111")

      handler = rebase_step_handler(train)
      allow(handler).to receive(:repository).and_return(repository)
      workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "syrus/issue-1")
      git = instance_double(GitRunner)
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(git).to receive(:run)
      expect(git).to receive(:run).with("checkout", "-B", "syrus/job-bundle-4705", "intsha111", chdir: "/tmp/ws").ordered
      expect(git).to receive(:run).with("fetch", "https://push.example/repo.git", "refs/heads/master", chdir: "/tmp/ws").ordered
      expect(git).to receive(:run).with("rev-parse", "FETCH_HEAD", chdir: "/tmp/ws").ordered.and_return("newbase222\n")
      expect(git).to receive(:run).with("rebase", "FETCH_HEAD", chdir: "/tmp/ws").ordered
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/ws").and_return("newintsha999\n")
      # After `git rebase`, the integration branch ref moves with HEAD -- which
      # is what lets publish_integration_head! push it without re-checkout.
      allow(git).to receive(:run).with("rev-parse", "--verify", "refs/heads/#{train.integration_branch}", chdir: "/tmp/ws").and_return("newintsha999\n")

      handler.call
    end

    it "carries forward a prior merge-train validation across a clean rebase that left the graded base in place" do
      repository.update!(trust_clean_rebase_grade: true)
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_branch: "syrus/merge-train-epic-#{epic.id}-x", integration_sha: "intsha111")
      prior = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        artifacts: {
          LandingValidationCache::ARTIFACT_KEY => {
            "required_graders_passed" => true,
            "head_sha" => "intsha111",
            "tree_sha" => "oldtree111",
            "base_sha" => "oldbase111",
            "base_ref" => "master",
            "grader_fingerprint" => "fp",
            "changed_files_fingerprint" => LandingValidationCache.changed_files_fingerprint([ "app/models/job.rb" ]),
            "validation_source" => "graders"
          }
        }
      )
      Step.create!(workflow: prior, kind: "merge_train_land", position: 0)

      handler = rebase_step_handler(train)
      # Production shape: the Try branch materializes the recovery grade loop
      # with its own loop_id, which makes the skipped grader_collect a
      # retry_until barrier gating everything after it.
      append_recovery_steps(handler, loop_id: "recovery-loop")
      allow(handler).to receive(:repository).and_return(repository)
      workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "x")
      git = instance_double(GitRunner)
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(handler).to receive(:quiet_git).and_return(git)
      allow(git).to receive(:run)
      # The fetched base tip is the one the prior grade ran on.
      allow(git).to receive(:run).with("rev-parse", "FETCH_HEAD", chdir: "/tmp/ws").and_return("oldbase111\n")
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/ws").and_return("newintsha999\n")
      # After `git rebase`, the integration branch ref moves with HEAD -- which
      # is what lets publish_integration_head! push it without re-checkout.
      allow(git).to receive(:run).with("rev-parse", "--verify", "refs/heads/#{train.integration_branch}", chdir: "/tmp/ws").and_return("newintsha999\n")
      allow(git).to receive(:run).with("rev-parse", "HEAD^{tree}", chdir: "/tmp/ws").and_return("newtree999\n")
      allow(git).to receive(:run).with("diff", "--name-only", "oldbase111...HEAD", chdir: "/tmp/ws").and_return("app/models/job.rb\n")
      target_graph = TargetGraph.new
      allow(TargetGraph::Compiler).to receive(:compile).with(Pathname.new("/tmp/ws")).and_return(target_graph)
      expect(GraderConclusionCache).to receive(:fingerprint_for_plan).with(anything, target_graph: target_graph).and_return("fp")

      handler.call

      artifact = handler.workflow.reload.artifact(LandingValidationCache::ARTIFACT_KEY)
      expect(artifact).to include(
        "head_sha" => "newintsha999",
        "tree_sha" => "newtree999",
        "base_sha" => "oldbase111",
        "base_ref" => "master",
        "grader_fingerprint" => "fp",
        "changed_files_fingerprint" => LandingValidationCache.changed_files_fingerprint([ "app/models/job.rb" ]),
        "validation_source" => "clean_rebase"
      )
      expect(handler.workflow.steps.find_by!(kind: "prepare")).to be_skipped
      expect(handler.workflow.steps.find_by!(kind: "grader_fanout")).to be_skipped
      expect(handler.workflow.steps.find_by!(kind: "merge_train_land_after_rebase")).to be_queued
      expect(handler.workflow.artifact(LandingThroughputMetrics::ARTIFACT_KEY).dig("validation_decisions").last).to include(
        "context" => "merge_train_rebase",
        "outcome" => "skipped",
        "match_type" => "clean_rebase_carry_forward",
        "reason" => "prior required-grader validation matches current grader configuration",
        "head_sha" => "newintsha999",
        "base_sha" => "oldbase111",
        "source_workflow_id" => prior.id
      )
      expect(handler.run.job_logs.pluck(:chunk).join("\n")).to include("merge_train_rebase: carried green grade across clean rebase")
      # Carrying the grade forward retires the recovery grade loop, so its
      # barrier must say it is superseded and the land step it leaves queued
      # must actually be dispatchable. Without both, the step is never ready,
      # never gets a Run, and the train stalls with nothing marked failed.
      collect = handler.workflow.steps.find_by!(kind: "grader_collect")
      land = handler.workflow.steps.find_by!(kind: "merge_train_land_after_rebase")
      expect(collect).to be_retry_until_barrier_superseded
      expect { StepDispatcher.advance_from(collect) }.to change { land.reload.runs.count }.by(1)
    end

    # Regression: with trust_clean_rebase_grade on, a train whose base moved
    # (another landing merged first) still threw its grade away on a clean
    # rebase, so every train beaten to the merge graded again from scratch.
    it "carries forward merge-train validation when a clean rebase lands on a moved base" do
      repository.update!(trust_clean_rebase_grade: true)
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_branch: "syrus/merge-train-epic-#{epic.id}-x", integration_sha: "intsha111")
      prior = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        artifacts: {
          LandingValidationCache::ARTIFACT_KEY => {
            "required_graders_passed" => true,
            "head_sha" => "intsha111",
            "base_sha" => "oldbase111",
            "base_ref" => "master",
            "grader_fingerprint" => "fp",
            "changed_files_fingerprint" => LandingValidationCache.changed_files_fingerprint([ "app/models/job.rb" ]),
            "validation_source" => "graders"
          }
        }
      )
      Step.create!(workflow: prior, kind: "merge_train_land", position: 0)

      handler = rebase_step_handler(train)
      append_recovery_steps(handler, loop_id: "recovery-loop")
      allow(handler).to receive(:repository).and_return(repository)
      workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "x")
      git = instance_double(GitRunner)
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(handler).to receive(:quiet_git).and_return(git)
      allow(git).to receive(:run)
      allow(git).to receive(:run).with("rev-parse", "FETCH_HEAD", chdir: "/tmp/ws").and_return("newbase222\n")
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/ws").and_return("newintsha999\n")
      allow(git).to receive(:run).with("rev-parse", "--verify", "refs/heads/#{train.integration_branch}", chdir: "/tmp/ws").and_return("newintsha999\n")
      allow(git).to receive(:run).with("rev-parse", "HEAD^{tree}", chdir: "/tmp/ws").and_return("newtree999\n")
      allow(git).to receive(:run).with("diff", "--name-only", "newbase222...HEAD", chdir: "/tmp/ws").and_return("app/models/job.rb\n")
      allow(TargetGraph::Compiler).to receive(:compile).with(Pathname.new("/tmp/ws")).and_return(TargetGraph.new)
      allow(GraderConclusionCache).to receive(:fingerprint_for_plan).and_return("fp")

      handler.call

      expect(handler.workflow.reload.artifact(LandingValidationCache::ARTIFACT_KEY)).to include(
        "head_sha" => "newintsha999", "base_sha" => "newbase222", "validation_source" => "clean_rebase"
      )
      expect(handler.workflow.steps.find_by!(kind: "grader_fanout")).to be_skipped
      expect(handler.workflow.steps.find_by!(kind: "merge_train_land_after_rebase")).to be_queued
      expect(handler.run.job_logs.pluck(:chunk).join("\n")).to include("merge_train_rebase: carried green grade across clean rebase")
    end

    it "regrades a clean rebase onto a moved base when the repository does not trust clean rebases" do
      repository.update!(trust_clean_rebase_grade: false)
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_branch: "syrus/merge-train-epic-#{epic.id}-x", integration_sha: "intsha111")
      prior = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        artifacts: {
          LandingValidationCache::ARTIFACT_KEY => {
            "required_graders_passed" => true, "head_sha" => "intsha111", "base_sha" => "oldbase111",
            "base_ref" => "master", "grader_fingerprint" => "fp",
            "changed_files_fingerprint" => LandingValidationCache.changed_files_fingerprint([ "app/models/job.rb" ]),
            "validation_source" => "graders"
          }
        }
      )
      Step.create!(workflow: prior, kind: "merge_train_land", position: 0)

      handler = rebase_step_handler(train)
      append_recovery_steps(handler, loop_id: "recovery-loop")
      allow(handler).to receive(:repository).and_return(repository)
      workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "x")
      git = instance_double(GitRunner)
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(handler).to receive(:quiet_git).and_return(git)
      allow(git).to receive(:run)
      allow(git).to receive(:run).with("rev-parse", "FETCH_HEAD", chdir: "/tmp/ws").and_return("newbase222\n")
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/ws").and_return("newintsha999\n")
      allow(git).to receive(:run).with("rev-parse", "--verify", "refs/heads/#{train.integration_branch}", chdir: "/tmp/ws").and_return("newintsha999\n")
      allow(git).to receive(:run).with("rev-parse", "HEAD^{tree}", chdir: "/tmp/ws").and_return("newtree999\n")
      allow(git).to receive(:run).with("diff", "--name-only", "newbase222...HEAD", chdir: "/tmp/ws").and_return("app/models/job.rb\n")

      handler.call

      expect(handler.workflow.reload.artifact(LandingValidationCache::ARTIFACT_KEY)).to be_nil
      expect(handler.workflow.steps.find_by!(kind: "grader_fanout")).to be_queued
      expect(handler.workflow.steps.find_by!(kind: "grader_collect")).to be_queued
    end

    it "does not carry forward merge-train validation when the required grader set changed" do
      repository.update!(trust_clean_rebase_grade: true)
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_branch: "syrus/merge-train-epic-#{epic.id}-x", integration_sha: "intsha111")
      prior = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        artifacts: {
          LandingValidationCache::ARTIFACT_KEY => {
            "required_graders_passed" => true,
            "head_sha" => "intsha111",
            "base_sha" => "oldbase111",
            "base_ref" => "master",
            "grader_fingerprint" => "old-fp",
            "changed_files_fingerprint" => LandingValidationCache.changed_files_fingerprint([ "app/models/job.rb" ])
          }
        }
      )
      Step.create!(workflow: prior, kind: "merge_train_land", position: 0)

      handler = rebase_step_handler(train)
      append_recovery_steps(handler)
      allow(handler).to receive(:repository).and_return(repository)
      workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "x")
      git = instance_double(GitRunner)
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(handler).to receive(:quiet_git).and_return(git)
      allow(git).to receive(:run)
      allow(git).to receive(:run).with("rev-parse", "FETCH_HEAD", chdir: "/tmp/ws").and_return("oldbase111\n")
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/ws").and_return("newintsha999\n")
      # After `git rebase`, the integration branch ref moves with HEAD -- which
      # is what lets publish_integration_head! push it without re-checkout.
      allow(git).to receive(:run).with("rev-parse", "--verify", "refs/heads/#{train.integration_branch}", chdir: "/tmp/ws").and_return("newintsha999\n")
      allow(git).to receive(:run).with("rev-parse", "HEAD^{tree}", chdir: "/tmp/ws").and_return("newtree999\n")
      allow(git).to receive(:run).with("diff", "--name-only", "oldbase111...HEAD", chdir: "/tmp/ws").and_return("app/models/job.rb\n")
      allow(TargetGraph::Compiler).to receive(:compile).with(Pathname.new("/tmp/ws")).and_return(TargetGraph.new)
      allow(GraderConclusionCache).to receive(:fingerprint_for_plan).and_return("new-fp")

      handler.call

      expect(handler.workflow.reload.artifact(LandingValidationCache::ARTIFACT_KEY)).to be_nil
      expect(handler.workflow.steps.find_by!(kind: "grader_fanout")).to be_queued
      expect(handler.run.job_logs.pluck(:chunk).join("\n")).to include("required grader configuration changed")
    end

    it "leaves a conflicted mechanical rebase for merge_train_agent_rebase" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_branch: "syrus/merge-train-epic-#{epic.id}-x", integration_sha: "intsha111")

      handler = rebase_step_handler(train)
      allow(handler).to receive(:repository).and_return(repository)
      workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "x")
      git = instance_double(GitRunner)
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(git).to receive(:run)
      allow(git).to receive(:run).with("rev-parse", "FETCH_HEAD", chdir: "/tmp/ws").and_return("newbase222\n")
      allow(git).to receive(:run).with("rebase", "FETCH_HEAD", chdir: "/tmp/ws")
        .and_raise(GitRunner::GitError.new([ "git", "rebase", "FETCH_HEAD" ], 1, "CONFLICT (content): merge conflict in foo.rb"))

      expect { handler.call }.not_to raise_error
      expect(git).not_to have_received(:run).with("rebase", "--abort", chdir: "/tmp/ws")
      expect(handler.workflow.artifact("merge_train_rebase_new_base_sha")).to eq("newbase222")
      expect(handler.workflow.artifact("merge_train_rebase_reason")).to include("CONFLICT")
      expect(handler.workflow.artifact(Steps::MergeTrainLand::BASE_SHA_ARTIFACT)).to eq("oldbase111")
      expect(train.reload.integration_sha).to eq("intsha111")
    end
  end

  describe Steps::MergeTrainAgentRebase do
    it "lets the agent complete the in-progress integration rebase and updates train state" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_branch: "syrus/merge-train-epic-#{epic.id}-x", integration_sha: "intsha111")
      workflow = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        artifacts: {
          "merge_train_id" => train.id,
          "merge_train_rebase_new_base_sha" => "newbase222"
        }
      )
      step = Step.create!(workflow: workflow, kind: "merge_train_agent_rebase", position: 0)
      run = Run.create!(job: a, step: step, trigger_kind: "merge_train")
      handler = described_class.new(run)
      workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "x")
      git = instance_double(GitRunner)
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(handler).to receive(:run_agent)
      allow(RunCheckpointPublisher).to receive(:publish!)
      allow(git).to receive(:run)
      allow(git).to receive(:run).with("rev-parse", "--git-path", "rebase-merge", chdir: "/tmp/ws").and_return("/tmp/ws/.git/rebase-merge\n")
      allow(git).to receive(:run).with("rev-parse", "--git-path", "rebase-apply", chdir: "/tmp/ws").and_return("/tmp/ws/.git/rebase-apply\n")
      allow(git).to receive(:run).with("status", "--porcelain", chdir: "/tmp/ws").and_return("")
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/ws").and_return("newintsha999\n")
      allow(git).to receive(:run).with("rev-parse", "--verify", "refs/heads/#{train.integration_branch}", chdir: "/tmp/ws")
        .and_return("newintsha999\n")

      handler.call

      expect(handler).to have_received(:run_agent).with(prompt: run.reload.prompt)
      expect(run.prompt).to include(train.integration_branch, "newbase222")
      expect(git).to have_received(:run).with("merge-base", "--is-ancestor", "newbase222", "HEAD", chdir: "/tmp/ws")
      expect(git).to have_received(:run).with("merge-base", "--is-ancestor", "newbase222", train.integration_branch, chdir: "/tmp/ws")
      expect(workflow.artifact(Steps::MergeTrainLand::BASE_SHA_ARTIFACT)).to eq("newbase222")
      expect(train.reload.integration_sha).to eq("newintsha999")
      expect(run.head_sha).to eq("newintsha999")
      expect(RunCheckpointPublisher).to have_received(:publish!).with(hash_including(run: run))
      # An agent-resolved rebase rewrites the branch too, so its head is
      # local-only until pushed and the land step may run on another node.
      expect(git).to have_received(:run).with(
        "push", anything, "HEAD:refs/heads/#{train.integration_branch}", chdir: "/tmp/ws"
      )
    end

    context "recording what the agent's resolution touched" do
      let(:member) { member_job(issue_number: 1) }
      let(:train) do
        build_train([ member ]).tap do |t|
          t.update!(integration_branch: "syrus/merge-train-epic-#{epic.id}-x", integration_sha: "intsha111")
        end
      end
      let(:workflow) do
        Workflow.create!(
          job: member,
          trigger_kind: "merge_train",
          artifacts: {
            "merge_train_id" => train.id,
            "merge_train_rebase_new_base_sha" => "newbase222",
            "merge_train_rebase_pre_head_sha" => "prehead111"
          }
        )
      end
      let(:handler) do
        step = Step.create!(workflow: workflow, kind: "merge_train_agent_rebase", position: 0)
        described_class.new(Run.create!(job: member, step: step, trigger_kind: "merge_train"))
      end

      before do
        workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "x")
        git = instance_double(GitRunner)
        allow(handler).to receive(:workspace).and_return(workspace)
        allow(handler).to receive(:streaming_git).and_return(git)
        allow(handler).to receive(:run_agent)
        allow(git).to receive(:run)
        allow(git).to receive(:run).with("rev-parse", "--git-path", "rebase-merge", chdir: "/tmp/ws").and_return("/tmp/ws/.git/rebase-merge\n")
        allow(git).to receive(:run).with("rev-parse", "--git-path", "rebase-apply", chdir: "/tmp/ws").and_return("/tmp/ws/.git/rebase-apply\n")
        allow(git).to receive(:run).with("status", "--porcelain", chdir: "/tmp/ws").and_return("")
        allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/ws").and_return("newintsha999\n")
        allow(git).to receive(:run).with("rev-parse", "--verify", "refs/heads/#{train.integration_branch}", chdir: "/tmp/ws").and_return("newintsha999\n")
        allow(LandingAgenticRebase).to receive(:touched_files).and_return([ "app/models/job.rb" ])
      end

      it "records the touched files for the grade loop when the repository trusts clean rebases" do
        member.repository.update!(trust_clean_rebase_grade: true)

        handler.call

        expect(LandingAgenticRebase).to have_received(:touched_files).with(
          hash_including(base_sha: "newbase222", pre_head_sha: "prehead111", chdir: "/tmp/ws")
        )
        expect(workflow.reload.artifact(LandingAgenticRebase::ARTIFACT_KEY)).to include(
          "head_sha" => "newintsha999",
          "base_sha" => "newbase222",
          "base_ref" => train.base_branch,
          "pre_head_sha" => "prehead111",
          "touched_files" => [ "app/models/job.rb" ]
        )
      end

      it "records nothing when the repository does not trust clean rebases" do
        member.repository.update!(trust_clean_rebase_grade: false)

        handler.call

        expect(LandingAgenticRebase).not_to have_received(:touched_files)
        expect(workflow.reload.artifact(LandingAgenticRebase::ARTIFACT_KEY)).to be_nil
      end

      it "records nothing, so landing re-validates in full, when the touched files cannot be determined" do
        member.repository.update!(trust_clean_rebase_grade: true)
        allow(LandingAgenticRebase).to receive(:touched_files).and_return(nil)

        handler.call

        expect(workflow.reload.artifact(LandingAgenticRebase::ARTIFACT_KEY)).to be_nil
      end
    end

    it "fails before invoking the agent when the integration branch cannot be restored" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_branch: "syrus/job-bundle-4705", integration_sha: "missing123")
      workflow = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        artifacts: {
          "merge_train_id" => train.id,
          "merge_train_rebase_new_base_sha" => "newbase222"
        }
      )
      step = Step.create!(workflow: workflow, kind: "merge_train_agent_rebase", position: 0)
      run = Run.create!(job: a, step: step, trigger_kind: "merge_train")
      handler = described_class.new(run)
      workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "syrus/issue-1")
      git = instance_double(GitRunner)
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(handler).to receive(:run_agent)
      allow(git).to receive(:run).with("rev-parse", "--git-path", "rebase-merge", chdir: "/tmp/ws").and_return("/tmp/ws/.git/rebase-merge\n")
      allow(git).to receive(:run).with("rev-parse", "--git-path", "rebase-apply", chdir: "/tmp/ws").and_return("/tmp/ws/.git/rebase-apply\n")
      allow(git).to receive(:run).with("checkout", "-B", "syrus/job-bundle-4705", "missing123", chdir: "/tmp/ws")
        .and_raise(GitRunner::GitError.new([ "git", "checkout", "-B", "syrus/job-bundle-4705", "missing123" ], 128, "fatal: reference is not a tree: missing123"))

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.evidence).to include(rebuild_reason: "integration_branch_unavailable", integration_sha: "missing123")
      }
      expect(handler).not_to have_received(:run_agent)
    end

    it "does not recreate a missing integration ref from a member branch after the agent returns" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_branch: "syrus/job-bundle-4705", integration_sha: "intsha111")
      workflow = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        artifacts: {
          "merge_train_id" => train.id,
          "merge_train_rebase_new_base_sha" => "newbase222"
        }
      )
      step = Step.create!(workflow: workflow, kind: "merge_train_agent_rebase", position: 0)
      run = Run.create!(job: a, step: step, trigger_kind: "merge_train")
      handler = described_class.new(run)
      workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "syrus/issue-1")
      git = instance_double(GitRunner)
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(handler).to receive(:run_agent)
      allow(git).to receive(:run)
      allow(git).to receive(:run).with("rev-parse", "--git-path", "rebase-merge", chdir: "/tmp/ws").and_return("/tmp/ws/.git/rebase-merge\n")
      allow(git).to receive(:run).with("rev-parse", "--git-path", "rebase-apply", chdir: "/tmp/ws").and_return("/tmp/ws/.git/rebase-apply\n")
      allow(git).to receive(:run).with("status", "--porcelain", chdir: "/tmp/ws").and_return("")
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/ws").and_return("memberhead999\n")
      allow(git).to receive(:run).with("merge-base", "--is-ancestor", "newbase222", "HEAD", chdir: "/tmp/ws")
      allow(git).to receive(:run).with("rev-parse", "--verify", "refs/heads/syrus/job-bundle-4705", chdir: "/tmp/ws")
        .and_raise(GitRunner::GitError.new([ "git", "rev-parse", "--verify", "refs/heads/syrus/job-bundle-4705" ], 128, "fatal: Not a valid object name"))
      allow(git).to receive(:run).with("rev-parse", "--abbrev-ref", "HEAD", chdir: "/tmp/ws").and_return("syrus/issue-1\n")

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.evidence).to include(rebuild_reason: "integration_checkout_foreign", current_branch: "syrus/issue-1")
      }
      expect(git).not_to have_received(:run).with("checkout", "-B", "syrus/job-bundle-4705", "memberhead999", chdir: "/tmp/ws")
    end

    it "fails when the agent leaves the rebase in progress" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        artifacts: {
          "merge_train_id" => train.id,
          "merge_train_rebase_new_base_sha" => "newbase222"
        }
      )
      step = Step.create!(workflow: workflow, kind: "merge_train_agent_rebase", position: 0)
      run = Run.create!(job: a, step: step, trigger_kind: "merge_train")
      handler = described_class.new(run)
      workspace = prepared_step_workspace(handler.workflow, path: Pathname.new("/tmp/ws"), branch_name: "x")
      git = instance_double(GitRunner)
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(handler).to receive(:run_agent)
      allow(git).to receive(:run).with("rev-parse", "--git-path", "rebase-merge", chdir: "/tmp/ws").and_return(__dir__)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
        expect(error.problem.code).to eq("merge_train_rebase_conflict")
      end
      # Publishing happens only after the rebase is verified complete and on
      # the right base; an unverified result must not reach the remote.
      expect(git).not_to have_received(:run).with("push", any_args)
    end
  end

  describe Steps::MergeTrainLandAfterRebase do
    let(:client) { GithubClient.new(user: user, access_token: "token") }

    before do
      allow(GithubClient).to receive(:for).and_return(client)
      allow(repository).to receive(:authenticated_push_url).and_return("https://push.example/repo.git")
      allow(client).to receive(:open_pull_request_for_head).and_return(nil)
      allow(client).to receive(:create_pull_request).and_return(OpenStruct.new(number: 777))
      allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true, sha: "trainsha789"))
      allow(client).to receive(:add_issue_comment)
      allow(client).to receive(:close_pull_request)
      allow(client).to receive(:fetch_issue).and_return(OpenStruct.new(state: "open"))
      allow(client).to receive(:close_issue)
      allow(client).to receive(:delete_branch).and_return(true)
    end

    it "lands the rebased integration branch exactly like MergeTrainLand" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      record_landed_commit!(a, sha: "a-landed-1")
      handler = step_handler(described_class, "merge_train_land_after_rebase", train, a)
      handler.workflow.set_artifact!(Steps::MergeTrainLand::BASE_SHA_ARTIFACT, "basesha123")
      allow(handler).to receive(:repository).and_return(repository)
      stub_git(handler)

      handler.call

      expect(client).to have_received(:create_pull_request)
        .with("acme/widgets", hash_including(base: "master", head: train.integration_branch))
      expect(client).to have_received(:merge_pull_request).with("acme/widgets", 777, hash_including(merge_method: "merge"))
      expect(client).to have_received(:close_pull_request).with("acme/widgets", a.pr_number)
      apply_pending_job_closures!
      expect(a.reload).to be_closed
      expect(train.reload.state).to eq("succeeded")
    end
  end

  describe MergeTrainFailureHandler do
    def train_with_workflow(members, reason:, artifacts: {})
      train = build_train(members)
      workflow = Workflow.create!(
        job: members.last,
        trigger_kind: "merge_train",
        artifacts: { "merge_train_id" => train.id }.merge(artifacts),
        failure_reason: reason
      )
      [ train, workflow ]
    end

    def declare_problem!(workflow, members, problem_code)
      step = Step.create!(workflow: workflow, kind: "merge_train_land", position: 0)
      run = Run.create!(job: members.last, step: step, trigger_kind: "merge_train", state: "failed",
                        started_at: 5.minutes.ago, finished_at: 1.minute.ago)
      RunDiagnostic.create!(run: run, error_class: "Steps::Base::StepFailed", error_message: "boom",
                            problem_code: problem_code)
    end

    def train_with_workflow_and_failed_run(members, error_message:, problem_code: nil)
      train = build_train(members)
      workflow = Workflow.create!(
        job: members.last,
        trigger_kind: "merge_train",
        artifacts: { "merge_train_id" => train.id }
      )
      step = Step.create!(workflow: workflow, kind: "merge_train_land", position: 0)
      run = Run.create!(job: members.last, step: step, trigger_kind: "merge_train", state: "failed",
                        started_at: 5.minutes.ago, finished_at: 1.minute.ago)
      RunDiagnostic.create!(run: run, error_class: "Steps::Base::StepFailed", error_message: error_message,
                            problem_code: problem_code)
      [ train, workflow ]
    end

    it "fail_lands members (requires re-approval) on a genuine failure" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train, workflow = train_with_workflow([ a, b ], reason: "loop_exhausted_after_grader_failure")

      described_class.call(workflow: workflow)

      expect(a.reload.state).to eq("implemented")
      expect(b.reload.state).to eq("implemented")
      expect(train.reload.state).to eq("failed")
      expect(train.members.pluck(:state).uniq).to eq([ "failed" ])
    end

    it "defer_lands members (auto-retry) on a transient infrastructure blocker" do
      a = member_job(issue_number: 1)
      train, workflow = train_with_workflow([ a ], reason: "No space left on device")
      declare_problem!(workflow, [ a ], "storage_unavailable")

      described_class.call(workflow: workflow)

      expect(a.reload.state).to eq("approved")
      expect(train.reload.state).to eq("failed")
    end

    it "defer_lands members when the merge-train base moved and needs rebuilding" do
      a = member_job(issue_number: 1)
      train, workflow = train_with_workflow([ a ], reason: "merge_train: base moved from oldbase to newbase; rebuild required")
      declare_problem!(workflow, [ a ], "merge_train_rebuild_required")

      described_class.call(workflow: workflow)

      expect(a.reload.state).to eq("approved")
      expect(train.reload.state).to eq("failed")
    end

    # Worker death on an agentic train step used to fail the workflow and wait
    # for something else -- an operator, or RetryFailedStepEnqueuer -- to
    # resume it. The dispatcher now recovers it directly: the dead Run is
    # failed, a fresh queued Run is materialized on the same Step, and the
    # workflow keeps running. "Resume in place" is therefore automatic, and
    # asserting the old failed-then-manually-retried shape made this example
    # depend on a mechanism that no longer runs.
    #
    # What has to stay true either way is the train: a worker dying must not
    # terminalize it or release its members, because rebuilding the assembly
    # is the expensive part.
    it "resumes a worker_died merge_train_reconcile in place and preserves the train" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = Workflow.create!(
        job: a,
        trigger_kind: "merge_train",
        artifacts: { "merge_train_id" => train.id }
      )
      step = Step.create!(workflow: workflow, kind: "merge_train_reconcile", position: 0, state: "running")
      run = Run.create!(job: a, step: step, trigger_kind: "merge_train", state: "running")
      workflow.start!
      workflow.save!

      run.agent_outcome = "worker_died"
      run.fail!
      run.save!

      expect(run.reload).to be_failed
      # The Step is handed a fresh Run rather than being left failed.
      expect(step.reload).to be_queued
      expect(step.runs.order(:id).pluck(:state)).to eq([ "failed", "queued" ])
      expect(workflow.reload).to be_running

      expect(train.reload).not_to be_terminal
      expect(train.state).to eq("building")
      expect(train.members.pluck(:state).uniq).to eq([ "included" ])
      expect(a.reload).to be_landing
    end

    it "defer_lands members when an old merge-train land workflow needs rebuilding" do
      a = member_job(issue_number: 1)
      train, workflow = train_with_workflow([ a ], reason: "merge_train: missing built base SHA; rebuild required")
      declare_problem!(workflow, [ a ], "merge_train_rebuild_required")

      described_class.call(workflow: workflow)

      expect(a.reload.state).to eq("approved")
      expect(train.reload.state).to eq("failed")
    end

    context "when workflow.failure_reason is blank — stale-base artifact fallback" do
      it "defer_lands members when stale-base artifact records base_moved (not fail_lands)" do
        a = member_job(issue_number: 1)
        train, workflow = train_with_workflow(
          [ a ],
          reason: nil,
          artifacts: {
            "merge_train_stale_base" => {
              "base_branch" => "main",
              "built_base_sha" => "abc123456789000",
              "current_base_sha" => "def456789012000",
              "reason" => "base_moved"
            }
          }
        )

        described_class.call(workflow: workflow)

        expect(a.reload.state).to eq("approved")
        expect(train.reload.failure_reason).to match(/merge_train: base moved/)
        expect(train.reload.failure_reason).to match(/rebuild required/)
      end

      it "defer_lands members when stale-base artifact records missing_built_base_sha" do
        a = member_job(issue_number: 1)
        train, workflow = train_with_workflow(
          [ a ],
          reason: nil,
          artifacts: {
            "merge_train_stale_base" => {
              "base_branch" => "main",
              "built_base_sha" => nil,
              "current_base_sha" => "abc123",
              "reason" => "missing_built_base_sha"
            }
          }
        )

        described_class.call(workflow: workflow)

        expect(a.reload.state).to eq("approved")
        expect(train.reload.failure_reason).to match(/merge_train: missing built base SHA/)
      end
    end

    context "when workflow.failure_reason and stale-base artifact are blank — diagnostic fallback" do
      it "defer_lands members when the failed run diagnostic carries the stale-base error message" do
        a = member_job(issue_number: 1)
        train, workflow = train_with_workflow_and_failed_run(
          [ a ],
          error_message: "merge_train: base moved from oldbase123456 to newbase654321; rebuild required",
          problem_code: "merge_train_rebuild_required"
        )

        described_class.call(workflow: workflow)

        expect(a.reload.state).to eq("approved")
        expect(train.reload.failure_reason).to match(/merge_train: base moved/)
      end

      it "fail_lands members when the failed run diagnostic carries a genuine failure message" do
        a = member_job(issue_number: 1)
        train, workflow = train_with_workflow_and_failed_run(
          [ a ],
          error_message: "grader returned non-zero exit"
        )

        described_class.call(workflow: workflow)

        expect(a.reload.state).to eq("implemented")
      end
    end

    # Regression: a failing merge_train workflow used to drive its tip
    # Job (the workflow's job) to :failed via the generic
    # propagate_fail_to_job!, so the tip needed a wasteful full Retry
    # while the other members only needed re-approval. merge_train is now
    # a landing workflow, so the fail handler is the sole authority and
    # every member — tip included — lands on :implemented.
    it "leaves the tip member :implemented (not :failed) when the whole workflow fails" do
      a = member_job(issue_number: 1)
      tip = member_job(issue_number: 2)
      train = build_train([ a, tip ])
      workflow = Workflow.create!(job: tip, trigger_kind: "merge_train",
                                  artifacts: { "merge_train_id" => train.id })
      Step.create!(workflow: workflow, kind: "merge_train_build", position: 0)
      workflow.start!
      workflow.save!
      workflow.failure_reason = "merge_train: textual conflict integrating member"

      workflow.fail!
      workflow.save!

      expect(tip.reload.state).to eq("implemented")
      expect(a.reload.state).to eq("implemented")
      expect(train.reload.state).to eq("failed")
    end

    # MergeTrainFailureHandler itself is epic-agnostic (it only reads
    # workflow.artifact("merge_train_id") and walks train.members), but
    # it had no coverage against a bundle-backed (epic_id: nil,
    # priority: set) train until now. See the shared landing-retry feature.
    context "when the train is bundle-backed (epicless, epic_id: nil)" do
      def bundle_member_job(issue_number:, state: "landing", priority: "medium")
        Factories.job_record(
          user: user, repository: repository,
          issue_number: issue_number, state: state, priority: priority,
          pr_number: 700 + issue_number, branch_name: "syrus/issue-#{issue_number}"
        )
      end

      def build_bundle_train(members, priority: "medium")
        train = MergeTrain.create!(repository: repository, base_branch: "master", priority: priority,
                                  integration_branch: "syrus/job-bundle-#{repository.id}-x")
        members.each_with_index { |job, i| MergeTrainMember.create!(merge_train: train, job: job, position: i) }
        train
      end

      def bundle_workflow(train, owner_job, reason:)
        Workflow.create!(
          job: owner_job, trigger_kind: "merge_train",
          artifacts: { "merge_train_id" => train.id },
          failure_reason: reason
        )
      end

      it "fail_lands members (requires re-approval) on a genuine failure, same as an Epic-backed train" do
        a = bundle_member_job(issue_number: 101)
        b = bundle_member_job(issue_number: 102)
        train = build_bundle_train([ a, b ])
        workflow = bundle_workflow(train, b, reason: "loop_exhausted_after_grader_failure")

        described_class.call(workflow: workflow)

        expect(a.reload.state).to eq("implemented")
        expect(b.reload.state).to eq("implemented")
        expect(train.reload.epic_id).to be_nil
        expect(train.reload.priority).to eq("medium")
        expect(train.reload.state).to eq("failed")
        expect(train.members.pluck(:state).uniq).to eq([ "failed" ])
      end

      it "defer_lands members (auto-retry) on a transient infrastructure blocker" do
        a = bundle_member_job(issue_number: 103)
        b = bundle_member_job(issue_number: 104)
        train = build_bundle_train([ a, b ])
        workflow = bundle_workflow(train, b, reason: "No space left on device")
        declare_problem!(workflow, [ b ], "storage_unavailable")

        described_class.call(workflow: workflow)

        expect(a.reload.state).to eq("approved")
        expect(b.reload.state).to eq("approved")
        expect(train.reload.epic_id).to be_nil
        expect(train.reload.state).to eq("failed")
      end

      it "defer_lands members when the bundle's integration base moved and needs rebuilding" do
        a = bundle_member_job(issue_number: 105)
        train = build_bundle_train([ a ])
        workflow = bundle_workflow(train, a, reason: "merge_train: base moved from oldbase to newbase; rebuild required")
        declare_problem!(workflow, [ a ], "merge_train_rebuild_required")

        described_class.call(workflow: workflow)

        expect(a.reload.state).to eq("approved")
        expect(train.reload.state).to eq("failed")
      end

      it "marks a cancelled bundle train :cancelled (not :failed)" do
        a = bundle_member_job(issue_number: 106)
        b = bundle_member_job(issue_number: 107)
        train = build_bundle_train([ a, b ])
        workflow = bundle_workflow(train, b, reason: nil)

        described_class.call(workflow: workflow, cancelled: true)

        expect(a.reload.state).to eq("implemented")
        expect(b.reload.state).to eq("implemented")
        expect(train.reload.state).to eq("cancelled")
      end
    end
  end
end
