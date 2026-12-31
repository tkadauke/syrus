require "rails_helper"

RSpec.describe ApplicationCable::Connection, type: :channel do
  # A slow connect is invisible in request timing -- the upgrade is fast and
  # the auth lookup that can actually be slow happens after it. Both phases
  # land in performance_log_events, so a slow connect is attributable without
  # a new table.
  it "records connect and identify phases so a slow handshake is attributable" do
    Factories.user(api_token: "syrus_desktop_token")
    phases = []
    allow(PerformanceLogging).to receive(:phase).and_wrap_original do |original, name, *args, &block|
      phases << name
      original.call(name, *args, &block)
    end

    connect "/cable", headers: { "Authorization" => "Bearer syrus_desktop_token" }

    expect(phases).to include("cable.connect", "cable.connect.identify")
  end

  it "still rejects an unauthorized connection while instrumented" do
    expect {
      connect "/cable", headers: { "Authorization" => "Bearer nope" }
    }.to have_rejected_connection
  end

  it "connects with an API token in the Authorization header" do
    user = Factories.user(api_token: "syrus_desktop_token")

    connect "/cable", headers: { "Authorization" => "Bearer syrus_desktop_token" }

    expect(connection.current_user).to eq(user)
  end

  it "invalidates an established connection when the password digest changes" do
    user = Factories.user(api_token: "syrus_desktop_token", password: "oldsecret")
    connect "/cable", headers: { "Authorization" => "Bearer syrus_desktop_token" }

    expect(connection.credentials_current?).to be(true)

    user.update!(password: "newsecret", password_confirmation: "newsecret")

    expect(connection.credentials_current?).to be(false)
  end

  it "invalidates an established cookie connection when its session is destroyed" do
    user = Factories.user
    session = user.sessions.create!
    cookies.signed[:session_id] = session.id
    connect "/cable"

    session.destroy!

    expect(connection.credentials_current?).to be(false)
  end

  it "checks the exact named token at every delivery" do
    user = Factories.user
    user.generate_api_token!
    token = user.user_api_tokens.build(name: "Laptop")
    connect "/cable", headers: { "Authorization" => "Bearer #{token.issue!}" }

    user.revoke_api_token!
    expect(connection.with_current_credentials { }).to eq(:delivered)
    token.destroy!
    expect(connection.credentials_current?).to be(false)
    expect(connection.with_current_credentials { raise "revoked delivery" }).to eq(:revoked)
  end

  it "invalidates an established token connection when its token is revoked" do
    user = Factories.user(api_token: "syrus_desktop_token")
    connect "/cable", headers: { "Authorization" => "Bearer syrus_desktop_token" }

    user.revoke_api_token!

    expect(connection.credentials_current?).to be(false)
  end

  it "holds the authenticating session and user locks through a delivery hand-off" do
    user = Factories.user
    session = user.sessions.create!
    cookies.signed[:session_id] = session.id
    connect "/cable"
    lock_observations = []

    allow(User).to receive(:lock).and_wrap_original do |original, *args|
      lock_observations << :user
      original.call(*args)
    end
    allow(Session).to receive(:where).and_wrap_original do |original, *args|
      relation = original.call(*args)
      allow(relation).to receive(:lock).and_wrap_original do |lock_original, *lock_args|
        lock_observations << :session
        lock_original.call(*lock_args)
      end
      relation
    end

    accepted = connection.with_current_credentials { lock_observations << :handoff }

    expect(accepted).to eq(:delivered)
    expect(lock_observations).to eq([ :user, :session, :handoff ])
  end

  it "fails a locked delivery closed when credential freshness cannot be read" do
    Factories.user(api_token: "syrus_desktop_token")
    connect "/cable", headers: { "Authorization" => "Bearer syrus_desktop_token" }
    allow(User).to receive(:lock).and_raise(ActiveRecord::ConnectionNotEstablished)

    expect(connection.with_current_credentials { raise "must not hand off" }).to eq(:unavailable)
  end

  it "reports a lock wait timeout on the user's row as unavailable, not revoked" do
    Factories.user(api_token: "syrus_desktop_token")
    connect "/cable", headers: { "Authorization" => "Bearer syrus_desktop_token" }
    allow(User).to receive(:lock).and_raise(ActiveRecord::LockWaitTimeout)

    expect(connection.with_current_credentials { raise "must not hand off" }).to eq(:unavailable)
  end

  it "refuses a revoked credential for good but asks the client to retry an unanswerable check" do
    Factories.user(api_token: "syrus_desktop_token")
    connect "/cable", headers: { "Authorization" => "Bearer syrus_desktop_token" }
    allow(connection).to receive(:close)

    connection.refuse_for_credentials(:unavailable)
    connection.refuse_for_credentials(:revoked)

    expect(connection).to have_received(:close).with(reason: "credentials_unavailable", reconnect: true).ordered
    expect(connection).to have_received(:close).with(reason: "unauthorized", reconnect: false).ordered
  end

  it "fails closed when credential freshness cannot be read" do
    Factories.user(api_token: "syrus_desktop_token")
    connect "/cable", headers: { "Authorization" => "Bearer syrus_desktop_token" }
    allow(User).to receive(:where).and_raise(ActiveRecord::ConnectionNotEstablished)

    expect(connection.credentials_current?).to be(false)
    expect(connection.credential_status).to eq(:unavailable)
  end

  it "rejects an invalid API token in the Authorization header" do
    expect {
      connect "/cable", headers: { "Authorization" => "Bearer invalid" }
    }.to have_rejected_connection
  end

  it "does not fall back to a query token when an Authorization header is present" do
    Factories.user(api_token: "valid_query_token")

    expect {
      connect "/cable?api_token=valid_query_token", headers: { "Authorization" => "Bearer invalid" }
    }.to have_rejected_connection
  end

  it "connects with an API token query parameter" do
    user = Factories.user(api_token: "syrus_desktop_token")

    connect "/cable?api_token=syrus_desktop_token"

    expect(connection.current_user).to eq(user)
  end

  it "rejects an invalid API token query parameter" do
    expect {
      connect "/cable?api_token=invalid"
    }.to have_rejected_connection
  end

  describe "connection metrics" do
    around do |example|
      original_registry = Syrus::Metrics.registry
      Syrus::Metrics.reset!
      described_class.declare_metrics!
      ApplicationCable::Connection::CONNECTIONS_PER_USER.clear
      example.run
    ensure
      Syrus::Metrics.instance_variable_set(:@registry, original_registry)
      ApplicationCable::Connection::CONNECTIONS_PER_USER.clear
    end

    def cable_connections = Syrus::Metrics.gauge(:syrus_cable_connections).samples.first&.last
    def cable_connections_per_user_max = Syrus::Metrics.gauge(:syrus_cable_connections_per_user_max).samples.first&.last

    it "tracks live connections and the busiest single user across connect/disconnect" do
      alice = Factories.user(api_token: "syrus_alice_token")
      bob = Factories.user(api_token: "syrus_bob_token")

      connect "/cable?api_token=#{alice.api_token}"
      first_alice_connection = connection
      expect(cable_connections).to eq(1)
      expect(cable_connections_per_user_max).to eq(1)

      connect "/cable?api_token=#{alice.api_token}"
      expect(cable_connections).to eq(2)
      expect(cable_connections_per_user_max).to eq(2)

      connect "/cable?api_token=#{bob.api_token}"
      expect(cable_connections).to eq(3)
      expect(cable_connections_per_user_max).to eq(2)

      first_alice_connection.disconnect
      expect(cable_connections).to eq(2)
      expect(cable_connections_per_user_max).to eq(1)
    end
  end
end
