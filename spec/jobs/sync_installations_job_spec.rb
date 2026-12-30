require "rails_helper"

RSpec.describe SyncInstallationsJob do
  it "delegates to the installation syncer when the GitHub App is registered" do
    AppSetting.current.update!(github_app_id: 42)
    allow(GithubAppClient).to receive(:installations).and_return([])

    described_class.perform_now

    expect(AppSetting.current.reload.github_app_installation_sync_succeeded_at).to be_present
  end

  it "no-ops when the GitHub App is not registered" do
    expect(GithubAppInstallationSyncer).not_to receive(:new)
    described_class.perform_now
  end
end
