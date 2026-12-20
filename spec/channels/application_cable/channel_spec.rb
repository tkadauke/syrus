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
    subscribe
  end

  it "does not perform an action after the connection credentials become stale" do
    allow(connection).to receive(:credentials_current?).and_return(false)
    allow(connection).to receive(:close)

    perform :mutate

    expect(described_class.performed).to be(false)
    expect(connection).to have_received(:close).with(reason: "unauthorized", reconnect: false)
  end
end
