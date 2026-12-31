require "rails_helper"
require "ostruct"

RSpec.describe ReapStaleBranchesJob do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  include GithubBranchCleanup

  before do
    stub_branch_cleanup(sha: "remote-sha")
    allow(DiffReviewVersions::FinalSnapshot).to receive(:materialize)
      .and_return(OpenStruct.new(materialized?: true, reason: "existing_final_snapshot"))
  end

  def closed_job(branch_name:, finished_at:, branch_deleted_at: nil, recorded_sha: "remote-sha")
    job = Factories.job_record(
      user: user,
      repository: repository,
      branch_name: branch_name,
      state: "closed"
    )
    job.update_columns(finished_at: finished_at, branch_deleted_at: branch_deleted_at)
    job.runs.create!(trigger_kind: "initial", agent_provider: job.agent_provider, head_sha: recorded_sha) if recorded_sha
    job
  end

  describe "#perform" do
    it "deletes branches of closed jobs past the grace period and stamps branch_deleted_at" do
      job = closed_job(branch_name: "syrus/issue-1", finished_at: 24.hours.ago)

      described_class.perform_now

      expect(DiffReviewVersions::FinalSnapshot).to have_received(:materialize).with(job: job, user: job.user)
      expect(a_request(:delete, branch_url("syrus/issue-1"))).to have_been_made
      expect(job.reload.branch_deleted_at).to be_present
    end

    it "skips deletion when a final review snapshot cannot be materialized" do
      job = closed_job(branch_name: "syrus/issue-snapshot-missing", finished_at: 24.hours.ago)
      allow(DiffReviewVersions::FinalSnapshot).to receive(:materialize)
        .and_return(OpenStruct.new(materialized?: false, reason: "no_trustworthy_diff"))

      described_class.perform_now

      expect(a_request(:delete, branch_refs)).not_to have_been_made
      expect(job.reload.branch_deleted_at).to be_nil
    end

    it "skips jobs closed less than 23 hours ago" do
      closed_job(branch_name: "syrus/issue-2", finished_at: 22.hours.ago)

      described_class.perform_now

      expect(a_request(:delete, branch_refs)).not_to have_been_made
    end

    it "keeps old jobs eligible after the former retention window" do
      job = closed_job(branch_name: "syrus/old-issue", finished_at: 31.days.ago)

      described_class.perform_now

      expect(a_request(:delete, branch_url(job.branch_name))).to have_been_made
      expect(job.reload.branch_deleted_at).to be_present
    end

    it "skips jobs where branch_deleted_at is already set" do
      closed_job(branch_name: "syrus/issue-3", finished_at: 24.hours.ago, branch_deleted_at: 1.hour.ago)

      described_class.perform_now

      expect(a_request(:delete, branch_refs)).not_to have_been_made
    end

    it "skips jobs with no branch_name" do
      closed_job(branch_name: nil, finished_at: 24.hours.ago)

      described_class.perform_now

      expect(a_request(:delete, branch_refs)).not_to have_been_made
    end

    it "processes multiple eligible jobs in a single run" do
      a = closed_job(branch_name: "syrus/issue-4", finished_at: 25.hours.ago)
      b = closed_job(branch_name: "syrus/issue-5", finished_at: 30.hours.ago)

      described_class.perform_now

      expect(a_request(:delete, branch_url("syrus/issue-4"))).to have_been_made
      expect(a_request(:delete, branch_url("syrus/issue-5"))).to have_been_made
      expect(a.reload.branch_deleted_at).to be_present
      expect(b.reload.branch_deleted_at).to be_present
    end

    it "processes only the oldest bounded batch of eligible jobs" do
      stub_const("#{described_class}::MAX_BRANCHES_PER_RUN", 2)
      oldest = closed_job(branch_name: "syrus/oldest", finished_at: 4.days.ago)
      middle = closed_job(branch_name: "syrus/middle", finished_at: 3.days.ago)
      newest = closed_job(branch_name: "syrus/newest", finished_at: 2.days.ago)

      described_class.perform_now

      expect(a_request(:delete, branch_url(oldest.branch_name))).to have_been_made
      expect(a_request(:delete, branch_url(middle.branch_name))).to have_been_made
      expect(a_request(:delete, branch_url(newest.branch_name))).not_to have_been_made
      expect(newest.reload.branch_deleted_at).to be_nil
    end

    it "advances past a bounded batch whose final snapshots are unavailable" do
      stub_const("#{described_class}::MAX_BRANCHES_PER_RUN", 2)
      blocked = 3.times.map do |index|
        closed_job(branch_name: "syrus/snapshot-unavailable-#{index}", finished_at: (5.days - index.hours).ago)
      end
      eligible = closed_job(branch_name: "syrus/eligible", finished_at: 2.days.ago)
      allow(DiffReviewVersions::FinalSnapshot).to receive(:materialize) do |job:, **|
        OpenStruct.new(materialized?: !blocked.include?(job), reason: "no_trustworthy_diff")
      end

      described_class.perform_now
      described_class.perform_now

      expect(a_request(:delete, branch_url(eligible.branch_name))).to have_been_made
      expect(eligible.reload.branch_deleted_at).to be_present
      expect(blocked.first.reload.branch_cleanup_attempted_at).to be_present
      expect(DiffReviewVersions::FinalSnapshot).to have_received(:materialize).with(job: blocked.first, user: blocked.first.user).once
    end

    it "continues processing remaining jobs when one deletion fails" do
      a = closed_job(branch_name: "syrus/issue-6", finished_at: 24.hours.ago)
      b = closed_job(branch_name: "syrus/issue-7", finished_at: 24.hours.ago)

      stub_request(:delete, branch_url(a.branch_name)).to_raise(Faraday::ConnectionFailed)

      expect { described_class.perform_now }.not_to raise_error

      [ a, b ].each do |job|
        expect(a_request(:delete, branch_url(job.branch_name))).to have_been_made
      end
      expect(a.reload.branch_deleted_at).to be_nil
      expect(b.reload.branch_deleted_at).to be_present
    end

    it "leaves branch_deleted_at unset when branch cleanup is suppressed" do
      job = closed_job(branch_name: "syrus/issue-8", finished_at: 24.hours.ago)
      stub_request(:delete, branch_url(job.branch_name)).to_return(status: 422)

      described_class.perform_now

      expect(job.reload.branch_deleted_at).to be_nil
    end

    it "protects a Job branch that was moved or recreated at a different SHA" do
      job = closed_job(branch_name: "syrus/recreated", finished_at: 2.days.ago, recorded_sha: "owned-sha")
      stub_request(:get, branch_url(job.branch_name)).to_return_json(body: { object: { sha: "replacement-sha" } })

      described_class.perform_now

      expect(a_request(:delete, branch_refs)).not_to have_been_made
      expect(job.reload.branch_deleted_at).to be_nil
    end

    it "protects an existing Job branch when no recorded head SHA is available" do
      job = closed_job(branch_name: "syrus/unproven", finished_at: 2.days.ago, recorded_sha: nil)

      described_class.perform_now

      expect(a_request(:delete, branch_refs)).not_to have_been_made
      expect(job.reload.branch_deleted_at).to be_nil
    end

    it "reconciles an already-missing Job branch without recorded SHA evidence" do
      job = closed_job(branch_name: "syrus/already-missing", finished_at: 2.days.ago, recorded_sha: nil)
      stub_request(:get, branch_url(job.branch_name)).to_return(status: 404)

      described_class.perform_now

      expect(a_request(:delete, branch_refs)).not_to have_been_made
      expect(job.reload.branch_deleted_at).to be_present
    end

    it "reports candidates in dry-run mode without materializing or deleting" do
      job = closed_job(branch_name: "syrus/issue-dry-run", finished_at: 2.days.ago)

      described_class.perform_now(dry_run: true)

      expect(DiffReviewVersions::FinalSnapshot).not_to have_received(:materialize)
      expect(a_request(:delete, branch_refs)).not_to have_been_made
      expect(job.reload.branch_cleanup_attempted_at).to be_nil
      expect(job.branch_deleted_at).to be_nil
    end

    it "does not delete branches of runaway-protected jobs (state=failed, not closed)" do
      job = Factories.job_record(
        user: user,
        repository: repository,
        branch_name: "syrus/issue-9",
        state: "failed"
      )
      job.update_columns(
        runaway_protection: "too_many_workflows",
        runaway_protection_at: Time.current,
        finished_at: nil
      )

      described_class.perform_now

      expect(a_request(:delete, branch_refs)).not_to have_been_made
      expect(job.reload.branch_deleted_at).to be_nil
    end
  end
end
