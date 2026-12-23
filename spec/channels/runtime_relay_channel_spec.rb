require "rails_helper"

RSpec.describe RuntimeRelay::Connection, type: :channel do
  let(:key) { "mac-worker-1" }
  let(:token) { RuntimeRelay::Credential.issue(key) }

  it "connects a daemon with a valid credential over TLS" do
    connect "/cable/runtime_relay", headers: { "Authorization" => "Bearer #{token}", "X-Forwarded-Proto" => "https" },
      env: { "HTTPS" => "on" }
    expect(connection.relay_worker_key).to eq(key)
  end

  it "allows loopback without TLS" do
    connect "/cable/runtime_relay", headers: { "Authorization" => "Bearer #{token}" }, env: { "REMOTE_ADDR" => "127.0.0.1" }
    expect(connection.relay_worker_key).to eq(key)
  end

  it "rejects a non-loopback connection without TLS even with a valid credential" do
    expect {
      connect "/cable/runtime_relay", headers: { "Authorization" => "Bearer #{token}" }, env: { "REMOTE_ADDR" => "10.1.2.3" }
    }.to have_rejected_connection
  end

  it "rejects missing, malformed and user API-token credentials" do
    Factories.user(api_token: "user-token")
    [ nil, "Bearer", "Bearer nope", "Bearer user-token" ].each do |header|
      headers = header ? { "Authorization" => header } : {}
      expect {
        connect "/cable/runtime_relay", headers: headers, env: { "REMOTE_ADDR" => "127.0.0.1" }
      }.to have_rejected_connection
    end
  end
end

RSpec.describe RuntimeRelay::Channel, type: :channel do
  let(:key) { "mac-worker-1" }

  before { stub_connection relay_worker_key: key }

  def hello(worker_key = key)
    { "f" => RuntimeRelay::Protocol.encode(:ctl, :hello, worker_key: worker_key, handlers: [ "h" ]) }
  end

  it "runs the relay handshake and streams its wake-ups" do
    subscribe
    expect(subscription).to have_stream_from(RuntimeRelay::Hub.wake_stream(key))
    perform_receive = subscription.receive(hello)
    expect(transmissions.last["f"]).to include("welcome")
    expect(RuntimeRelayDaemon.find_by!(worker_key: key)).to be_connected
  end

  it "refuses a hello for a worker other than the connection's" do
    subscribe
    subscription.receive(hello("other-worker"))
    expect(RuntimeRelayDaemon.where(worker_key: "other-worker")).to be_empty
    expect(transmissions.last["f"]).to include("unauthorized")
  end

  it "marks the daemon disconnected on unsubscribe" do
    subscribe
    subscription.receive(hello)
    unsubscribe
    expect(RuntimeRelayDaemon.find_by!(worker_key: key)).not_to be_connected
  end
end
