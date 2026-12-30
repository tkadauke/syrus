require "rails_helper"
require_relative "../support/test_insights_examples"

RSpec.describe RefreshTestIdentitiesJob do
  include TestInsightsExamples
  include ActiveJob::TestHelper

  it "refreshes the requested identities, then indexes them for search" do
    first, second, other = ingest_identities(3)

    expect { described_class.perform_now([ first, first, second, nil ]) }
      .to have_enqueued_job(IndexTestIdentitiesJob).with([ first, second ]).on_queue("plugin_test_insights")
    expect(TestInsights::TestIdentity.where(id: [ first, second ]).pluck(:last_status)).to eq(%w[passed passed])
    expect(TestInsights::TestIdentity.find(other).last_status).to be_nil
  end

  it "does nothing without identities" do
    reads = insight_queries do
      expect { described_class.perform_now([]) }.not_to have_enqueued_job(IndexTestIdentitiesJob)
    end
    expect(reads).to be_empty
  end

  it "runs on the plugin queue, off the compute workers that run graders" do
    expect { described_class.perform_later([ 1 ]) }.to have_enqueued_job(described_class).on_queue("plugin_test_insights")
  end
end
