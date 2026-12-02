require "rails_helper"

RSpec.describe AbandonedJobCleanupJob do
  let(:user) { Factories.user(github_token: "ghp_test_token") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  def open_job(**attrs)
    Factories.job_record(user:, repository:, state: "implemented", pr_number: 17, branch_name: "syrus/issue-42", **attrs)
  end

  describe "enqueueing from a Job close" do
    it "is enqueued when a Job with a Syrus PR is cancelled" do
      job = open_job

      expect { job.cancel_active_runs_and_close!("cancelled") }.to have_enqueued_job(described_class).with(job.id)
    end

    it "is enqueued when a Job is closed as declined" do
      job = open_job

      expect { job.close_with_reason!("obsolete") }.to have_enqueued_job(described_class).with(job.id)
    end

    it "is not enqueued for delivered or external closures, or a Job with nothing on GitHub" do
      expect { open_job.close_with_reason!("pr_merged") }.not_to have_enqueued_job(described_class)
      expect { open_job(issue_number: 43).close_with_reason!("pr_closed") }.not_to have_enqueued_job(described_class)
      expect { open_job(issue_number: 44, pr_number: nil, branch_name: nil).close_with_reason!("cancelled") }
        .not_to have_enqueued_job(described_class)
    end
  end

  it "runs the cleanup for the Job" do
    job = open_job
    allow(AbandonedJobCleanup).to receive(:call)

    described_class.perform_now(job.id)
    described_class.perform_now(-1)

    expect(AbandonedJobCleanup).to have_received(:call).once.with(job: job)
  end
end
