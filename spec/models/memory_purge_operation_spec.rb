require "rails_helper"

RSpec.describe MemoryPurgeOperation do
  it "requires an audited administrator reason for override" do
    user = Factories.user
    actor = Factories.user(admin: true)
    operation = described_class.create!(user:, provider_key: "remote", provider_name: "Remote")

    expect { operation.override!(actor:, reason: "Provider account was independently erased.") }
      .to change(AdminAction.where(action: "override_memory_purge"), :count).by(1)
    expect(operation).to have_attributes(state: "overridden", overridden_by_user: actor,
      override_reason: "Provider account was independently erased.")
  end

  it "rejects non-admin overrides" do
    operation = described_class.create!(user: Factories.user, provider_key: "remote", provider_name: "Remote")
    expect { operation.override!(actor: Factories.user, reason: "Trust me") }.to raise_error(ArgumentError)
    expect(operation.reload.overridden_by_user).to be_nil
  end

  it "redacts and bounds provider errors before persistence" do
    error = StandardError.new("token=super-secret #{'é' * 5_000}")

    message = described_class.safe_error(error)

    expect(message).to include("StandardError", CommandRedactor::REDACTED)
    expect(message).not_to include("super-secret")
    expect(message.bytesize).to be <= described_class::LAST_ERROR_MAX_BYTES
    expect(message).to be_valid_encoding
  end
end
