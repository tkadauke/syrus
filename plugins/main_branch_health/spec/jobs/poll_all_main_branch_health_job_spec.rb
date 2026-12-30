require "rails_helper"

RSpec.describe PollAllMainBranchHealthJob do
  include ActiveJob::TestHelper

  it "enqueues PollMainBranchHealthJob for each active repository with health checks enabled" do
    r1 = Factories.repository(main_branch_health_enabled: true)
    r2 = Factories.repository(main_branch_health_enabled: true)
    archived = Factories.repository(main_branch_health_enabled: true)
    archived.archive!
    disabled = Factories.repository(main_branch_health_enabled: false)

    described_class.perform_now

    [ r1, r2 ].each { |repo| expect(PollMainBranchHealthJob).to have_been_enqueued.with(repo.id).once }
    [ archived, disabled ].each { |repo| expect(PollMainBranchHealthJob).not_to have_been_enqueued.with(repo.id) }
  end

  it "skips repositories whose GitHub App installation is rate-limited" do
    user = Factories.user
    repo = Factories.repository(user: user, main_branch_health_enabled: true)
    installation = Factories.installation(
      user: user,
      account_login: repo.owner,
      gh_rate_limit_remaining: 0,
      gh_rate_limit_reset_at: 30.minutes.from_now,
      gh_rate_limit_observed_at: Time.current
    )
    repo.update!(installation: installation)

    expect {
      described_class.perform_now
    }.not_to have_enqueued_job(PollMainBranchHealthJob).with(repo.id)
  end

  it "does nothing when polling is globally paused" do
    AppSetting.current.update!(polling_paused: true)
    Factories.repository(main_branch_health_enabled: true)

    expect {
      described_class.perform_now
    }.not_to have_enqueued_job(PollMainBranchHealthJob)
  end
end
