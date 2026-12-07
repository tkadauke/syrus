require "rails_helper"

RSpec.describe SignInIdentityResolver do
  def identity(subject:, email:, email_verified: true)
    Syrus::Plugin::SignInProvider::Identity.new(
      provider: "example", subject:, email:, email_verified:, name: "Ada", groups: %w[admins]
    )
  end

  it "links a verified identity to an existing user but never creates one" do
    user = Factories.user(email_address: "ada@example.com")

    result = described_class.resolve(identity(subject: "stable-1", email: "ADA@example.com"))

    expect(result.user).to eq(user)
    expect(result.identity).to have_attributes(provider: "example", subject: "stable-1", groups: %w[admins])
    expect(User.count).to eq(1)
  end

  it "rejects first-time linking when the email is unverified" do
    Factories.user(email_address: "ada@example.com")

    result = described_class.resolve(identity(subject: "stable-1", email: "ada@example.com", email_verified: false))

    expect(result.error).to eq(:unverified_email)
    expect(SignInIdentity.count).to eq(0)
  end

  it "matches an existing link by subject after the provider email changes" do
    user = Factories.user(email_address: "old@example.com")
    user.sign_in_identities.create!(provider: "example", subject: "stable-1", email: "old@example.com", groups: [])

    result = described_class.resolve(identity(subject: "stable-1", email: "new@example.com"))

    expect(result.user).to eq(user)
    expect(result.identity.reload.email).to eq("new@example.com")
  end

  it "rejects a verified identity that does not match an existing user" do
    result = described_class.resolve(identity(subject: "stable-1", email: "unknown@example.com"))

    expect(result.error).to eq(:unknown_user)
    expect(User.count).to eq(0)
  end
end
