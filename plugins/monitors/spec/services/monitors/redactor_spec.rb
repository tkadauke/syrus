require "rails_helper"

RSpec.describe Monitors::Redactor do
  it "removes known secrets, longest first" do
    redactor = described_class.new(secrets: [ "abcd", "abcdef-token" ])

    expect(redactor.redact("saw abcdef-token and abcd")).to eq("saw [REDACTED] and [REDACTED]")
  end

  it "removes bearer and basic credentials" do
    expect(described_class.new.redact("Authorization: Bearer abc.DEF/123==")).to eq("Authorization: Bearer [REDACTED]")
    expect(described_class.new.redact("Basic dXNlcjpwdw==")).to eq("Basic [REDACTED]")
  end

  it "masks values under secret-named keys at any depth" do
    value = { "headers" => { "Authorization" => "x", "Accept" => "json" }, "list" => [ { "api_key" => "k", "ok" => 1 } ], "password" => nil }

    expect(described_class.new.redact(value)).to eq(
      "headers" => { "Authorization" => "[REDACTED]", "Accept" => "json" }, "list" => [ { "api_key" => "[REDACTED]", "ok" => 1 } ], "password" => nil
    )
  end

  it "keeps a credential's name readable while masking secret-named keys" do
    expect(described_class.new.redact({ "credential" => "api", "token" => "abcdef" })).to eq("credential" => "api", "token" => "[REDACTED]")
  end

  it "learns more secrets without changing the original" do
    base = described_class.new(secrets: [ "first-secret" ])
    wider = base.with_secrets([ "second-secret" ])

    expect(wider.redact("first-secret second-secret")).to eq("[REDACTED] [REDACTED]")
    expect(base.redact("second-secret")).to eq("second-secret")
  end

  it "keeps numbers, booleans and nil, and ignores short secrets" do
    expect(described_class.new(secrets: [ "ab" ]).redact([ 1, true, nil, "ab" ])).to eq([ 1, true, nil, "ab" ])
  end
end
