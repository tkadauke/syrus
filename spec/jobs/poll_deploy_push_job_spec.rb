require "rails_helper"

RSpec.describe PollDeployPushJob do
  include ActiveJob::TestHelper

  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user, default_branch: "main") }
  let(:github_client) { instance_double(GithubClient) }
  let(:cache) { ActiveSupport::Cache::MemoryStore.new }

  def stub_syrus_yml(content)
    stub_repository_content(repository, files: { SyrusYml::CONFIG_FILE => content })
  end

  before do
    allow(Rails).to receive(:cache).and_return(cache)
    allow(GithubClient).to receive(:for).and_return(github_client)
    allow(github_client).to receive(:branch_head_sha).and_return("sha1")
  end

  it "triggers deploy admission when the head moves, once per new head" do
    stub_syrus_yml("deploy:\n  run: bin/deploy\n  mode: continuous\n  trigger: [push]\n")

    expect { described_class.perform_now(repository.id) }.to have_enqueued_job(MaybeDeployJob).with(repository.id)
    expect { described_class.perform_now(repository.id) }.not_to have_enqueued_job(MaybeDeployJob)

    allow(github_client).to receive(:branch_head_sha).and_return("sha2")
    expect { described_class.perform_now(repository.id) }.to have_enqueued_job(MaybeDeployJob)
  end

  it "does nothing when push is not an enabled trigger" do
    stub_syrus_yml("deploy:\n  run: bin/deploy\n  mode: continuous\n")

    expect { described_class.perform_now(repository.id) }.not_to have_enqueued_job(MaybeDeployJob)
    expect(github_client).not_to have_received(:branch_head_sha)
  end
end

RSpec.describe PollAllDeployPushesJob do
  include ActiveJob::TestHelper

  it "fans out one poll per active repository" do
    active = Factories.repository
    archived = Factories.repository
    archived.archive!

    described_class.perform_now

    enqueued = enqueued_jobs.select { |job| job["job_class"] == "PollDeployPushJob" }.map { |job| job["arguments"] }
    expect(enqueued).to include([ active.id ])
    expect(enqueued).not_to include([ archived.id ])
  end
end
