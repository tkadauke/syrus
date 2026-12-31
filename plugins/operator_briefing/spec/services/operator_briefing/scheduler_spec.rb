require "rails_helper"

RSpec.describe OperatorBriefing::Scheduler do
  # 15 minutes after the default cadence ("0 9 * * 1") fires on a Monday, so
  # `now` sits inside the one-hour due window. The cadence is interpreted in
  # BriefingSettings::CADENCE_TIMEZONE, not the process's zone -- see the
  # zone-independence example below.
  let(:now) { Time.zone.parse("2026-10-05 09:15:00 UTC") }
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  before do
    travel_to(now - 1.day) { Factories.job_record(user: user, repository: repository) }
    PluginRecord.find_or_create_by!(name: "operator_briefing").update!(enabled: true, disableable: true)
  end

  it "creates no work for a user with no opt-in records" do
    described_class.run!(now: now)

    expect(OperatorBriefing::Briefing.where(owner_user: user)).to be_empty
    expect(OperatorBriefing::BriefingSettings.where(user: user)).to be_empty
    expect(OperatorBriefing::BriefingSubscription.where(user: user)).to be_empty
  end

  it "creates scheduled work for explicitly enabled subscriptions" do
    OperatorBriefing::BriefingSubscription.create!(user: user, repository: repository, enabled: true)

    described_class.run!(now: now)

    briefing = OperatorBriefing::Briefing.find_by!(owner_user: user, repository: repository)
    expect(briefing.window_end).to eq(now)
    expect(briefing.job.workflows.sole.trigger_kind).to eq("briefing_generate")
    expect(OperatorBriefing::BriefingSettings.find_by!(user: user).last_scheduled_at).to eq(now)
  end

  it "rechecks whether the user is due after claiming their settings" do
    OperatorBriefing::BriefingSubscription.create!(user: user, repository: repository, enabled: true)
    settings = OperatorBriefing::BriefingSettings.for_user(user)
    allow(OperatorBriefing::BriefingSettings).to receive(:for_user).and_call_original
    allow(OperatorBriefing::BriefingSettings).to receive(:for_user).with(user).and_return(settings)
    # Another scheduler records the tick after this one read the settings.
    OperatorBriefing::BriefingSettings.find(settings.id).record_scheduled!(at: now)
    expect(settings).to be_due(now: now)

    described_class.run!(now: now)

    expect(OperatorBriefing::Briefing.where(owner_user: user)).to be_empty
  end

  it "stays due when every repository generation fails" do
    OperatorBriefing::BriefingSubscription.create!(user: user, repository: repository, enabled: true)
    allow(OperatorBriefing::Generator).to receive(:generate!).and_raise("transient failure")

    described_class.run!(now: now)

    settings = OperatorBriefing::BriefingSettings.find_by!(user: user)
    expect(settings.last_scheduled_at).to be_nil
    expect(settings).to be_due(now: now)
  end

  # Regression: the scheduler rescues each repository's failure inside the
  # settings lock's transaction, and Generator's own transaction joins it. A
  # generation that failed after superseding the live briefing (closing its
  # Job) but before starting the replacement still committed the close, so the
  # user was left with no live briefing.
  it "keeps the live briefing when its replacement fails to start" do
    OperatorBriefing::BriefingSubscription.create!(user: user, repository: repository, enabled: true)
    live_job = Factories.job_record(user: user, repository: repository, kind: "briefing_generate", issue_number: nil, priority: "low")
    OperatorBriefing::Briefing.create!(job: live_job, repository: repository, owner_user: user,
                                       window_start: now - 4.days, window_end: now - 2.days)
    travel_to(now - 1.day) do
      Factories.job_record(user: user, repository: repository, kind: "direct", issue_number: nil, issue_title: "Fresh activity", priority: "low")
    end
    allow(WorkUnits::Launcher).to receive(:create_and_start!).and_raise("launcher unavailable")

    travel_to(now) { described_class.run!(now: now) }

    expect(live_job.reload).not_to be_closed
    expect(OperatorBriefing::Briefing.count).to eq(1)
    expect(OperatorBriefing::BriefingSettings.find_by!(user: user)).to be_due(now: now)
  end

  it "disables enabled subscriptions for repositories the user can no longer access" do
    owner = Factories.user
    revoked_repository = Factories.repository(user: owner)
    membership = revoked_repository.repository_memberships.create!(user: user, role: "read")
    subscription = OperatorBriefing::BriefingSubscription.create!(
      user: user,
      repository: revoked_repository,
      enabled: true
    )
    travel_to(now - 1.day) { Factories.job_record(user: user, repository: revoked_repository) }
    membership.destroy!

    described_class.run!(now: now)

    expect(OperatorBriefing::Briefing.where(owner_user: user)).to be_empty
    expect(subscription.reload).not_to be_enabled
  end

  # Regression: the cadence used to be parsed without a timezone, and Fugit
  # resolves an unqualified expression against the process's local zone. The
  # same stored cadence therefore named 09:00 Eastern where TZ was set and
  # 09:00 UTC in CI, so scheduled briefings fired an hour-window apart
  # depending only on container configuration.
  it "resolves the cadence independently of the process timezone" do
    OperatorBriefing::BriefingSubscription.create!(user: user, repository: repository, enabled: true)
    settings = OperatorBriefing::BriefingSettings.for_user(user)

    due = %w[UTC America/New_York Australia/Sydney].map do |zone|
      with_process_timezone(zone) { settings.due?(now: now) }
    end

    expect(due).to all(be true)
  end

  def with_process_timezone(zone)
    previous = ENV["TZ"]
    ENV["TZ"] = zone
    yield
  ensure
    ENV["TZ"] = previous
  end

  it "does not treat a settings payload read as scheduled opt-in" do
    OperatorBriefing::Payload.new(user: user).as_json

    described_class.run!(now: now)

    expect(OperatorBriefing::Briefing.where(owner_user: user)).to be_empty
    expect(OperatorBriefing::BriefingSettings.find_by(user: user)).to be_present
    expect(OperatorBriefing::BriefingSubscription.find_by!(user: user, repository: repository)).not_to be_enabled
  end
end
