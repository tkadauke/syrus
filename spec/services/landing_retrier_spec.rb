require "rails_helper"

RSpec.describe LandingRetrier do
  describe ".rebuild_job_bundle! (bundle scope, formerly JobBundleRetrier)" do
    let(:user) { Factories.user(github_token: "ghp_test") }
    let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

    def bundle_job(issue_number:, state:)
      Factories.job_record(
        user: user, repository: repository, epic: nil,
        issue_number: issue_number, state: state,
        pr_number: 500 + issue_number, branch_name: "syrus/issue-#{issue_number}"
      )
    end

    # Regression for a production incident: once MergeTrainFailureHandler has
    # already self-healed a member whose commits genuinely landed before the
    # train crashed (closing it pr_merged instead of reverting it, see
    # MergeTrainFailureHandler#complete_landing!), a subsequent rebuild must
    # not reset that Job back to :implemented/:approved -- it is done, and
    # its branch is likely already deleted.
    it "does not reset a Job that MergeTrainFailureHandler already closed as landed" do
      healed = bundle_job(issue_number: 1, state: "closed")
      healed.update!(closure_reason: "pr_merged", landed_sha: "trainsha789")
      genuinely_failed = bundle_job(issue_number: 2, state: "failed")
      train = MergeTrain.create!(repository: repository, base_branch: "master", priority: "medium",
                                  integration_branch: "syrus/job-bundle-x", state: "failed", finished_at: Time.current)
      MergeTrainMember.create!(merge_train: train, job: healed, position: 0, state: "merged")
      MergeTrainMember.create!(merge_train: train, job: genuinely_failed, position: 1, state: "failed")
      allow(JobBundleDispatcher).to receive(:try_dispatch!).and_return(nil)

      result = described_class.rebuild_job_bundle!(repository, source_train: train)

      expect(result.recovered_jobs).to eq([ genuinely_failed ])
      expect(genuinely_failed.reload.state).to eq("approved")
      expect(healed.reload).to be_closed
      expect(healed.closure_reason).to eq("pr_merged")
      expect(healed.landed_sha).to eq("trainsha789")
    end

    # Regression: recovery from a failed train deferred any member still in
    # :landing without checking whether a replacement train had already
    # claimed it. That pulled a live train's member out of :landing, and the
    # land step then rejected the whole assembly as "members not in
    # :landing" -- eight production trains died this way in one night.
    it "leaves a member that a replacement train already owns in landing" do
      claimed = bundle_job(issue_number: 3, state: "landing")
      released = bundle_job(issue_number: 4, state: "landing")
      failed_train = MergeTrain.create!(repository: repository, base_branch: "master", priority: "medium",
                                        integration_branch: "syrus/job-bundle-old", state: "failed", finished_at: Time.current)
      MergeTrainMember.create!(merge_train: failed_train, job: claimed, position: 0)
      MergeTrainMember.create!(merge_train: failed_train, job: released, position: 1)

      replacement = MergeTrain.create!(repository: repository, base_branch: "master", priority: "medium",
                                       integration_branch: "syrus/job-bundle-new", state: "grading")
      MergeTrainMember.create!(merge_train: replacement, job: claimed, position: 0)

      allow(JobBundleDispatcher).to receive(:try_dispatch!).and_return(nil)

      described_class.rebuild_job_bundle!(repository, source_train: failed_train)

      expect(claimed.reload.state).to eq("landing")
      expect(released.reload.state).to eq("approved")
    end
  end

  describe ".for_epic (epic scope, formerly EpicLandingRetrier)" do
    let(:user) { Factories.user(github_token: "ghp_test") }
    let(:repository) { Factories.repository(user: user, auto_merge_enabled: true) }
    let(:epic) { Factories.epic(user: user, repository: repository, state: "in_progress") }

    it "re-approves implemented children and kicks the queue" do
      a = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 1,
                              state: "implemented", pr_number: 501, branch_name: "syrus/issue-1")
      result = nil
      # Hold the Job's own after-commit enqueue until after this assertion,
      # so it cannot mask a missing queue wakeup from the retrier.
      Job.transaction(requires_new: true) do
        expect {
          result = described_class.for_epic(epic, by_user: user)
        }.to have_enqueued_job(LandingQueueProcessorJob).at_least(:once)
      end

      expect(a.reload.state).to eq("approved")
      expect(a.approved_via).to eq("operator")
      expect(result.map(&:id)).to eq([ a.id ])
    end
  end
end
