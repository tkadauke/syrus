require "rails_helper"

RSpec.describe PollAllHotfixSyncsJob do
  include HotfixSyncConfig

  it "enqueues one repository poll for active repositories with hotfix sync enabled" do
    configured = Factories.repository
    unconfigured = Factories.repository
    archived = Factories.repository
    archived.archive!

    stub_hotfix_config(configured, archived)

    described_class.perform_now

    expect(PollHotfixSyncJob).to have_been_enqueued.with(configured.id).once
    [ unconfigured, archived ].each do |repo|
      expect(PollHotfixSyncJob).not_to have_been_enqueued.with(repo.id)
    end
  end

  it "does nothing when polling is globally paused" do
    allow(AppSetting).to receive(:polling_paused?).and_return(true)
    stub_hotfix_config(Factories.repository)

    expect {
      described_class.perform_now
    }.not_to have_enqueued_job(PollHotfixSyncJob)
  end
end
