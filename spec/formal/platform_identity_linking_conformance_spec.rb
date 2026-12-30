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
    expect_input_coverage(fixture.cases, flags: %w[fresh_before matching_platform], owner_before: [ 0, 1, 2 ])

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
      replay = PlatformIdentityLinking.consume(token:, platform: "slack", external_id: "replay-#{index}")
      expect(replay.outcome).to eq(example.fetch("fresh_after") ? :linked : :invalid)
      actual_owner = identity&.user_id == user.id ? 1 : identity&.user_id == other.id ? 2 : 0
      expect(actual_owner).to eq(example.fetch("owner_after"))
    end
  end

  it "keeps the first owner when different tokens race to insert one identity" do
    first_user = Factories.user
    second_user = Factories.user
    external_id = "contended-identity"
    first_token = PlatformIdentityLinking.generate(user: first_user, platform: "slack")
    second_token = PlatformIdentityLinking.generate(user: second_user, platform: "slack")

    expect(
      PlatformIdentityLinking.consume(token: first_token, platform: "slack", external_id:)
    ).to be_linked

    # Reproduce a stale lookup and uniqueness validation from a competing
    # transaction, then let the real unique index reject its insert. SQLite
    # test transactions cannot expose this interleaving reliably across
    # separate database connections.
    stale_identity = PlatformIdentity.new(platform: "slack", external_id:)
    allow(stale_identity).to receive(:valid?).and_return(true)
    allow(PlatformIdentity).to receive(:find_or_initialize_by).and_call_original
    allow(PlatformIdentity).to receive(:find_or_initialize_by)
      .with(platform: "slack", external_id:)
      .and_return(stale_identity)

    result = PlatformIdentityLinking.consume(
      token: second_token,
      platform: "slack",
      external_id:
    )

    expect(result).to be_already_linked
    expect(PlatformIdentity.find_by!(platform: "slack", external_id:).user_id).to eq(first_user.id)
  end
end
