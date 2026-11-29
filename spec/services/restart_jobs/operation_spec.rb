require "rails_helper"

RSpec.describe RestartJobs::Operation do
  let(:user) { User.create!(email_address: "restart-operation@example.com", password: "supersecret") }
  let(:repository) { Repository.create!(user:, owner: "example", name: "restart-operation") }
  let(:job) { Factories.job_record(user:, repository:, state: "failed", issue_number: 41) }

  it "creates a replacement and moves dependent links from the superseded Job" do
    dependent = Factories.job_record(user:, repository:, state: "queued", issue_number: 42)
    link = JobDependency.create!(job: dependent, depends_on_job: job, source: "manual")

    replacement = described_class.new(job:, user:).call

    expect(job.reload).to have_attributes(state: "closed", closure_reason: "superseded")
    expect(replacement).to have_attributes(user:, repository:, issue_number: job.issue_number)
    expect(link.reload.depends_on_job).to eq(replacement)
  end
end
