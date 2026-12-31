require "rails_helper"

RSpec.describe Factories do
  describe ".user" do
    it "signs in with the default password" do
      user = described_class.user

      expect(User.authenticate_by(email_address: user.email_address, password: Factories::DEFAULT_PASSWORD)).to eq(user)
    end

    it "gives each user a digest of its own when a password is given" do
      user = described_class.user(password: "another-secret")

      expect(user.reload.authenticate("another-secret")).to eq(user)
      expect(user.authenticate(Factories::DEFAULT_PASSWORD)).to be(false)
    end

    it "stores a given digest as it is" do
      digest = User.new(password: "digest-secret").password_digest

      user = described_class.user(password_digest: digest)

      expect(user.reload.authenticate("digest-secret")).to eq(user)
    end
  end
end
