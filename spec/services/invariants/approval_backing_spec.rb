require "rails_helper"

RSpec.describe Invariants::ApprovalBacking do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  def job(state:, **columns)
    Factories.job_record(user: user, repository: repository, state: state, pr_number: 7).tap do |record|
      record.update_columns(columns) if columns.any?
    end
  end

  # Regression: an approved Job lost the operator's approval record while
  # staying approved, and the landing queue launched a landing that failed
  # "PR is not approved". Nothing in the monitor said the Job could not land.
  it "reports an approved or landing Job with no recorded approval" do
    approved = job(state: "approved", approved_at: nil, approved_via: nil)
    landing = job(state: "landing", approved_at: Time.current, approved_via: nil)

    violations = described_class.call

    expect(violations.map(&:subject_id)).to contain_exactly(approved.id, landing.id)
    violation = violations.find { |v| v.subject_id == approved.id }
    expect(violation.fingerprint).to eq("approval_backing:Job:#{approved.id}")
    expect(violation.severity).to eq("critical")
    expect(violation.details["missing"]).to eq(%w[approved_at approved_via])
    expect(violation.message).to include(approved.slug, "no recorded approval")
    expect(violations.find { |v| v.subject_id == landing.id }.details["missing"]).to eq(%w[approved_via])
  end

  it "accepts approved and landing Jobs that carry a recorded approval" do
    job(state: "approved", approved_at: Time.current, approved_via: "operator")
    job(state: "landing", approved_at: Time.current, approved_via: "github_review")

    expect(described_class.call).to be_empty
  end

  it "ignores Jobs that are not approved or landing" do
    job(state: "implemented", approved_at: nil, approved_via: nil)
    job(state: "failed", approved_at: Time.current, approved_via: "operator")

    expect(described_class.call).to be_empty
  end

  it "only looks at the Jobs in scope" do
    outside = job(state: "approved", approved_at: nil, approved_via: nil)
    inside = job(state: "approved", approved_at: nil, approved_via: nil)

    violations = described_class.call(scope: Invariants::Scope.for_jobs([ inside.id ]))

    expect(violations.map(&:subject_id)).to eq([ inside.id ])
    expect(violations.map(&:subject_id)).not_to include(outside.id)
  end
end
