require "rails_helper"

RSpec.describe User, "API token" do
  let(:user) { Factories.user }

  describe "#generate_api_token!" do
    it "returns a fresh token with the syrus_ prefix" do
      token = user.generate_api_token!
      expect(token).to start_with("syrus_")
      # 32 url-safe base64 bytes ≈ 43 chars + the "syrus_" prefix.
      expect(token.length).to be >= 40
    end

    it "persists the token so it can be authenticated" do
      token = user.generate_api_token!
      expect(ApiToken.authenticate(token).user).to eq(user)
    end

    it "keeps a unique index for deterministic encrypted lookup" do
      index = ApiToken.connection.indexes(:api_tokens).find { |candidate| candidate.name == "index_api_tokens_on_token" }

      expect(index).to be_present
      expect(index.columns).to eq([ "token" ])
      expect(index.unique).to be(true)
    end

    it "does not rotate — earlier tokens keep working alongside new ones" do
      first = user.generate_api_token!
      second = user.generate_api_token!
      expect(second).not_to eq(first)
      expect(ApiToken.authenticate(first).user).to eq(user)
      expect(ApiToken.authenticate(second).user).to eq(user)
    end
  end

  describe "#revoke_api_token!" do
    it "revokes every active token" do
      first = user.generate_api_token!
      second = user.generate_api_token!
      user.revoke_api_token!
      expect(user.api_token?).to be(false)
      expect(ApiToken.authenticate(first)).to be_nil
      expect(ApiToken.authenticate(second)).to be_nil
    end
  end

  describe "legacy users.api_token migration" do
    it "copies each legacy token into a Default token that still authenticates" do
      load Rails.root.join("db/migrate/20261231175304_create_api_tokens.rb")
      plaintext = "syrus_legacy_#{SecureRandom.hex(8)}"
      holder = Factories.user
      legacy = Factories.user
      connection = ActiveRecord::Base.connection
      connection.add_column(:users, :api_token, :text) unless connection.column_exists?(:users, :api_token)
      begin
        ciphertext = ApiToken.type_for_attribute(:token).serialize(plaintext)
        connection.execute("UPDATE users SET api_token = #{connection.quote(ciphertext)} WHERE id = #{legacy.id}")

        CreateApiTokens.new.up

        migrated = ApiToken.authenticate(plaintext)
        expect(migrated.user).to eq(legacy)
        expect(migrated.name).to eq("Default")
        expect(holder.reload.api_token?).to be(false)
      ensure
        connection.remove_column(:users, :api_token) if connection.column_exists?(:users, :api_token)
        User.reset_column_information
      end
    end
  end
end
