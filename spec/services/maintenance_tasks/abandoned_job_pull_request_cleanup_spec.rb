require "rails_helper"
require "ostruct"

RSpec.describe MaintenanceTasks::Definitions::AbandonedJobPullRequestCleanup do
  let(:definition) { described_class.new }
  let(:user) { Factories.user(github_token: "ghp_test_token") }
  let(:repository) { Factories.repository(user:, owner: "acme", name: "widgets") }
  let(:task) { OpenStruct.new(checkpoint: {}, current_step_key: nil, current_step_title: nil) }

  def closed_job(reason, **attrs)
    Factories.job_record(user:, repository:, state: "closed", closure_reason: reason,
                         pr_number: 17, branch_name: "syrus/issue-42", **attrs)
  end

  it "is registered" do
    expect(MaintenanceTasks::Registry.fetch("abandoned_job_pull_request_cleanup")).to be_a(described_class)
  end

  it "cleans up abandoned closed Jobs (legacy names included) and converges once outcomes are recorded" do
    cancelled = closed_job("cancelled")
    legacy = closed_job("operator_cancelled", issue_number: 43, pr_number: 18)
    gave_up = closed_job("too_many_failures", issue_number: 44, pr_number: nil, branch_name: "syrus/issue-44")
    closed_job("pr_merged", issue_number: 45)
    closed_job("pr_closed", issue_number: 46)
    closed_job("cancelled", issue_number: 47, pr_number: nil, branch_name: "syrus/issue-47", branch_deleted_at: 1.day.ago)
    closed_job("cancelled", issue_number: 48, pr_repository_id: Factories.repository(user:, owner: "up", name: "widgets").id)
    cleaned = []
    allow(AbandonedJobCleanup).to receive(:call) do |job:|
      cleaned << job
      outcome = { "pull_request" => { "status" => job == legacy ? "failed" : "closed" }, "branch" => { "status" => "deleted" } }
      StateTransition.create!(subject: job, from_state: "closed", to_state: "closed", source: "system",
                              event_name: AbandonedJobCleanup::OUTCOME_KEY, metadata: { AbandonedJobCleanup::OUTCOME_KEY => outcome })
      outcome
    end

    expect(definition.estimate_total_units).to eq(3)

    result = definition.perform_batch(task)

    expect(cleaned).to contain_exactly(cancelled, legacy, gave_up)
    expect(result).to have_attributes(done: true, processed: 3, failed: 1, non_blocking_failures: true)
    expect(result.message).to include("closed 2 PR(s)", "deleted 3 branch(es)")
    expect(definition.estimate_total_units).to eq(0)
  end
end
