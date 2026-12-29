require "rails_helper"

RSpec.describe AppUserChannel, type: :channel do
  it "streams events for the connected user" do
    user = Factories.user
    stub_connection current_user: user

    subscribe

    expect(subscription).to be_confirmed
    expect(subscription).to have_stream_for(user)
  end

  it "rejects a subscription whose connection predates a password change" do
    user = Factories.user
    stub_connection current_user: user
    allow(connection).to receive(:credential_status).and_return(:revoked)
    allow(connection).to receive(:close)

    subscribe

    expect(subscription).to be_rejected
    expect(connection).to have_received(:close).with(reason: "unauthorized", reconnect: false)
  end

  it "does not transmit to a connection whose credentials became stale" do
    user = Factories.user
    stub_connection current_user: user
    subscribe
    connection.define_singleton_method(:with_current_credentials) { :revoked }
    allow(connection).to receive(:close)

    subscription.transmit({ type: "changed" })

    expect(transmissions).to be_empty
    expect(subscription.streams).to be_empty
    expect(connection).to have_received(:close).with(reason: "unauthorized", reconnect: false)
  end
end
