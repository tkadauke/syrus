require "rails_helper"

RSpec.describe "Platform identity linking model conformance" do
  fixture = FormalConformance.fixture("platform_identity_linking")

  around do |example|
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    example.run
  ensure
    Rails.cache = original_cache
  end

  it "covers freshness, platform binding, and every existing-owner state" do
    expect(fixture.mode).to eq("fixture")
    expect(fixture.cases.size).to eq(12)

    fixture.cases.each_with_index do |example, index|
      user = Factories.user
      other = Factories.user
      external_id = "target-#{index}"
      token = PlatformIdentityLinking.generate(user:, platform: "slack")

      unless example.fetch("fresh_before")
        expect(
          PlatformIdentityLinking.consume(token:, platform: "slack", external_id: "priming")
        ).to be_linked
        PlatformIdentity.where(platform: "slack", external_id: "priming").delete_all
      end

      case example.fetch("owner_before")
      when 1 then Factories.platform_identity(user:, platform: "slack", external_id:)
      when 2 then Factories.platform_identity(user: other, platform: "slack", external_id:)
      end

      result = PlatformIdentityLinking.consume(
        token:,
        platform: example.fetch("matching_platform") ? "slack" : "discord",
        external_id:
      )
      identity = PlatformIdentity.find_by(platform: "slack", external_id:)

      expect(result.outcome.to_s).to eq(example.fetch("outcome"))
      expect(Rails.cache.exist?(PlatformIdentityLinking.send(:cache_key, Rails.application.message_verifier(:platform_linking).verify(token))))
        .to eq(example.fetch("fresh_after"))
      actual_owner = identity&.user_id == user.id ? 1 : identity&.user_id == other.id ? 2 : 0
      expect(actual_owner).to eq(example.fetch("owner_after"))
    end
  end
end
