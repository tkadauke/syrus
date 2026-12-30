require "rails_helper"

RSpec.describe OperatorBriefing::Generator do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }

  before do
    PluginRecord.find_or_create_by!(name: "operator_briefing").update!(enabled: true, disableable: true)
  end

  it "skips a scheduled briefing when there is no repository activity" do
    result = described_class.generate!(user: user, repository: repository, mode: :scheduled)

    expect(result).to be_skipped
    expect(result.reason).to eq("no_activity")
    expect(OperatorBriefing::Briefing.count).to eq(0)
  end

  it "creates an on-demand briefing regardless of activity" do
    result = described_class.generate!(user: user, repository: repository, mode: :on_demand)

    expect(result).to be_created
    expect(result.job.kind).to eq("briefing_generate")
    expect(result.job).to be_investigation
    expect(result.briefing).to have_attributes(owner_user: user, repository: repository, job: result.job)
    expect(result.job.workflows.sole).to have_attributes(trigger_kind: "briefing_generate", agent_provider: user.agent_provider)
  end

  it "claims the user's settings while generating on demand" do
    settings = OperatorBriefing::BriefingSettings.for_user(user)
    allow(OperatorBriefing::BriefingSettings).to receive(:for_user).and_call_original
    allow(OperatorBriefing::BriefingSettings).to receive(:for_user).with(user).and_return(settings)
    # A settings edit committed after the initial read must win when the
    # generator claims the row and chooses the provider for this briefing.
    provider = (%w[claude codex] - [ user.agent_provider ]).first
    OperatorBriefing::BriefingSettings.find(settings.id).update!(agent_provider: provider)

    result = described_class.generate!(user: user, repository: repository, mode: :on_demand)

    expect(result.job.agent_provider).to eq(provider)
    expect(result.job.workflows.sole.agent_provider).to eq(provider)
  end

  it "starts another generation workflow on the current live briefing for on-demand regeneration" do
    first = described_class.generate!(user: user, repository: repository, mode: :on_demand)
    workflow = first.job.workflows.sole
    workflow.work_unit.mark_terminal!("succeeded")
    workflow.succeed!

    second = described_class.generate!(user: user, repository: repository, mode: :on_demand)

    expect(second.job).to eq(first.job)
    expect(second.briefing).to eq(first.briefing)
    expect(first.job.reload).not_to be_closed
    expect(first.job.workflows.where(trigger_kind: "briefing_generate").count).to eq(2)
  end

  it "does not relaunch when a scheduled generation wins a race with an on-demand request" do
    request_started_at = Time.zone.parse("2026-10-05 09:15:00 UTC")
    on_demand_request = described_class.new(
      user: user,
      repository: repository,
      mode: :on_demand,
      now: request_started_at
    )

    travel_to(request_started_at + 1.second) do
      Factories.job_record(
        user: user,
        owner_user: user,
        repository: repository,
        kind: "direct",
        issue_number: nil,
        issue_title: "Fresh activity",
        priority: "low"
      )
      scheduled = described_class.generate!(
        user: user,
        repository: repository,
        mode: :scheduled,
        now: request_started_at
      )

      result = on_demand_request.generate!

      expect(scheduled).to be_created
      expect(result).to be_skipped
      expect(result.reason).to eq("generation_already_started")
      expect(result.briefing).to be_nil
      expect(Workflow.where(trigger_kind: "briefing_generate").sole.job).to eq(OperatorBriefing::Briefing.sole.job)
    end
  end

  it "does not relaunch when an on-demand generation wins a race with a scheduled request" do
    now = Time.zone.parse("2026-10-05 09:15:00 UTC")

    travel_to(now - 1.second) do
      Factories.job_record(
        user: user,
        owner_user: user,
        repository: repository,
        kind: "direct",
        issue_number: nil,
        issue_title: "Fresh activity",
        priority: "low"
      )
    end

    travel_to(now) do
      on_demand = described_class.generate!(user: user, repository: repository, mode: :on_demand, now: now)
      scheduled = described_class.generate!(user: user, repository: repository, mode: :scheduled, now: now)

      expect(on_demand).to be_created
      expect(scheduled).to be_skipped
      expect(scheduled.reason).to eq("no_activity")
      expect(Workflow.where(trigger_kind: "briefing_generate").sole.job).to eq(OperatorBriefing::Briefing.sole.job)
    end
  end

  it "creates a scheduled briefing when activity happened since the last closed briefing" do
    closed_job = Factories.job_record(user: user, repository: repository, kind: "briefing_generate", issue_number: nil, priority: "low")
    closed_job.close_with_reason!("briefing_superseded") if closed_job.may_close?
    OperatorBriefing::Briefing.create!(
      job: closed_job,
      repository: repository,
      owner_user: user,
      window_start: 2.days.ago,
      window_end: 1.day.ago
    )
    Factories.job_record(user: user, repository: repository, kind: "direct", issue_number: nil, issue_title: "Changed", priority: "low")

    result = described_class.generate!(user: user, repository: repository, mode: :scheduled)

    expect(result).to be_created
  end

  it "skips scheduled generation when the current live briefing already covers the latest activity" do
    now = Time.zone.parse("2026-09-27 12:00:00 UTC")

    travel_to(now - 3.days) do
      Factories.job_record(user: user, repository: repository, kind: "direct", issue_number: nil, issue_title: "Already covered", priority: "low")
    end
    live_job = Factories.job_record(user: user, repository: repository, kind: "briefing_generate", issue_number: nil, priority: "low")
    OperatorBriefing::Briefing.create!(
      job: live_job,
      repository: repository,
      owner_user: user,
      window_start: now - 4.days,
      window_end: now - 2.days
    )

    result = travel_to(now) { described_class.generate!(user: user, repository: repository, mode: :scheduled, now: now) }

    expect(result).to be_skipped
    expect(result.reason).to eq("no_activity")
    expect(live_job.reload).not_to be_closed
    expect(OperatorBriefing::Briefing.count).to eq(1)
  end

  it "supersedes the current live briefing when scheduled activity is newer than its window" do
    now = Time.zone.parse("2026-09-27 12:00:00 UTC")
    previous_window_end = now - 2.days
    live_job = Factories.job_record(user: user, repository: repository, kind: "briefing_generate", issue_number: nil, priority: "low")
    OperatorBriefing::Briefing.create!(
      job: live_job,
      repository: repository,
      owner_user: user,
      window_start: now - 4.days,
      window_end: previous_window_end
    )
    travel_to(now - 1.day) do
      Factories.job_record(user: user, repository: repository, kind: "direct", issue_number: nil, issue_title: "Fresh activity", priority: "low")
    end

    result = travel_to(now) { described_class.generate!(user: user, repository: repository, mode: :scheduled, now: now) }

    expect(result).to be_created
    expect(result.job).not_to eq(live_job)
    expect(live_job.reload).to be_closed
    expect(live_job.closure_reason).to eq("briefing_superseded")
    expect(result.briefing.window_start).to eq(previous_window_end)
  end
end
