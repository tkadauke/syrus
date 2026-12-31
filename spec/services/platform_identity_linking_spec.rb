require "rails_helper"

RSpec.describe PlatformIdentityLinking do
  let_it_be(:user) { Factories.user }

  around do |example|
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    example.run
  ensure
    Rails.cache = original_cache
  end

  it "consumes token freshness while holding the target user's lock" do
    token = described_class.generate(user: user, platform: "slack")
    allow(User).to receive(:find).and_call_original
    allow(User).to receive(:find).with(user.id).and_return(user)
    locked = false
    allow(user).to receive(:with_lock).and_wrap_original do |lock, *args, &block|
      lock.call(*args) do
        locked = true
        block.call
      ensure
        locked = false
      end
    end
    allow(Rails.cache).to receive(:delete).and_wrap_original do |delete, key, **options|
      expect(locked).to be(true), "linking token consumed outside the user lock" if key.to_s.start_with?("platform_identity_linking:")
      delete.call(key, **options)
    end

    result = described_class.consume(
      token: token,
      platform: "slack",
      external_id: "123",
      external_handle: "alice"
    )

    expect(result).to be_linked
    expect(PlatformIdentity.find_by!(platform: "slack", external_id: "123").user).to eq(user)
    replay = described_class.consume(token: token, platform: "slack", external_id: "456")
    expect(replay.outcome).to eq(:invalid)
    expect(PlatformIdentity.where(platform: "slack", external_id: "456")).not_to exist
  end
end
