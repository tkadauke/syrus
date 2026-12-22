require "rails_helper"
require Rails.root.join("db/migrate/20261222090000_backfill_landing_failure_codes_from_reason")

RSpec.describe BackfillLandingFailureCodesFromReason do
  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user) }

  def train(reason, code: nil)
    MergeTrain.create!(repository: repository, base_branch: "main", priority: "medium", state: "failed",
                       failure_reason: reason, failure_code: code, finished_at: Time.current)
  end

  it "stamps legacy rows that have a reason but no code" do
    rebuild = train("merge_train: base moved from a to b; rebuild required")
    transient = train("Octokit::BadGateway: 502 Bad Gateway")
    blocked = train("landing start blocked: dependency failed")
    other = train("merge_train failed")

    described_class.new.up

    expect(rebuild.reload.failure_code).to eq(LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED)
    expect(transient.reload.failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
    expect(blocked.reload.failure_code).to eq(LandingFailureCode::LANDING_START_BLOCKED)
    expect(other.reload.failure_code).to be_nil
  end

  it "leaves stored codes alone and is idempotent" do
    stored = train("Octokit::BadGateway: 502", code: LandingFailureCode::ATTRIBUTABLE_FAILURE)

    2.times { described_class.new.up }

    expect(stored.reload.failure_code).to eq(LandingFailureCode::ATTRIBUTABLE_FAILURE)
  end

  it "stamps Jobs' landing_failure_code" do
    job = Factories.job_record(user: user, repository: repository, issue_number: 5, state: "implemented")
    job.update_columns(landing_failure_reason: "No space left on device", landing_failure_code: nil)

    described_class.new.up

    expect(job.reload.landing_failure_code).to eq(LandingFailureCode::INFRASTRUCTURE_BLOCKER)
  end
end
