require "rails_helper"

RSpec.describe MemoryPurgeJob do
  let_it_be(:user) { Factories.user }
  let_it_be(:operation) do
    MemoryPurgeOperation.create!(user:, provider_key: "remote", provider_name: "Remote memory")
  end

  it "records a failed attempt as enqueued while an automatic retry remains" do
    allow(Syrus::Memory).to receive(:user_purge).and_return(false)

    described_class.perform_now(operation.id)
    expect(operation.reload).to have_attributes(state: "enqueued", attempts: 1)
    expect(operation.last_error).to include("did not confirm")
  end

  it "records a failed operation when the automatic retry cannot be enqueued" do
    job = described_class.new(operation.id)
    allow(job).to receive(:enqueue).and_return(false)
    allow(Syrus::Memory).to receive(:user_purge).and_return(false)

    expect { job.perform_now }.to raise_error("Could not enqueue memory purge retry")
    expect(operation.reload).to have_attributes(state: "failed", attempts: 1)
    expect(operation.last_error).to include("Could not enqueue memory purge retry")
  end

  it "records a completed purge so offboarding can finish" do
    allow(Syrus::Memory).to receive(:user_purge).with(user:, provider_key: "remote").and_return(true)

    described_class.perform_now(operation.id)

    expect(operation.reload).to have_attributes(state: "completed", attempts: 1, last_error: nil)
    expect(operation.completed_at).to be_present
  end

  it "is idempotent after completion" do
    operation.update!(state: "completed", completed_at: Time.current)
    expect(Syrus::Memory).not_to receive(:user_purge)
    described_class.perform_now(operation.id)
  end

  it "serializes duplicate executions and invokes the provider only once" do
    allow(Syrus::Memory).to receive(:user_purge).with(user:, provider_key: "remote").and_return(true)

    2.times { described_class.perform_now(operation.id) }

    expect(Syrus::Memory).to have_received(:user_purge).once
    expect(operation.reload).to be_completed
  end
end
