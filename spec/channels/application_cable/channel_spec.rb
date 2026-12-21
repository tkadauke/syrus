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
      true
    end
    subscribe
  end

  it "does not perform an action after the connection credentials become stale" do
    allow(connection).to receive(:credentials_current?).and_return(false)
    allow(connection).to receive(:close)

    perform :mutate

    expect(described_class.performed).to be(false)
    expect(connection).to have_received(:close).with(reason: "unauthorized", reconnect: false)
  end

  it "hands outgoing frames to Action Cable inside the locked credential fence" do
    expect(connection).to receive(:with_current_credentials).and_call_original

    subscription.transmit({ type: "changed" })

    expect(transmissions).to include("type" => "changed")
  end

  it "does not transmit when the locked credential fence rejects delivery" do
    connection.define_singleton_method(:with_current_credentials) { false }
    allow(connection).to receive(:close)

    subscription.transmit({ type: "changed" })

    expect(transmissions).to be_empty
    expect(connection).to have_received(:close).with(reason: "unauthorized", reconnect: false)
  end
end
