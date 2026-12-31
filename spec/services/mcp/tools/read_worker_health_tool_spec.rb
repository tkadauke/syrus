require "rails_helper"

RSpec.describe Mcp::Tools::ReadWorkerHealthTool do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:chat) { ChatSession.create!(user: admin, title: "Operations") }

  def parsed(response)
    JSON.parse(response.content.first.fetch(:text))
  end

  it "rejects equal, reversed, and malformed ranges before building the health query" do
    queries = []
    capture = lambda do |*, payload|
      queries << payload[:sql] if payload[:sql].match?(/FROM ["`]?worker_host_health_samples/i)
    end
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      equal = described_class.call(
        server_context: { chat_session: chat },
        since: "2026-12-10T17:02:00Z", until: "2026-12-10T17:02:00Z"
      )
      reversed = described_class.call(
        server_context: { chat_session: chat },
        since: "2026-11-01T01:30:00-05:00", until: "2026-11-01T01:45:00-04:00"
      )
      malformed = described_class.call(
        server_context: { chat_session: chat }, since: "not-a-time", until: "2026-12-10T17:02:00Z"
      )

      expect([ equal, reversed, malformed ]).to all(be_error)
      # The tool exposes only text. Distinguish range order from parsing failures.
      expect(equal.content).to eq(reversed.content)
      expect(malformed.content).not_to eq(equal.content)
    end
    expect(queries).to be_empty
  end

  it "preserves valid narrow empty-host results and forwards existing limits" do
    start = Time.iso8601("2026-03-08T01:59:59-05:00")
    samples = 101.times.map do |i|
      WorkerHostHealthSample.create!(hostname: "worker-a", role: "worker", version: "abc123", observed_at: start + (i * 0.5).seconds)
    end

    response = described_class.call(
      server_context: { chat_session: chat },
      hostname: "missing-worker",
      since: "2026-03-08T01:59:59-05:00",
      until: "2026-03-08T03:00:00-04:00",
      sample_limit_per_host: 100,
      minute_bucket_window_minutes: 1440
    )

    expect(parsed(response)).to include("hosts" => [], "minute_bucket" => include("window_minutes" => 1440))
    range = parsed(response).fetch("range")
    expect(Time.iso8601(range.fetch("since"))).to eq(start)
    expect(Time.iso8601(range.fetch("until"))).to eq(start + 1.second)

    populated = described_class.call(server_context: { chat_session: chat }, hostname: "worker-a",
      since: start.iso8601, until: (start + 1.minute).iso8601, sample_limit_per_host: 100)
    expect(parsed(populated).fetch("hosts").sole.fetch("recent_samples").pluck("id")).to eq(samples.last(100).reverse.map(&:id))
  end
end
