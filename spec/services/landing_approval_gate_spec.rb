require "rails_helper"

RSpec.describe LandingApprovalGate do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, auto_merge_enabled: true) }

  def approved_job(**attrs)
    Factories.job_record(user: user, repository: repository, state: "approved", pr_number: 7, **attrs)
  end

  it "is satisfied by a recorded operator approval" do
    job = approved_job
    job.update_columns(approved_at: Time.current, approved_via: "operator")

    expect(described_class.satisfied?(job.reload)).to be(true)
  end

  it "is satisfied by a recorded auto-rule approval" do
    job = approved_job
    job.update_columns(approved_at: Time.current, approved_via: "auto_rule")

    expect(described_class.satisfied?(job.reload)).to be(true)
  end

  # Regression: an approved Job whose approval record was missing still passed
  # this gate whenever it had no JobApproval rows, so the landing queue launched
  # a landing that AutoMergeGate then failed with "PR is not approved".
  it "is never satisfied by a Job that has no recorded approval" do
    [ { approved_at: nil, approved_via: nil }, { approved_at: Time.current, approved_via: nil }, { approved_at: nil, approved_via: "operator" } ].each do |columns|
      job = approved_job
      job.update_columns(columns)

      expect(described_class.satisfied?(job.reload)).to be(false), "expected #{columns.inspect} to be refused"
    end
  end
end
