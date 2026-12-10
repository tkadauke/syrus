require "rails_helper"

RSpec.describe Mcp::Tools::ReadWorkerHealthTool do
  let(:admin) { Factories.user(admin: true) }
  let(:chat) { ChatSession.create!(user: admin, title: "Operations") }

  def parsed(response)
    JSON.parse(response.content.first.fetch(:text))
  end

  it "rejects equal, reversed, and malformed ranges before building the health query" do
    expect(WorkerHostHealthSample).not_to receive(:worker_role)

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

    expect(equal.content.first.fetch(:text)).to include("since must be before until")
    expect(reversed.content.first.fetch(:text)).to include("since must be before until")
    expect(malformed.content.first.fetch(:text)).to include("since must be a valid timestamp")
  end

  it "preserves valid narrow empty-host results and forwards existing limits" do
    payload = instance_double(Admin::WorkerHealthPayload, as_json: { hosts: [] })
    allow(Admin::WorkerHealthPayload).to receive(:new).and_return(payload)

    response = described_class.call(
      server_context: { chat_session: chat },
      hostname: "missing-worker",
      since: "2026-03-08T01:59:59-05:00",
      until: "2026-03-08T03:00:00-04:00",
      sample_limit_per_host: 100,
      minute_bucket_window_minutes: 1440
    )

    expect(parsed(response)).to eq("hosts" => [])
    expect(Admin::WorkerHealthPayload).to have_received(:new).with(
      hostname: "missing-worker",
      since: "2026-03-08T01:59:59-05:00",
      until_time: "2026-03-08T03:00:00-04:00",
      sample_limit_per_host: 100,
      minute_bucket_window_minutes: 1440
    )
  end
end
