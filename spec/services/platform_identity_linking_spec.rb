require "rails_helper"

RSpec.describe PlatformIdentityLinking do
  let(:user) { Factories.user }

  around do |example|
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    example.run
  ensure
    Rails.cache = original_cache
  end

  it "consumes token freshness while holding the target user's lock" do
    token = described_class.generate(user: user, platform: "slack")
    allow(User).to receive(:find).with(user.id).and_return(user)
    expect(user).to receive(:with_lock).and_call_original

    result = described_class.consume(
      token: token,
      platform: "slack",
      external_id: "123",
      external_handle: "alice"
    )

    expect(result).to be_linked
  end
end
