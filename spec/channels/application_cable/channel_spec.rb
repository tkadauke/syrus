require "rails_helper"

class CredentialFenceTestChannel < ApplicationCable::Channel
  class_attribute :performed, default: false

  def mutate(_data)
    self.class.performed = true
  end
end

RSpec.describe CredentialFenceTestChannel, type: :channel do
  before do
    described_class.performed = false
    stub_connection current_user: Factories.user
    connection.define_singleton_method(:with_current_credentials) do |&block|
      block.call
      :delivered
    end
    subscribe
  end

  it "does not perform an action after the connection credentials become stale" do
    allow(connection).to receive(:credential_status).and_return(:revoked)
    allow(connection).to receive(:close)

    perform :mutate

    expect(described_class.performed).to be(false)
    expect(connection).to have_received(:close).with(reason: "unauthorized", reconnect: false)
  end

  it "hands outgoing frames to Action Cable inside the locked credential fence" do
    frames = -> { transmissions }
    inside_fence = []
    connection.define_singleton_method(:with_current_credentials) do |&block|
      block.call
      inside_fence.concat(frames.call)
      :delivered
    end

    subscription.transmit({ type: "changed" })

    expect(inside_fence).to include("type" => "changed")
    expect(transmissions).to include("type" => "changed")
  end

  it "does not transmit when the locked credential fence rejects delivery" do
    connection.define_singleton_method(:with_current_credentials) { :revoked }
    allow(connection).to receive(:close)

    subscription.transmit({ type: "changed" })

    expect(transmissions).to be_empty
    expect(connection).to have_received(:close).with(reason: "unauthorized", reconnect: false)
  end

  # Regression: a lock wait on the user's row timing out behind unrelated
  # work closed the socket as unauthorized with no reconnect, and the UI
  # stayed silently stale until the page was reloaded.
  it "drops a frame it cannot verify but tells the client to reconnect" do
    connection.define_singleton_method(:with_current_credentials) { :unavailable }
    allow(connection).to receive(:close)

    subscription.transmit({ type: "changed" })

    expect(transmissions).to be_empty
    expect(connection).to have_received(:close).with(reason: "credentials_unavailable", reconnect: true)
  end

  it "does not perform an action it cannot verify, and tells the client to reconnect" do
    allow(connection).to receive(:credential_status).and_return(:unavailable)
    allow(connection).to receive(:close)

    perform :mutate

    expect(described_class.performed).to be(false)
    expect(connection).to have_received(:close).with(reason: "credentials_unavailable", reconnect: true)
  end
end
