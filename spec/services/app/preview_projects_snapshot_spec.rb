require "rails_helper"

RSpec.describe App::PreviewProjectsSnapshot do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, default_branch: "main") }
  let(:job) { Factories.job_record(repository: repository, user: user, branch_name: "feature", state: "implemented") }
  let(:choice) { App::PreviewProjects::Choice.new(id: "web", label: "Web", path: "web", owner_config_path: "web/.syrus.yml") }
  let(:resolved) { App::PreviewProjects::Result.new(choices: [ choice ], unavailable_reason: nil) }

  around do |example|
    original = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    example.run
  ensure
    Rails.cache = original
  end

  # Regression: Job detail resolved preview projects inline, reading the
  # repository through RepositoryContent on every poll; a slow provider made
  # the review view take 30 seconds.
  it "does not read repository content on a cold lookup and refreshes in the background" do
    expect(App::PreviewProjects).not_to receive(:for_job)

    result = nil
    expect { result = described_class.for_job(job) }
      .to have_enqueued_job(RefreshPreviewProjectsSnapshotJob).with(job.id)

    expect(result.choices).to be_empty
    expect(result.unavailable_reason).to eq("refresh_pending")
  end

  it "serves the refreshed choices without resolving them again" do
    allow(App::PreviewProjects).to receive(:for_job).with(job).and_return(resolved).once
    described_class.refresh!(job)

    result = nil
    expect { result = described_class.for_job(job) }.not_to have_enqueued_job(RefreshPreviewProjectsSnapshotJob)

    expect(result.choices).to eq([ choice ])
    expect(result).to be_available
  end

  it "keeps serving a stale entry while it refreshes" do
    allow(App::PreviewProjects).to receive(:for_job).and_return(resolved)
    described_class.refresh!(job)

    travel(described_class::FRESH_FOR + 1.second) do
      result = nil
      expect { result = described_class.for_job(job) }
        .to have_enqueued_job(RefreshPreviewProjectsSnapshotJob).with(job.id)
      expect(result.choices).to eq([ choice ])
    end
  end

  it "enqueues one refresh per dedupe window" do
    expect {
      described_class.for_job(job)
      described_class.for_job(job)
    }.to have_enqueued_job(RefreshPreviewProjectsSnapshotJob).exactly(:once)
  end

  it "keys the snapshot by the Job branch" do
    allow(App::PreviewProjects).to receive(:for_job).and_return(resolved)
    described_class.refresh!(job)
    job.update!(branch_name: "feature-2")

    expect(described_class.for_job(job).unavailable_reason).to eq("refresh_pending")
  end

  it "has the refresh job resolve and store the choices" do
    allow(App::PreviewProjects).to receive(:for_job).and_return(resolved)

    RefreshPreviewProjectsSnapshotJob.perform_now(job.id)

    expect(described_class.for_job(job).choices).to eq([ choice ])
  end
end
