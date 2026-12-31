require "rails_helper"

RSpec.describe Workflows::AutoMerge do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", auto_merge_enabled: true) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository, state: "landing") }

  context "without coverage configured" do
    before do
      allow(RepoDefaultBranchSyrusYml).to receive(:for_job).and_return(
        RepoDefaultBranchSyrusYml::Result.new(config: nil, source: "none", note: nil)
      )
    end

    it "materializes the standard chain without coverage_analyze" do
      workflow = described_class.instantiate(job: job)

      expect(workflow.steps.order(:position).pluck(:kind)).to eq(
        %w[ mergeability_preflight prepare grader_fanout grader_collect push auto_merge ]
      )
    end
  end

  context "with coverage configured" do
    before do
      config = SyrusYml.new("coverage:\n  sources:\n    - artifact: coverage/lcov.info\n      format: lcov\n").parse
      allow(RepoDefaultBranchSyrusYml).to receive(:for_job).and_return(
        RepoDefaultBranchSyrusYml::Result.new(config: config, source: ".syrus.yml", note: nil)
      )
    end

    it "does not insert coverage_analyze because landing uses fast graders" do
      workflow = described_class.instantiate(job: job)

      expect(workflow.steps.order(:position).pluck(:kind)).to eq(
        %w[ mergeability_preflight prepare grader_fanout grader_collect push auto_merge ]
      )
    end
  end

  context "with generated files configured" do
    before do
      config = SyrusYml.new("generated:\n  - command: bin/regen\n    sources: [\"app/**\"]\n    generates: [\"docs/x.md\"]\n").parse
      allow(RepoDefaultBranchSyrusYml).to receive(:for_job).and_return(
        RepoDefaultBranchSyrusYml::Result.new(config: config, source: ".syrus.yml", note: nil)
      )
    end

    # A PR rebased onto a moved base can carry generated files that no longer
    # match it; regenerating before the grade costs seconds, a failed round
    # costs an hour.
    it "regenerates before the landing grade and before each base-move regrade" do
      workflow = described_class.instantiate(job: job)

      expect(workflow.steps.order(:position).pluck(:kind)).to eq(
        %w[ mergeability_preflight prepare generate grader_fanout grader_collect push auto_merge ]
      )

      merge_step = workflow.steps.find_by!(kind: "auto_merge")
      merge_step.update!(details: merge_step.details.merge("failure_code" => Steps::AutoMergeControl::BaseMovedRegrade::FAILURE_CODE))
      StepDispatcher.fail_from(merge_step)

      expect(workflow.reload.steps.order(:position).last(5).map(&:kind)).to eq(
        %w[ generate grader_fanout grader_collect push auto_merge ]
      )
    end
  end

  describe "re-grading after a base move" do
    before do
      allow(RepoDefaultBranchSyrusYml).to receive(:for_job).and_return(
        RepoDefaultBranchSyrusYml::Result.new(config: nil, source: "none", note: nil)
      )
    end

    def fail_with_regrade!(merge_step)
      merge_step.update!(details: merge_step.details.merge("failure_code" => Steps::AutoMergeControl::BaseMovedRegrade::FAILURE_CODE))
      StepDispatcher.fail_from(merge_step)
    end

    # A solo landing must grade the tree it merges: when auto_merge's clean
    # rebase onto a moved base cannot carry the grade, the merge step's Try
    # branch grades the rebased head before a fresh auto_merge.
    it "inserts the landing grade loop, push and a fresh auto_merge, a bounded number of times" do
      workflow = described_class.instantiate(job: job)
      merge_step = workflow.steps.find_by!(kind: "auto_merge")
      expect(described_class::BASE_MOVE_REGRADE_ATTEMPTS).to be_positive

      described_class::BASE_MOVE_REGRADE_ATTEMPTS.times do
        expect(Steps::AutoMerge.new(Run.new(job: job, step: merge_step, trigger_kind: "auto_merge")).landing_regrade_branch_available?).to be(true)
        fail_with_regrade!(merge_step)
        inserted = workflow.reload.steps.order(:position).last(4)
        expect(inserted.map(&:kind)).to eq(%w[ grader_fanout grader_collect push auto_merge ])
        expect(merge_step.reload.next_step).to eq(inserted.first)
        merge_step = inserted.last
      end

      # The innermost merge step is plain: no branch is left, so the step
      # defers instead of re-grading again.
      expect(merge_step.details["try_id"]).to be_nil
      expect(Steps::AutoMerge.new(Run.new(job: job, step: merge_step, trigger_kind: "auto_merge")).landing_regrade_branch_available?).to be(false)
      expect(workflow.steps.where(kind: "auto_merge").count).to eq(described_class::BASE_MOVE_REGRADE_ATTEMPTS + 1)
    end
  end

  describe ".after_success" do
    it "tries to land the queue and checks for a continuous-deploy trigger" do
      workflow = described_class.instantiate(job: job)

      stub_repository_content(repository, files: { SyrusYml::CONFIG_FILE => "deploy:\n  run: bin/deploy\n  mode: continuous\n" })

      expect { described_class.after_success(workflow) }
        .to have_enqueued_job(LandingQueueProcessorJob)
        .and have_enqueued_job(MaybeDeployJob).with(repository.id)
    end
  end

  describe ".after_fail" do
    it "passes the structured code recorded on an unstartable landing, not its reason text" do
      workflow = described_class.instantiate(job: job)
      workflow.update!(
        failure_reason: "an unrelated sentence",
        artifacts: { described_class::LANDING_FAILURE_CODE_ARTIFACT => LandingFailureCode::NO_CAPABLE_WORKER }
      )

      described_class.after_fail(workflow)

      expect(job.reload).to have_attributes(
        landing_failure_code: LandingFailureCode::NO_CAPABLE_WORKER, landing_failure_reason: workflow.failure_reason
      )
    end
  end

  describe ".after_cancel" do
    it "reverts a landing job to :implemented via LandingFailureHandler" do
      workflow = described_class.instantiate(job: job)
      workflow.update!(state: "cancelled")

      described_class.after_cancel(workflow)

      expect(job.reload).to have_attributes(
        state: "implemented", landing_failure_code: LandingFailureCode::ATTRIBUTABLE_FAILURE, landing_failure_reason: be_present
      )
    end

    it "is a no-op when the job is not landing" do
      job.update_columns(state: "approved")
      workflow = described_class.instantiate(job: job)
      workflow.update!(state: "cancelled")

      expect { described_class.after_cancel(workflow) }.not_to change { job.reload.attributes.slice("state", "landing_failure_code", "landing_failure_reason") }
    end
  end

  # Regression (formal/SyrusModel/AssociationOrder.lean): `workflow.runs`
  # has a default ascending order, so `.order(created_at: :desc).first`
  # returned the oldest failed run. The landing failure handler then
  # classified the landing by a stale failure's reason.
  it "reports the newest failed run's failure as the landing failure" do
    workflow = described_class.instantiate(job: job)
    step = workflow.steps.find_by!(kind: "auto_merge")
    old = step.runs.create!(job: job, trigger_kind: "auto_merge", state: "failed", created_at: 2.hours.ago, finished_at: 2.hours.ago)
    old.create_run_diagnostic!(error_class: "Octokit::ServiceUnavailable", error_message: "503 Service Unavailable")
    new = step.runs.create!(job: job, trigger_kind: "auto_merge", state: "failed", created_at: 1.minute.ago, finished_at: 1.minute.ago)
    new.create_run_diagnostic!(error_class: "Steps::Base::StepFailed", error_message: "required graders failed: rspec")

    expect(described_class.latest_failed_run(workflow)).to eq(new)
    expect(described_class.failure_reason_for(workflow)).to include("required graders failed")
  end
end
