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
      allow(handler).to receive(:streaming_git).and_return(git)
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
end
