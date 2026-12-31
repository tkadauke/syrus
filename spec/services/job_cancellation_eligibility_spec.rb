require "rails_helper"

RSpec.describe JobCancellationEligibility do
  it "does not allow cancelling closed jobs and explains why" do
    job = Factories.job_record(state: "closed")
    result = described_class.call(job: job)

    expect(result).not_to be_eligible
    expect(result.message).to eq("#{job.slug} is already closed. Reopen it first if more work is required.")
  end

  it "allows every other Job state" do
    (Job.aasm.states.map { |s| s.name.to_s } - ["closed"]).each do |state|
      result = described_class.call(job: Factories.job_record(state: state))
      expect(result).to be_eligible, "expected #{state} to be eligible"
      expect(result.message).to be_nil
    end
  end
end
