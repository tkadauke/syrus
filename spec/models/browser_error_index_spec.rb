require "rails_helper"
require "rake"

RSpec.describe BrowserErrorIndex do
  before(:all) do
    Rails.application.load_tasks
  end

  before do
    SearchRecord.connection.execute("DROP TABLE IF EXISTS browser_error_fts")
    Rake::Task["syrus:prepare_search"].reenable
    Rake::Task["syrus:prepare_search"].invoke
  end

  it "indexes browser error diagnostic fields for full text search" do
    event = BrowserErrorEvent.record!(
      user: Factories.user,
      payload: {
        "fingerprint" => "stack-fingerprint",
        "name" => "TypeError",
        "message" => "undefined is not an object",
        "stack" => "at JobWorkflowList.map",
        "path" => "/jobs/3188"
      }
    )

    described_class.upsert(event)

    expect(described_class.search(query: "JobWorkflowList", since: 1.hour.ago)).to eq([ event.id ])
  end

  it "shares one row byte ceiling across all indexed text fields" do
    stub_const("SearchIndexWriteLimits::MAX_ROW_BYTES", 40)
    event = BrowserErrorEvent.record!(
      user: Factories.user,
      payload: {
        "fingerprint" => "bounded-row",
        "message" => "message #{'m' * 30}",
        "stack" => "stack #{'s' * 100}"
      }
    )

    described_class.upsert(event)
    fields = described_class.connection.select_one(
      "SELECT message, search_text FROM browser_error_fts WHERE browser_error_event_id = #{event.id}"
    )
    expect(fields.fetch("message")).to start_with("message")

    expect(fields.values.sum(&:bytesize)).to be <= SearchIndexWriteLimits::MAX_ROW_BYTES
  end

  it "memoizes table availability instead of re-querying sqlite_master on every call" do
    described_class.reset_availability_cache!
    queries = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      queries << payload[:sql].to_s if payload[:sql].to_s.include?("sqlite_master")
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      expect(described_class.available?).to be(true)
      queries.clear
      2.times { expect(described_class.available?).to be(true) }
    end

    expect(queries).to be_empty
  end

  it "recomputes availability after an explicit cache reset" do
    expect(described_class.available?).to be(true)

    SearchRecord.connection.execute("DROP TABLE IF EXISTS browser_error_fts")
    described_class.reset_availability_cache!

    expect(described_class.available?).to be(false)
  end

  it "prunes expired rows in bounded batches" do
    cutoff = 1.day.ago
    user = Factories.user
    stale_events = 3.times.map do |index|
      BrowserErrorEvent.create!(
        user: user,
        occurred_at: cutoff - index.minutes,
        fingerprint: "stale-#{index}",
        name: "TypeError",
        message: "stale"
      )
    end
    fresh_event = BrowserErrorEvent.create!(
      user: user,
      occurred_at: cutoff + 1.minute,
      fingerprint: "fresh",
      name: "TypeError",
      message: "fresh"
    )
    (stale_events + [ fresh_event ]).each { |event| described_class.upsert(event) }

    expect(described_class.prune_before(cutoff, limit: 2)).to eq(2)
    remaining_ids = SearchRecord.connection.select_values(
      "SELECT browser_error_event_id FROM browser_error_fts ORDER BY browser_error_event_id"
    ).map(&:to_i)

    expect(remaining_ids).to include(fresh_event.id)
    expect(remaining_ids & stale_events.map(&:id)).to contain_exactly(stale_events.first.id)
  end
end
