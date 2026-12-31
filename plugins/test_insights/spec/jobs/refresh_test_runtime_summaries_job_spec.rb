require "rails_helper"
require_relative "../support/test_insights_examples"

RSpec.describe RefreshTestRuntimeSummariesJob do
  include TestInsightsExamples

  let(:all_graders) { TestInsights::RuntimeSummary::ALL_GRADERS }

  def summaries(ids)
    TestInsights::RuntimeSummary.where(test_identity_id: ids)
  end

  def expect_refreshed(ids, samples: 1)
    expect(summaries(ids).pluck(:test_identity_id, :grader_name)).to match_array(ids.product([ "rspec", all_graders ]))
    expect(summaries(ids)).to all(have_attributes(sample_count: samples, avg_duration_ms: 100))
  end

  it "refreshes the requested identities for the grader" do
    first, second, other = ingest_identities(3)

    described_class.perform_now([ first, first, second ], "rspec")

    expect_refreshed([ first, second ])
    expect(summaries(other)).to be_empty
  end

  it "refreshes in bounded batches and reports batch workload telemetry" do
    samples = 3
    ids = ingest_identities(described_class::BATCH_SIZE + 2, samples: samples)
    phases = []
    allow(Syrus::Host::PerformanceLogging).to receive(:phase).and_wrap_original do |original, name, metadata = {}, &block|
      original.call(name, metadata, &block).tap { phases << [ name, metadata.dup ] }
    end

    described_class.perform_now(ids, "rspec")

    expect_refreshed(ids, samples: samples)
    overall = phases.to_h.fetch("test_insights.runtime_summary_refresh")
    batches = phases.filter_map { |name, metadata| metadata if name == "test_insights.runtime_summary_refresh.batch" }
    expect(overall).to include(
      requested_identity_count: ids.size,
      due_identity_count: ids.size,
      processed_identity_count: ids.size,
      processed_sample_count: ids.size * samples,
      summary_count: summaries(ids).count,
      batch_count: batches.size,
      batch_size: described_class::BATCH_SIZE
    )
    expect(batches.sum { |batch| batch.fetch(:batch_size) }).to eq(ids.size)
    batches.each.with_index(1) do |batch, number|
      size = batch.fetch(:batch_size)
      expect(size).to be_between(1, described_class::BATCH_SIZE)
      expect(batch).to include(batch_number: number, processed_identity_count: size, processed_sample_count: size * samples, summary_count: size * 2)
    end
  end

  it "rechecks each batch so work refreshed by another job is not repeated" do
    ids = ingest_identities(described_class::BATCH_SIZE + 1)
    refreshed_elsewhere = nil
    allow(Syrus::Host::PerformanceLogging).to receive(:phase).and_wrap_original do |original, name, metadata = {}, &block|
      original.call(name, metadata, &block).tap do
        next unless name == "test_insights.runtime_summary_refresh.batch" && refreshed_elsewhere.nil?

        refreshed_elsewhere = (ids - summaries(ids).pluck(:test_identity_id)).sole
        TestInsights::RuntimeSummary.refresh_many!([ refreshed_elsewhere ], grader_names: [ "rspec" ])
        # A new measurement would change the average if the waiting job repeated the work.
        TestInsights::TestCase.where(test_identity_id: refreshed_elsewhere).update_all(duration_ms: 500)
      end
    end

    described_class.perform_now(ids, "rspec")

    expect_refreshed(ids)
    expect(refreshed_elsewhere).to be_present
  end

  it "does nothing without identities" do
    expect(insight_queries { described_class.perform_now([], "rspec") }).to be_empty
  end

  describe "refresh throttling" do
    it "skips identities whose grader and all-grader summaries are fresh" do
      ids = ingest_identities(4)
      fresh, stale, partial = ids
      described_class.perform_now([ fresh, stale, partial ], "rspec")
      summaries(stale).where(grader_name: "rspec").update_all(updated_at: (TestInsights::RuntimeSummary::REFRESH_INTERVAL + 1.hour).ago)
      summaries(partial).where(grader_name: "rspec").delete_all
      TestInsights::TestCase.where(test_identity_id: fresh).update_all(duration_ms: 500)

      described_class.perform_now(ids, "rspec")

      expect_refreshed(ids)
      expect(summaries(stale).where(grader_name: "rspec").sole.updated_at).to be > 1.hour.ago
    end

    it "does not refresh at all when every identity is fresh" do
      ids = ingest_identities(1)
      described_class.perform_now(ids, "rspec")

      expect(insight_queries { described_class.perform_now(ids, "rspec") }).to be_empty
      expect_refreshed(ids)
    end
  end
end
