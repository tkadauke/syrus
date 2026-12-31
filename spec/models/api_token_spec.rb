require "rails_helper"

RSpec.describe ApiToken do
  let(:user) { Factories.user }

  describe ".authenticate" do
    it "finds the owning user for an active token only" do
      plaintext = user.generate_api_token!("CI")

      expect(described_class.authenticate(plaintext).user).to eq(user)

      user.api_tokens.find_by!(name: "CI").revoke!
      expect(described_class.authenticate(plaintext)).to be_nil
    end

    it "ignores blank and unknown tokens" do
      expect(described_class.authenticate(nil)).to be_nil
      expect(described_class.authenticate("syrus_nope")).to be_nil
    end
  end

  it "keeps several tokens per user valid independently" do
    first = user.generate_api_token!("one")
    second = user.generate_api_token!("two")

    user.api_tokens.find_by!(name: "one").revoke!

    expect(described_class.authenticate(first)).to be_nil
    expect(described_class.authenticate(second).user).to eq(user)
  end

  it "requires a name" do
    expect(user.api_tokens.new(name: "", token: described_class.generate_plaintext)).not_to be_valid
  end

  describe "#touch_last_used!" do
    it "records first use and throttles later writes" do
      token = user.api_tokens.create!(name: "CI", token: described_class.generate_plaintext)

      token.touch_last_used!
      first_use = token.reload.last_used_at
      expect(first_use).to be_present

      token.touch_last_used!
      expect(token.reload.last_used_at).to eq(first_use)
    end
  end

  describe "User default token helpers" do
    it "treats assigning api_token as setting the Default token and nil as revoking all" do
      user.update!(api_token: "syrus_abc")

      expect(user.api_tokens.active.pluck(:name)).to eq([ "Default" ])
      expect(user.reload.api_token).to eq("syrus_abc")

      user.update!(api_token: nil)
      expect(user.reload.api_token?).to be false
    end

    it "revoke_api_token! revokes every active token" do
      user.generate_api_token!("a")
      user.generate_api_token!("b")

      user.revoke_api_token!

      expect(user.api_token?).to be false
    end
  end
end
