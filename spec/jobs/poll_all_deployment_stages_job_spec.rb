require "rails_helper"

RSpec.describe PollAllDeploymentStagesJob do
  before { RepoDeploymentStagesReader.clear_cache! }
  after { RepoDeploymentStagesReader.clear_cache! }

  it "enqueues one repository poll for active repositories with deployment stages configured" do
    configured = Factories.repository
    unconfigured = Factories.repository
    archived = Factories.repository
    archived.archive!

    [ configured, archived ].each do |repo|
      stub_repository_content(repo, files: { ".syrus.yml" => "deployment_stages:\n  - name: staging\n    tag: staging\n" })
    end
    stub_repository_content(unconfigured, files: {})

    described_class.perform_now

    expect(PollRepositoryDeploymentStagesJob).to have_been_enqueued.with(configured.id).once
    [ unconfigured, archived ].each do |repo|
      expect(PollRepositoryDeploymentStagesJob).not_to have_been_enqueued.with(repo.id)
    end
  end

  it "does nothing when polling is globally paused" do
    allow(AppSetting).to receive(:polling_paused?).and_return(true)
    Factories.repository

    expect {
      described_class.perform_now
    }.not_to have_enqueued_job(PollRepositoryDeploymentStagesJob)
  end
end
