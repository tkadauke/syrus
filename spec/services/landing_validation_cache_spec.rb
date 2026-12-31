require "rails_helper"

RSpec.describe LandingValidationCache do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  def make_job
    Factories.job_record(user: user, repository: repository, state: "approved", pr_number: 42)
  end

  def make_workflow(job, artifacts: {})
    Workflow.create!(job: job, trigger_kind: "initial", artifacts: artifacts)
  end

  def changed_files_fingerprint(files = [ "app/models/job.rb" ])
    described_class.changed_files_fingerprint(files)
  end

  describe ".record!" do
    it "writes required_graders_passed, SHAs, base_ref, and checked_at to the workflow artifact" do
      job = make_job
      workflow = make_workflow(job)

      freeze_time do
        described_class.record!(
          workflow: workflow,
          head_sha: "abc123",
          tree_sha: "tree123",
          base_sha: "def456",
          base_tree_sha: "base-tree123",
          base_ref: "main",
          grader_fingerprint: "grade-fp",
          changed_files_fingerprint: changed_files_fingerprint
        )

        artifact = workflow.reload.artifact("landing_validation")
        expect(artifact).to include(
          "required_graders_passed" => true,
          "head_sha" => "abc123",
          "tree_sha" => "tree123",
          "base_sha" => "def456",
          "base_tree_sha" => "base-tree123",
          "base_ref" => "main",
          "grader_fingerprint" => "grade-fp",
          "changed_files_fingerprint" => changed_files_fingerprint,
          "validation_source" => "graders",
          "checked_at" => Time.current.iso8601
        )
      end
    end

    it "omits nil SHA / ref values from the recorded artifact" do
      job = make_job
      workflow = make_workflow(job)

      described_class.record!(workflow: workflow, head_sha: nil, base_sha: nil, base_ref: nil)

      artifact = workflow.reload.artifact("landing_validation")
      expect(artifact.keys).not_to include("head_sha", "base_sha", "base_ref")
    end
  end

  describe ".valid_for?" do
    it "returns false when PR head SHA is blank" do
      job = make_job
      pr = double("pr", head: double(sha: ""), base: double(sha: "base", ref: "main"))

      expect(described_class.valid_for?(job: job, pr: pr)).to be false
    end

    it "returns false when no matching workflow exists for the head SHA" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => { "required_graders_passed" => true, "head_sha" => "old_sha" } })
      pr = double("pr", head: double(sha: "new_sha"), base: double(sha: "base", ref: "main"))

      expect(described_class.valid_for?(job: job, pr: pr)).to be false
    end

    it "returns true when a workflow has a green validation for the current head SHA" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => { "required_graders_passed" => true, "head_sha" => "current_sha", "base_sha" => "base", "base_ref" => "main" } })
      pr = double("pr", head: double(sha: "current_sha"), base: double(sha: "base", ref: "main"))

      expect(described_class.valid_for?(job: job, pr: pr)).to be true
    end

    it "keeps exact-head reuse for legacy artifacts without base identity" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => { "required_graders_passed" => true, "head_sha" => "current_sha" } })
      pr = double("pr", head: double(sha: "current_sha"), base: double(sha: "base", ref: "main"))

      decision = described_class.decision_for_pr(job: job, pr: pr)

      expect(decision).to be_reusable
      expect(decision.match_type).to eq("exact_head")
      expect(decision.reason).to eq("legacy exact-head validation match")
    end

    it "returns false when the PR base changed" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => { "required_graders_passed" => true, "head_sha" => "current_sha", "base_sha" => "old_base", "base_ref" => "main" } })
      pr = double("pr", head: double(sha: "current_sha"), base: double(sha: "new_base", ref: "main"))

      expect(described_class.valid_for?(job: job, pr: pr)).to be false
    end

    it "ignores workflows where required_graders_passed is not true" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => { "required_graders_passed" => false, "head_sha" => "current_sha" } })
      pr = double("pr", head: double(sha: "current_sha"), base: double(sha: "base", ref: "main"))

      expect(described_class.valid_for?(job: job, pr: pr)).to be false
    end
  end

  describe ".reusable_for?" do
    # Regression (formal/SyrusModel/ValidationReuse.lean): a validation is
    # reusable only when every correctness-relevant identity is known to
    # match. An unknown current base was not compared at all, so a cached
    # validation against base X was reused for a base that could be anything.
    {
      "base SHA" => { base_sha: nil, reason: "current base SHA is unknown" },
      "base ref" => { base_ref: nil, reason: "current base ref is unknown" }
    }.each do |identity, change|
      it "rejects reuse when the current #{identity} is unknown" do
        job = make_job
        make_workflow(job, artifacts: { "landing_validation" => {
          "required_graders_passed" => true, "head_sha" => "abc", "tree_sha" => "tree-a",
          "base_sha" => "base", "base_ref" => "main", "grader_fingerprint" => "fp"
        } })
        current = { base_sha: "base", base_ref: "main" }.merge(change.except(:reason))

        exact = described_class.reusable_for?(job: job, head_sha: "abc", grader_fingerprint: "fp", **current)
        same_tree = described_class.reusable_for?(job: job, head_sha: "other", tree_sha: "tree-a", grader_fingerprint: "fp", **current)

        expect(exact).not_to be_reusable
        expect(exact.reason).to eq(change[:reason])
        expect(same_tree).not_to be_reusable
      end
    end

    it "returns an exact_head hit when head, base, and grader fingerprint match" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "abc",
        "tree_sha" => "tree-a",
        "base_sha" => "base",
        "base_ref" => "main",
        "grader_fingerprint" => "fp"
      } })

      decision = described_class.reusable_for?(job: job, head_sha: "abc", tree_sha: "tree-a", base_sha: "base", base_ref: "main", grader_fingerprint: "fp")

      expect(decision).to be_reusable
      expect(decision.match_type).to eq("exact_head")
    end

    it "returns a same_tree hit when a different head has the same validated tree" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "old-head",
        "tree_sha" => "same-tree",
        "base_sha" => "base",
        "base_ref" => "main",
        "grader_fingerprint" => "fp"
      } })

      decision = described_class.reusable_for?(job: job, head_sha: "new-head", tree_sha: "same-tree", base_sha: "base", base_ref: "main", grader_fingerprint: "fp")

      expect(decision).to be_reusable
      expect(decision.match_type).to eq("same_tree")
    end

    it "rejects reuse when the required grader configuration changed" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "abc",
        "tree_sha" => "tree",
        "base_sha" => "base",
        "base_ref" => "main",
        "grader_fingerprint" => "old-fp"
      } })

      decision = described_class.reusable_for?(job: job, head_sha: "abc", tree_sha: "tree", base_sha: "base", base_ref: "main", grader_fingerprint: "new-fp")

      expect(decision).not_to be_reusable
      expect(decision.reason).to eq("required grader configuration changed")
    end

    it "rejects reuse when the cached validation lacks the current grader fingerprint identity" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "abc",
        "tree_sha" => "tree",
        "base_sha" => "base",
        "base_ref" => "main"
      } })

      decision = described_class.reusable_for?(job: job, head_sha: "abc", tree_sha: "tree", base_sha: "base", base_ref: "main", grader_fingerprint: "fp")

      expect(decision).not_to be_reusable
      expect(decision.reason).to eq("cached validation is missing required grader configuration")
    end

    it "rejects reuse when the base SHA changed" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "abc",
        "tree_sha" => "tree",
        "base_sha" => "old-base",
        "base_ref" => "main",
        "grader_fingerprint" => "fp"
      } })

      decision = described_class.reusable_for?(job: job, head_sha: "abc", tree_sha: "tree", base_sha: "new-base", base_ref: "main", grader_fingerprint: "fp")

      expect(decision).not_to be_reusable
      expect(decision.reason).to include("base SHA changed")
    end

    it "accepts reuse when the base SHA changed but the base tree matches" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "speculative-head",
        "tree_sha" => "tree",
        "base_sha" => "predicted-base",
        "base_tree_sha" => "same-base-tree",
        "base_ref" => "main",
        "grader_fingerprint" => "fp"
      } })

      decision = described_class.reusable_for?(
        job: job,
        head_sha: "speculative-head",
        tree_sha: "tree",
        base_sha: "actual-base",
        base_tree_sha: "same-base-tree",
        base_ref: "main",
        grader_fingerprint: "fp"
      )

      expect(decision).to be_reusable
      expect(decision.reason).to eq("head/base/grader configuration match")
    end

    it "labels clean rebase carry-forward hits explicitly" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "rebased-head",
        "tree_sha" => "tree",
        "base_sha" => "base",
        "base_ref" => "main",
        "grader_fingerprint" => "fp",
        "validation_source" => "clean_rebase"
      } })

      decision = described_class.reusable_for?(job: job, head_sha: "rebased-head", tree_sha: "tree", base_sha: "base", base_ref: "main", grader_fingerprint: "fp")

      expect(decision).to be_reusable
      expect(decision.match_type).to eq("clean_rebase_carry_forward")
    end

    it "rejects stale validations" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "abc",
        "tree_sha" => "tree",
        "base_sha" => "base",
        "base_ref" => "main",
        "grader_fingerprint" => "fp",
        "checked_at" => 8.days.ago.iso8601
      } })

      decision = described_class.reusable_for?(job: job, head_sha: "abc", tree_sha: "tree", base_sha: "base", base_ref: "main", grader_fingerprint: "fp")

      expect(decision).not_to be_reusable
      expect(decision.reason).to include("older than")
    end
  end

  describe ".valid_head_for?" do
    it "returns false for blank head SHA" do
      job = make_job
      expect(described_class.valid_head_for?(job: job, head_sha: "")).to be false
      expect(described_class.valid_head_for?(job: job, head_sha: nil)).to be false
    end

    it "returns true when a workflow artifact matches the given head SHA" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => { "required_graders_passed" => true, "head_sha" => "abc" } })

      expect(described_class.valid_head_for?(job: job, head_sha: "abc")).to be true
    end

    it "returns true when the matching exact-head artifact has grader fingerprints" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "abc",
        "base_sha" => "base",
        "base_ref" => "main",
        "grader_fingerprint" => "fp",
        "changed_files_fingerprint" => changed_files_fingerprint
      } })

      expect(described_class.valid_head_for?(job: job, head_sha: "abc")).to be true
    end

    it "returns false when no workflow matches the head SHA" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => { "required_graders_passed" => true, "head_sha" => "abc" } })

      expect(described_class.valid_head_for?(job: job, head_sha: "xyz")).to be false
    end

    it "returns false when the exact-head artifact is stale" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "abc",
        "grader_fingerprint" => "fp",
        "checked_at" => 8.days.ago.iso8601
      } })

      expect(described_class.valid_head_for?(job: job, head_sha: "abc")).to be false
    end
  end

  describe ".green_validation_present?" do
    it "returns false when no workflows have a landing_validation artifact" do
      job = make_job
      make_workflow(job)

      expect(described_class.green_validation_present?(job)).to be false
    end

    it "returns true when any workflow has required_graders_passed: true (regardless of SHA)" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => { "required_graders_passed" => true, "head_sha" => "old" } })

      expect(described_class.green_validation_present?(job)).to be true
    end

    it "returns false when all artifacts have required_graders_passed: false" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => { "required_graders_passed" => false, "head_sha" => "old" } })

      expect(described_class.green_validation_present?(job)).to be false
    end

    it "returns true when at least one workflow is green even if others are not" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => { "required_graders_passed" => false } })
      make_workflow(job, artifacts: { "landing_validation" => { "required_graders_passed" => true, "head_sha" => "sha2" } })

      expect(described_class.green_validation_present?(job)).to be true
    end
  end

  describe "epicless job-bundle vs Epic-train cache isolation" do
    it "never lets a job-bundle member's cached validation satisfy an unrelated Epic-train member sharing the same repo/base, even with a colliding head SHA" do
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      bundle_job = Factories.job_record(user: user, repository: repository, state: "approved", pr_number: 101)
      epic_job = Factories.job_record(user: user, repository: repository, state: "approved", pr_number: 102, epic: epic)

      bundle_train = MergeTrain.create!(repository: repository, base_branch: "main", priority: "medium")
      MergeTrainMember.create!(merge_train: bundle_train, job: bundle_job, position: 0)

      epic_train = MergeTrain.create!(repository: repository, base_branch: "main", epic: epic)
      MergeTrainMember.create!(merge_train: epic_train, job: epic_job, position: 0)

      bundle_workflow = Workflow.create!(job: bundle_job, trigger_kind: "merge_train", artifacts: { "merge_train_id" => bundle_train.id })
      described_class.record!(
        workflow: bundle_workflow,
        head_sha: "shared-head",
        base_sha: "base-sha",
        base_ref: "main",
        grader_fingerprint: "fp"
      )

      # LandingValidationCache only ever scans a Job's own workflows
      # (`job.workflows`), and each train/bundle records its result onto its
      # own tip Job's own Workflow. So the job-bundle's green validation must
      # never satisfy the unrelated Epic-train member, even though repo,
      # base_ref, base_sha, and grader fingerprint all collide.
      cross_decision = described_class.reusable_for?(
        job: epic_job, head_sha: "shared-head", base_sha: "base-sha", base_ref: "main", grader_fingerprint: "fp"
      )
      expect(cross_decision.reusable?).to be false

      own_decision = described_class.reusable_for?(
        job: bundle_job, head_sha: "shared-head", base_sha: "base-sha", base_ref: "main", grader_fingerprint: "fp"
      )
      expect(own_decision.reusable?).to be true
      expect(own_decision.workflow).to eq(bundle_workflow)
    end
  end

  describe "throughput metric artifact compatibility" do
    it "records supported skip match types for debug payload consumers" do
      job = make_job
      workflow = make_workflow(job)
      decision = described_class::Decision.new(
        true,
        "tree/base/grader configuration match",
        "same_tree",
        { "head_sha" => "old" },
        make_workflow(job)
      )

      LandingThroughputMetrics.record_validation_decision!(
        workflow: workflow,
        decision: decision,
        context: "merge_train",
        head_sha: "new",
        base_sha: "base"
      )

      expect(workflow.reload.artifact(LandingThroughputMetrics::ARTIFACT_KEY).dig("validation_decisions").last).to include(
        "context" => "merge_train",
        "outcome" => "skipped",
        "match_type" => "same_tree",
        "reason" => "tree/base/grader configuration match",
        "head_sha" => "new",
        "base_sha" => "base"
      )
    end
  end

  describe ".carry_forward_source_for" do
    it "accepts a successful required-grader validation with the current grader fingerprint" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "old-head",
        "base_sha" => "old-base",
        "base_ref" => "main",
        "grader_fingerprint" => "fp",
        "changed_files_fingerprint" => changed_files_fingerprint,
        "validation_source" => "graders"
      } })

      decision = described_class.carry_forward_source_for(
        job: job,
        base_ref: "main",
        base_sha: "old-base",
        grader_fingerprint: "fp",
        changed_files_fingerprint: changed_files_fingerprint
      )

      expect(decision).to be_reusable
      expect(decision.match_type).to eq("clean_rebase_carry_forward_source")
    end

    it "rejects carry-forward from another carried validation" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "old-head",
        "base_sha" => "old-base",
        "base_ref" => "main",
        "grader_fingerprint" => "fp",
        "changed_files_fingerprint" => changed_files_fingerprint,
        "validation_source" => "clean_rebase"
      } })

      decision = described_class.carry_forward_source_for(
        job: job,
        base_ref: "main",
        base_sha: "old-base",
        grader_fingerprint: "fp",
        changed_files_fingerprint: changed_files_fingerprint
      )

      expect(decision).not_to be_reusable
      expect(decision.reason).to eq("validation came from clean_rebase, not from running the graders")
    end

    it "rejects carry-forward when .syrus.yml changes the landing grader fingerprint" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "old-head",
        "base_sha" => "old-base",
        "base_ref" => "main",
        "grader_fingerprint" => "old-fp",
        "changed_files_fingerprint" => changed_files_fingerprint
      } })

      decision = described_class.carry_forward_source_for(
        job: job,
        base_ref: "main",
        base_sha: "old-base",
        grader_fingerprint: "new-fp",
        changed_files_fingerprint: changed_files_fingerprint
      )

      expect(decision).not_to be_reusable
      expect(decision.reason).to eq("required grader configuration changed")
    end

    it "rejects carry-forward when the changed-file selection changed" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "old-head",
        "base_sha" => "old-base",
        "base_ref" => "main",
        "grader_fingerprint" => "fp",
        "changed_files_fingerprint" => changed_files_fingerprint([ "app/old.rb" ])
      } })

      decision = described_class.carry_forward_source_for(
        job: job,
        base_ref: "main",
        base_sha: "old-base",
        grader_fingerprint: "fp",
        changed_files_fingerprint: changed_files_fingerprint([ "app/new.rb" ])
      )

      expect(decision).not_to be_reusable
      expect(decision.reason).to eq("changed-file selection changed")
    end

    it "rejects carry-forward when the base ref changed" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "old-head",
        "base_sha" => "old-base",
        "base_ref" => "release",
        "grader_fingerprint" => "fp",
        "changed_files_fingerprint" => changed_files_fingerprint
      } })

      decision = described_class.carry_forward_source_for(
        job: job,
        base_ref: "main",
        base_sha: "old-base",
        grader_fingerprint: "fp",
        changed_files_fingerprint: changed_files_fingerprint
      )

      expect(decision).not_to be_reusable
      expect(decision.reason).to eq("base ref changed from release to main")
    end

    # Regression: only the base ref *name* was compared, so a validation graded
    # on one main commit carried onto a rebase over a later main commit -- a
    # merged tree no grader had seen.
    it "rejects carry-forward when the base SHA changed under the same ref" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "old-head",
        "base_sha" => "old-base",
        "base_ref" => "main",
        "grader_fingerprint" => "fp",
        "changed_files_fingerprint" => changed_files_fingerprint,
        "validation_source" => "graders"
      } })

      decision = described_class.carry_forward_source_for(
        job: job,
        base_ref: "main",
        base_sha: "new-base",
        grader_fingerprint: "fp",
        changed_files_fingerprint: changed_files_fingerprint
      )

      expect(decision).not_to be_reusable
      expect(decision.reason).to eq("base moved from old-bas to new-bas under main; the rebased tree has not been graded")
    end

    it "accepts a moved base only when the base tree is unchanged" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true,
        "head_sha" => "old-head",
        "base_sha" => "old-base",
        "base_tree_sha" => "base-tree",
        "base_ref" => "main",
        "grader_fingerprint" => "fp",
        "validation_source" => "graders"
      } })

      decision = described_class.carry_forward_source_for(
        job: job, base_ref: "main", base_sha: "new-base", base_tree_sha: "base-tree",
        grader_fingerprint: "fp", changed_files_fingerprint: nil
      )

      expect(decision).to be_reusable
    end

    it "rejects carry-forward when the current base SHA is unknown" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true, "head_sha" => "old-head", "base_sha" => "old-base",
        "base_ref" => "main", "grader_fingerprint" => "fp", "validation_source" => "graders"
      } })

      decision = described_class.carry_forward_source_for(
        job: job, base_ref: "main", base_sha: nil, grader_fingerprint: "fp", changed_files_fingerprint: nil
      )

      expect(decision).not_to be_reusable
      expect(decision.reason).to eq("current base SHA could not be determined")
    end

    it "hands a caller that accounts for the base's changes the source graded on the old base" do
      job = make_job
      make_workflow(job, artifacts: { "landing_validation" => {
        "required_graders_passed" => true, "head_sha" => "old-head", "base_sha" => "old-base",
        "base_ref" => "main", "grader_fingerprint" => "fp", "validation_source" => "graders"
      } })

      decision = described_class.carry_forward_source_for(
        job: job, base_ref: "main", base_sha: "new-base", grader_fingerprint: "fp",
        changed_files_fingerprint: nil, allow_base_move: true
      )

      expect(decision).to be_reusable
      expect(decision.artifact["base_sha"]).to eq("old-base")
    end

    # The production shape of a clean merge-train rebase onto a moved base: the
    # Job's PR was graded on its stack parent's branch, and the train graded
    # its own integration on main. The base the train rebased onto had landed
    # the same change to one of the train's files, so that file no longer
    # differs from it and the train's diff lost it.
    context "when a clean rebase drops a file the new base already carries" do
      let(:graded_files) { [ "app/models/alpha.rb", "app/models/beta.rb", "app/frontend/lib/shared.test.ts" ] }
      let(:rebased_files) { [ "app/models/alpha.rb", "app/models/beta.rb" ] }
      let(:job) { make_job }
      let!(:pr_validation) do
        make_workflow(job, artifacts: { "landing_validation" => {
          "required_graders_passed" => true, "head_sha" => "pr-head", "base_sha" => "parent-head",
          "base_ref" => "syrus/direct-parent", "grader_fingerprint" => "pr-phase-fp",
          "changed_files_fingerprint" => changed_files_fingerprint([ "app/models/beta.rb" ]), "validation_source" => "graders"
        } })
      end
      let!(:train_validation) do
        make_workflow(job, artifacts: { "landing_validation" => {
          "required_graders_passed" => true, "head_sha" => "train-head", "base_sha" => "old-base",
          "base_ref" => "main", "grader_fingerprint" => "fp",
          "changed_files_fingerprint" => changed_files_fingerprint(graded_files), "validation_source" => "graders"
        } })
      end

      def carry(after:, before: graded_files, current: after, rebased_from: "train-head")
        described_class.carry_forward_source_for(
          job: job, base_ref: "main", base_sha: "new-base", grader_fingerprint: "fp",
          changed_files_fingerprint: changed_files_fingerprint(current), allow_base_move: true,
          rebased_selection: described_class::RebasedSelection.new(rebased_from: rebased_from, before: before, after: after)
        )
      end

      # Regression: the train's own grade was refused as "changed-file
      # selection changed", and the decline reported the PR validation's
      # "base ref changed" instead, so the train regraded from scratch.
      it "carries the train's own grade, whose selection covers the smaller diff" do
        decision = carry(after: rebased_files)

        expect(decision).to be_reusable, "declined: #{decision.reason}"
        expect(decision.workflow).to eq(train_validation)
        expect(decision.reason).to include("the rebase only dropped 1 file(s) the new base already carries (app/frontend/lib/shared.test.ts)")
      end

      it "still declines when the rebase added a file the grade never selected graders for" do
        decision = carry(after: rebased_files + [ "db/schema.rb" ])

        expect(decision).not_to be_reusable
        expect(decision.rejections).to contain_exactly(
          { "workflow_id" => train_validation.id, "reason" => "changed-file selection changed: the rebase added 1 file(s) to the train's diff (db/schema.rb)" },
          { "workflow_id" => pr_validation.id, "reason" => "base ref changed from syrus/direct-parent to main" }
        )
      end

      it "still declines a grade recorded for a different diff than the train's before the rebase" do
        decision = carry(before: [ "app/models/alpha.rb", "app/models/beta.rb", "app/models/gamma.rb" ], after: rebased_files)

        expect(decision).not_to be_reusable
        expect(decision.rejections).to include({ "workflow_id" => train_validation.id, "reason" => "changed-file selection changed" })
      end

      # The same file sets say nothing about content: an agent's conflict
      # resolution can rewrite a head without touching a new file.
      it "still declines a grade of another head than the one the rebase replayed" do
        decision = carry(after: rebased_files, rebased_from: "agent-resolved-head")

        expect(decision).not_to be_reusable
        expect(decision.rejections).to include({ "workflow_id" => train_validation.id, "reason" => "changed-file selection changed" })
      end

      it "ignores a rebased selection that does not describe the current diff" do
        decision = carry(after: rebased_files, current: rebased_files + [ "db/schema.rb" ])

        expect(decision).not_to be_reusable
        expect(decision.rejections).to include({ "workflow_id" => train_validation.id, "reason" => "changed-file selection changed" })
      end

      it "names every candidate's reason when none can seed the carry" do
        decision = described_class.carry_forward_source_for(
          job: job, base_ref: "main", base_sha: "new-base", grader_fingerprint: "fp",
          changed_files_fingerprint: changed_files_fingerprint(rebased_files), allow_base_move: true
        )

        expect(decision).not_to be_reusable
        expect(decision.rejections).to contain_exactly(
          { "workflow_id" => train_validation.id, "reason" => "changed-file selection changed" },
          { "workflow_id" => pr_validation.id, "reason" => "base ref changed from syrus/direct-parent to main" }
        )
        # The reason is the line an operator reads: it must name both.
        expect(decision.reason).to include("workflow ##{train_validation.id}: changed-file selection changed")
          .and include("workflow ##{pr_validation.id}: base ref changed from syrus/direct-parent to main")
      end
    end
  end
  describe ".carry_forward_candidates" do
    # A declined carry-forward reports only a reason, and "required grader
    # configuration changed" cannot distinguish a real config change from the
    # two fingerprints being built differently. These descriptors are what
    # makes the next decline readable without a fresh investigation.
    it "describes each recorded validation it would compare against" do
      user = Factories.user
      repository = Factories.repository(user: user)
      job = Factories.job_record(user: user, repository: repository)
      workflow = Workflow.create!(job: job, trigger_kind: "merge_train")
      described_class.record!(
        workflow: workflow,
        head_sha: "headsha1",
        base_sha: "basesha1",
        base_ref: "main",
        grader_fingerprint: "abcdef0123456789",
        changed_files_fingerprint: "ffff1111"
      )

      candidates = described_class.carry_forward_candidates(job.reload)

      expect(candidates.size).to eq(1)
      expect(candidates.first).to include(
        "workflow_id" => workflow.id,
        "grader_fingerprint" => "abcdef012345",
        "changed_files_fingerprint" => "ffff1111",
        "base_ref" => "main"
      )
    end

    it "is empty when the job has no recorded validation" do
      user = Factories.user
      repository = Factories.repository(user: user)
      job = Factories.job_record(user: user, repository: repository)

      expect(described_class.carry_forward_candidates(job)).to eq([])
    end
  end
end
