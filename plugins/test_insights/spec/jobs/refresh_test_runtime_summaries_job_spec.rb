require "rails_helper"

RSpec.describe RefreshTestRuntimeSummariesJob do
  it "refreshes the requested identities for the grader" do
    result = TestInsights::RuntimeSummary::RefreshResult.new(identity_count: 2, sample_count: 20, summary_count: 4)
    allow(TestInsights::RuntimeSummary).to receive(:refresh_many!).and_return(result)

    described_class.perform_now([ 3, 3, 7 ], "rspec")

    expect(TestInsights::RuntimeSummary).to have_received(:refresh_many!)
      .with([ 3, 7 ], grader_names: [ "rspec" ])
  end

  it "refreshes in bounded batches and reports batch workload telemetry" do
    ids = (1..(described_class::BATCH_SIZE + 2)).to_a
    phases = []
    allow(TestInsights::RuntimeSummary).to receive(:identity_ids_due_for_refresh) do |candidate_ids|
      candidate_ids
    end
    allow(TestInsights::RuntimeSummary).to receive(:refresh_many!) do |batch|
      TestInsights::RuntimeSummary::RefreshResult.new(
        identity_count: batch.size,
        sample_count: batch.size * 10,
        summary_count: batch.size * 2
      )
    end
    allow(Syrus::Host::PerformanceLogging).to receive(:phase) do |name, metadata, &block|
      block.call.tap { phases << [ name, metadata.dup ] }
    end

    described_class.perform_now(ids, "rspec")

    expect(TestInsights::RuntimeSummary).to have_received(:refresh_many!).twice
    expect(TestInsights::RuntimeSummary).to have_received(:refresh_many!)
      .with(ids.first(described_class::BATCH_SIZE), grader_names: [ "rspec" ])
    expect(TestInsights::RuntimeSummary).to have_received(:refresh_many!)
      .with(ids.last(2), grader_names: [ "rspec" ])
    overall = phases.find { |name, _metadata| name == "test_insights.runtime_summary_refresh" }.last
    expect(overall).to include(
      requested_identity_count: ids.size,
      due_identity_count: ids.size,
      processed_identity_count: ids.size,
      processed_sample_count: ids.size * 10,
      summary_count: ids.size * 2,
      batch_count: 2,
      batch_size: described_class::BATCH_SIZE
    )
    expect(phases.filter_map { |name, metadata| metadata if name.end_with?(".batch") }).to contain_exactly(
      include(batch_number: 1, batch_size: described_class::BATCH_SIZE, processed_sample_count: described_class::BATCH_SIZE * 10),
      include(batch_number: 2, batch_size: 2, processed_sample_count: 20)
    )
  end

  it "rechecks each batch so work refreshed by another job is not repeated" do
    ids = (1..(described_class::BATCH_SIZE + 1)).to_a
    calls = 0
    allow(TestInsights::RuntimeSummary).to receive(:identity_ids_due_for_refresh) do |candidate_ids|
      calls += 1
      calls == 3 ? [] : candidate_ids
    end
    result = TestInsights::RuntimeSummary::RefreshResult.new(
      identity_count: described_class::BATCH_SIZE,
      sample_count: 0,
      summary_count: 0
    )
    allow(TestInsights::RuntimeSummary).to receive(:refresh_many!).and_return(result)

    described_class.perform_now(ids, "rspec")

    expect(TestInsights::RuntimeSummary).to have_received(:identity_ids_due_for_refresh).exactly(3).times
    expect(TestInsights::RuntimeSummary).to have_received(:refresh_many!).once
      .with(ids.first(described_class::BATCH_SIZE), grader_names: [ "rspec" ])
  end

  it "does nothing without identities" do
    allow(TestInsights::RuntimeSummary).to receive(:refresh_many!)

    described_class.perform_now([], "rspec")

    expect(TestInsights::RuntimeSummary).not_to have_received(:refresh_many!)
  end

  # Recomputing every identity's 100-sample window after every grader run
  # was the largest consumer of production MySQL time; one more sample barely
  # moves the window, so recently refreshed identities are skipped.
  describe "refresh throttling" do
    let(:job) { Factories.job }
    let(:repository) { job.repository }

    def identity!(name)
      TestInsights::TestIdentity.create!(
        repository: repository,
        fingerprint: TestInsights::TestIdentity.fingerprint_for(suite_name: "Suite", name: name),
        suite_name: "Suite",
        name: name
      )
    end

    def summary!(identity, grader_name, updated_at)
      TestInsights::RuntimeSummary.create!(
        repository: repository, test_identity: identity, grader_name: grader_name,
        window: TestInsights::RuntimeSummary::RECENT_100_WINDOW, sample_count: 1, avg_duration_ms: 10,
        p50_duration_ms: 10, p95_duration_ms: 10, min_duration_ms: 10, max_duration_ms: 10,
        created_at: updated_at, updated_at: updated_at
      )
    end

    it "skips identities whose grader and all-grader summaries are fresh" do
      all = TestInsights::RuntimeSummary::ALL_GRADERS
      fresh = identity!("fresh")
      stale = identity!("stale")
      partial = identity!("partial")
      unseen = identity!("unseen")
      summary!(fresh, "rspec", 1.hour.ago)
      summary!(fresh, all, 1.hour.ago)
      summary!(stale, "rspec", 7.hours.ago)
      summary!(stale, all, 1.hour.ago)
      summary!(partial, all, 1.hour.ago)
      result = TestInsights::RuntimeSummary::RefreshResult.new(identity_count: 3, sample_count: 0, summary_count: 0)
      allow(TestInsights::RuntimeSummary).to receive(:refresh_many!).and_return(result)

      described_class.perform_now([ fresh.id, stale.id, partial.id, unseen.id ], "rspec")

      expect(TestInsights::RuntimeSummary).to have_received(:refresh_many!)
        .with([ stale.id, partial.id, unseen.id ], grader_names: [ "rspec" ])
    end

    it "does not refresh at all when every identity is fresh" do
      identity = identity!("fresh")
      summary!(identity, "rspec", 5.minutes.ago)
      summary!(identity, TestInsights::RuntimeSummary::ALL_GRADERS, 5.minutes.ago)
      allow(TestInsights::RuntimeSummary).to receive(:refresh_many!)

      described_class.perform_now([ identity.id ], "rspec")

      expect(TestInsights::RuntimeSummary).not_to have_received(:refresh_many!)
    end
  end
end
