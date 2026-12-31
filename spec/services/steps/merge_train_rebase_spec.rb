require "rails_helper"

RSpec.describe Steps::MergeTrainRebase do
  # Regression: the clean-rebase grade carry-forward compared the fingerprint
  # Steps::GraderFanout had written against one built a different way here, so
  # the two digests never matched. In production that produced 79 declines and
  # zero carries, every one reported as "required grader configuration
  # changed" while the configuration was in fact identical -- so a clean
  # rebase of an already-green assembly regraded from scratch every time.
  #
  # The fingerprint must be built from TargetGraph::GradePlan, which spans
  # every project's graders, not from RepoGradePlan, which covers only the
  # root .syrus.yml.
  describe "landing validation after a clean rebase" do
    let(:path) { Rails.root }
    let(:repository) { Factories.repository(default_branch: "main", trust_clean_rebase_grade: true) }
    let(:job) { Factories.job_with_run(repository: repository, workflow_attrs: { trigger_kind: "merge_train" }, step_attrs: { kind: "merge_train_rebase" }) }

    def writer_fingerprint(trigger_kind:, iteration:)
      graph = TargetGraph::Compiler.compile(path)
      plan = LandingGraderPlan.effective(
        TargetGraph::GradePlan.for(workspace_path: path, graph: graph),
        trigger_kind: trigger_kind,
        iteration: iteration,
        repository: repository,
        job: job
      )
      GraderConclusionCache.fingerprint_for_plan(plan, target_graph: graph)
    end

    def reader_fingerprint
      train = MergeTrain.create!(repository: repository, base_branch: "main", priority: "medium", integration_branch: "syrus/train")
      handler = described_class.new(job.runs.sole)
      handler.workflow.set_artifact!("merge_train_id", train.id)
      allow(handler).to receive(:workspace).and_return(prepared_step_workspace(handler.workflow, path: path))
      git = GitRunner.new
      allow(git).to receive(:run) { |command, *| command == "rev-parse" ? "rebased" : "" }
      allow(handler).to receive_messages(streaming_git: git, quiet_git: git)
      allow(GithubAuthenticatedGit).to receive(:run).and_yield("https://example.test/train.git")
      allow(LandingValidationCache).to receive(:carry_forward_source_for) do |grader_fingerprint:, **|
        throw :lookup, grader_fingerprint
      end

      fingerprint = catch(:lookup) { handler.call }
      expect(fingerprint).to be_present
      fingerprint
    end

    it "matches the fingerprint a merge-train grader fanout writes" do
      expect(reader_fingerprint).to eq(writer_fingerprint(trigger_kind: "merge_train", iteration: 1))
    end

    it "spans every project's graders, not just the root config" do
      graph = TargetGraph::Compiler.compile(path)
      root_only = LandingGraderPlan.landing(RepoGradePlan.for(path))
      graph_wide = LandingGraderPlan.landing(TargetGraph::GradePlan.for(workspace_path: path, graph: graph))

      expect(graph_wide.graders.size).to be > root_only.graders.size
      expect(reader_fingerprint).not_to eq(
        GraderConclusionCache.fingerprint_for_plan(root_only, target_graph: graph)
      )
    end
  end

  describe "#apply_landing_validation_carry_forward!" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user, trust_clean_rebase_grade: true) }
    let(:epic) { Factories.epic(user: user, repository: repository) }
    let(:job) { Factories.job_record(user: user, repository: repository, epic: epic, state: "landing") }
    let(:train) do
      MergeTrain.create!(epic: epic, repository: repository, base_branch: "main",
                         integration_branch: "syrus/merge-train-guard", integration_sha: "train-head")
    end
    let(:workflow) { Workflow.create!(job: job, trigger_kind: "merge_train", artifacts: { "merge_train_id" => train.id }) }
    let(:rebase_step) { Step.create!(workflow: workflow, kind: "merge_train_rebase", position: 0) }
    let(:handler) { described_class.new(Run.create!(job: job, step: rebase_step, trigger_kind: "merge_train", state: "running")) }

    # The cache compares changed files only when it knows both sides, so an
    # unknown rebased diff would carry a grade it was never shown to cover.
    it "keeps the train's grade from carrying when the rebased diff could not be listed" do
      LandingValidationCache.record!(
        workflow: workflow, head_sha: "train-head", base_sha: "old-base", base_ref: "main", grader_fingerprint: "fp",
        changed_files_fingerprint: LandingValidationCache.changed_files_fingerprint([ "app/models/alpha.rb" ])
      )

      handler.apply_landing_validation_carry_forward!(
        train, head_sha: "rebased-head", tree_sha: "rebased-tree", base_sha: "new-base", old_base_sha: "old-base",
        grader_fingerprint: "fp", changed_files_fingerprint: nil
      )

      expect(workflow.reload.artifact(LandingValidationCache::ARTIFACT_KEY)).to include(
        "head_sha" => "train-head", "validation_source" => "graders"
      )
    end
  end

  # A train graded green on one main commit is rebased cleanly onto a newer
  # one. These examples drive the real step over real git repositories, with
  # only the workspace and GitHub authentication stubbed.
  #
  # Regression: the main the train rebased onto had landed the same change to
  # one of the train's files, so that file no longer differed from the base
  # and dropped out of the train's diff. The carry-forward compared the
  # fingerprint of that smaller diff with the one the train's grade recorded,
  # refused the train's own green grade as "changed-file selection changed",
  # and reported only the last candidate's reason -- the Job's PR validation
  # on its stack parent's branch, "base ref changed". Every main move then
  # regraded the train from scratch.
  describe "carrying the train's green grade across a clean rebase onto a moved base" do
    let(:git) { GitRunner.new }
    let(:tmp) { Pathname.new(Dir.mktmpdir("merge-train-rebase-carry")) }
    let(:origin) { tmp.join("origin.git") }
    let(:upstream) { tmp.join("upstream") }
    let(:workspace_path) { tmp.join("workspace") }
    let(:integration_branch) { "syrus/merge-train-carry" }
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user, trust_clean_rebase_grade: true) }
    let(:epic) { Factories.epic(user: user, repository: repository) }
    let(:job) { Factories.job_record(user: user, repository: repository, epic: epic, state: "landing", pr_number: 77, branch_name: "syrus/direct-child") }
    let(:train) do
      MergeTrain.create!(epic: epic, repository: repository, base_branch: "main",
                         integration_branch: integration_branch, integration_sha: @train_head)
    end
    let(:pr_workflow) { Workflow.create!(job: job, trigger_kind: "initial", state: "succeeded") }
    let(:train_workflow) do
      Workflow.create!(job: job, trigger_kind: "merge_train", artifacts: {
        "merge_train_id" => train.id, Steps::MergeTrainLand::BASE_SHA_ARTIFACT => @old_base
      })
    end
    let(:rebase_step) { Step.create!(workflow: train_workflow, kind: "merge_train_rebase", position: 0) }
    let(:handler) { described_class.new(Run.create!(job: job, step: rebase_step, trigger_kind: "merge_train", state: "running")) }

    after { FileUtils.rm_rf(tmp) }

    def sh(dir, *args) = git.run(*args, chdir: dir.to_s).strip

    def commit(dir, message, files)
      files.each do |path, content|
        FileUtils.mkdir_p(dir.join(path).dirname)
        File.write(dir.join(path), content)
      end
      sh(dir, "add", "-A")
      sh(dir, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", message)
      sh(dir, "rev-parse", "HEAD")
    end

    def shared_test(first_line:, last_line:)
      ([ first_line ] + Array.new(8) { |index| "line #{index}" } + [ last_line ]).join("\n") << "\n"
    end

    def changed_files(base, head) = sh(workspace_path, "diff", "--name-only", "#{base}...#{head}").split("\n")

    # How Steps::GraderFanout fingerprints a merge train's landing graders.
    def written_grader_fingerprint
      graph = TargetGraph::Compiler.compile(workspace_path)
      plan = LandingGraderPlan.effective(
        TargetGraph::GradePlan.for(workspace_path: workspace_path, graph: graph),
        trigger_kind: "merge_train", iteration: 1, repository: repository, job: job
      )
      GraderConclusionCache.fingerprint_for_plan(plan, target_graph: graph)
    end

    def record_validation(workflow, head_sha:, base_sha:, base_ref:, changed_files:, grader_fingerprint: written_grader_fingerprint)
      LandingValidationCache.record!(
        workflow: workflow, head_sha: head_sha, base_sha: base_sha, base_ref: base_ref,
        grader_fingerprint: grader_fingerprint,
        changed_files_fingerprint: LandingValidationCache.changed_files_fingerprint(changed_files)
      )
    end

    def step(kind) = train_workflow.steps.find_by!(kind: kind)

    def logged = handler.run.job_logs.pluck(:chunk).join("\n")

    # The recovery branch the land step's base-moved failure materializes; its
    # grade loop has its own loop_id, as StepDispatcher gives it.
    def append_recovery_steps!
      kinds = %w[merge_train_agent_rebase prepare grader_fanout grader_collect merge_train_land_after_rebase]
      kinds.each_with_index.inject(rebase_step) do |previous, (kind, index)|
        loop_attrs = %w[grader_fanout grader_collect].include?(kind) ? { loop_id: "recovery", iteration: 1 } : {}
        Step.create!(workflow: train_workflow, kind: kind, position: index + 1, **loop_attrs).tap { |created| previous.update!(next_step: created) }
      end
    end

    before do
      # The Job's PR was graded on its stack parent's branch before the train
      # graded its own integration on main.
      record_validation(pr_workflow, head_sha: "pr-head", base_sha: "parent-head", base_ref: "syrus/direct-parent",
                        changed_files: [ "app/models/beta.rb" ], grader_fingerprint: "pr-phase-fp")

      sh(tmp, "init", "-q", "--bare", "-b", "main", origin.to_s)
      sh(tmp, "clone", "-q", origin.to_s, upstream.to_s)
      sh(upstream, "checkout", "-q", "-b", "main")
      @old_base = commit(upstream, "base", {
        ".syrus.yml" => "grade:\n  steps:\n    - name: tests\n      run: bin/rspec\n",
        "app/models/alpha.rb" => "alpha v1\n",
        "app/models/beta.rb" => "beta v1\n",
        "app/frontend/lib/shared.test.ts" => shared_test(first_line: "unformatted", last_line: "end")
      })
      sh(upstream, "push", "-q", "origin", "main")
      sh(upstream, "checkout", "-q", "-b", integration_branch)
      @train_head = commit(upstream, "train", {
        "app/models/alpha.rb" => "alpha v2\n",
        "app/models/beta.rb" => "beta v2\n",
        "app/frontend/lib/shared.test.ts" => shared_test(first_line: "formatted", last_line: "end")
      })
      sh(upstream, "push", "-q", "origin", integration_branch)
      # Another landing makes the train's change to the shared test too, and
      # more besides.
      sh(upstream, "checkout", "-q", "main")
      @new_base = commit(upstream, "another train lands", {
        "app/frontend/lib/shared.test.ts" => shared_test(first_line: "formatted", last_line: "end # covered"),
        "docs/other.md" => "other\n"
      })
      sh(upstream, "push", "-q", "origin", "main")
      sh(tmp, "clone", "-q", origin.to_s, workspace_path.to_s)
      sh(workspace_path, "config", "user.name", "t")
      sh(workspace_path, "config", "user.email", "t@example.com")

      append_recovery_steps!
      allow(handler).to receive(:workspace).and_return(instance_double(WorkflowWorkspace, setup: nil, path: workspace_path))
      allow(GithubAuthenticatedGit).to receive(:run) { |**_, &block| block.call(origin.to_s) }
    end

    it "carries the grade when the rebase only dropped a file the new base already carries" do
      record_validation(train_workflow, head_sha: @train_head, base_sha: @old_base, base_ref: "main",
                        changed_files: changed_files(@old_base, @train_head))

      handler.call

      rebased_head = train.reload.integration_sha
      expect(changed_files(@old_base, @train_head)).to include("app/frontend/lib/shared.test.ts")
      expect(changed_files(@new_base, rebased_head)).to contain_exactly("app/models/alpha.rb", "app/models/beta.rb")
      expect(train_workflow.reload.artifact(LandingValidationCache::ARTIFACT_KEY)).to include(
        "head_sha" => rebased_head,
        "base_sha" => @new_base,
        "changed_files_fingerprint" => LandingValidationCache.changed_files_fingerprint(changed_files(@new_base, rebased_head)),
        "validation_source" => "clean_rebase"
      ), logged
      expect(step("grader_fanout")).to be_skipped
      expect(step("merge_train_land_after_rebase")).to be_queued
    end

    it "names every candidate's reason when no validation can carry" do
      # A grade recorded before a repair added beta's change: not this diff.
      record_validation(train_workflow, head_sha: "earlier-head", base_sha: @old_base, base_ref: "main",
                        changed_files: [ "app/models/alpha.rb" ])

      handler.call

      expect(train_workflow.reload.artifact(LandingValidationCache::ARTIFACT_KEY)).to include("head_sha" => "earlier-head")
      expect(step("grader_fanout")).to be_queued
      expect(logged).to include("workflow ##{train_workflow.id}: changed-file selection changed")
        .and include("workflow ##{pr_workflow.id}: base ref changed from syrus/direct-parent to main")
        .and include(%("rejected":"changed-file selection changed"))
    end
  end
end
