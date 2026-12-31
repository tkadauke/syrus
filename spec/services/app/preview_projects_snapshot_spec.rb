require "rails_helper"

RSpec.describe App::PreviewProjectsSnapshot do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, default_branch: "main") }
  let_it_be(:job) { Factories.job_record(repository: repository, user: user, branch_name: "feature", state: "implemented") }
  let(:choice) { App::PreviewProjects::Choice.new(id: "web", label: "Web", path: "web", owner_config_path: "web/.syrus.yml") }

  def stub_preview_project
    stub_repository_content(repository, files: {
      "web/.syrus.yml" => "project:\n  id: web\n  label: Web\npreview:\n  start: bin/dev\n"
    })
    stub_repository_changes(repository, head: job.branch_name, paths: [ "web/index.html" ])
  end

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
    stub_preview_project

    result = nil
    expect { result = described_class.for_job(job) }
      .to have_enqueued_job(RefreshPreviewProjectsSnapshotJob).with(job.id)

    expect(FakeRepositoryContentProvider.calls).to be_empty
    expect(result.choices).to be_empty
    expect(result.unavailable_reason).to eq("refresh_pending")
  end

  it "serves the refreshed choices without resolving them again" do
    stub_preview_project
    described_class.refresh!(job)
    # A warm content cache would hide an inline resolution. Keep only the snapshot warm.
    Rails.cache.delete_matched(%r{^#{RepositoryContent::Reader::CACHE_NAMESPACE}/})
    reads = FakeRepositoryContentProvider.calls.dup

    result = nil
    expect { result = described_class.for_job(job) }.not_to have_enqueued_job(RefreshPreviewProjectsSnapshotJob)

    expect(result.choices).to eq([ choice ])
    expect(result).to be_available
    expect(FakeRepositoryContentProvider.calls).to eq(reads)
  end

  it "keeps serving a stale entry while it refreshes" do
    stub_preview_project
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
    stub_preview_project
    described_class.refresh!(job)
    job.update!(branch_name: "feature-2")

    expect(described_class.for_job(job).unavailable_reason).to eq("refresh_pending")
  end

  it "has the refresh job resolve and store the choices" do
    stub_preview_project

    RefreshPreviewProjectsSnapshotJob.perform_now(job.id)

    expect(described_class.for_job(job).choices).to eq([ choice ])
  end
end
