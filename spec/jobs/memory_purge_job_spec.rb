require "rails_helper"

RSpec.describe MemoryPurgeJob do
  let(:user) { Factories.user }
  let(:operation) do
    MemoryPurgeOperation.create!(user:, provider_key: "remote", provider_name: "Remote memory")
  end

  it "records a failed attempt so offboarding remains blocked and retryable" do
    allow(Syrus::Memory).to receive(:user_purge).and_return(false)

    described_class.perform_now(operation.id)
    expect(operation.reload).to have_attributes(state: "failed", attempts: 1)
    expect(operation.last_error).to include("did not confirm")
  end

  it "is idempotent after completion" do
    operation.update!(state: "completed", completed_at: Time.current)
    expect(Syrus::Memory).not_to receive(:user_purge)
    described_class.perform_now(operation.id)
  end
end
