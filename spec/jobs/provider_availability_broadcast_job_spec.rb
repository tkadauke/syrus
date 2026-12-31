require "rails_helper"

RSpec.describe ProviderAvailabilityBroadcastJob do
  it "broadcasts delayed recovery for the user's pinned provider account" do
    user = Factories.user(claude_oauth_token: "first-token")
    account = user.default_provider_account("claude")
    allow(AppEvents).to receive(:broadcast).and_call_original

    described_class.perform_now(user.id, "claude", account.id)

    expect(AppEvents).to have_received(:broadcast).with(hash_including(
      user: user, type: "provider_availability.changed",
      payload: hash_including(provider: "claude", provider_account: account.safe_reference)
    ))
  end

  it "does not accept an account owned by another user" do
    user = Factories.user(claude_oauth_token: "first-token")
    other = Factories.user(claude_oauth_token: "other-token")
    allow(AppEvents).to receive(:broadcast).and_call_original

    described_class.perform_now(user.id, "claude", other.default_provider_account("claude").id)

    expect(AppEvents).not_to have_received(:broadcast).with(hash_including(type: "provider_availability.changed"))
  end
end
