require "rails_helper"

RSpec.describe AgentMemory::DataCleanup do
  let_it_be(:user) { Factories.user }

  it "defers user destruction until the durable purge completes" do
    memory = AgentMemory::Entry.create!(user: user, kind: "project_fact", scope: "global", content: "remembered")

    expect { 2.times { user.destroy } }.to have_enqueued_job(MemoryPurgeJob).once
    expect(AgentMemory::Entry.where(id: memory.id)).to exist
    operation = MemoryPurgeOperation.find_by!(user_id: user.id)
    expect(operation).to have_attributes(state: "enqueued", provider_key: "agent_memory")

    MemoryPurgeJob.perform_now(operation.id)
    expect(operation.reload).to have_attributes(state: "completed", attempts: 1)
    expect(AgentMemory::Entry.where(user_id: user.id)).to be_empty
    expect(user.destroy).to be_truthy
  end

  it "still cleans up while the plugin is disabled" do
    PluginRecord.find_or_create_by!(name: "agent_memory").update!(enabled: false, disableable: true)
    memory = AgentMemory::Entry.create!(user: user, kind: "project_fact", scope: "global", content: "remembered")

    user.destroy!
    expect(AgentMemory::Entry.where(id: memory.id)).to be_empty
  end

  it "records an enqueue failure instead of leaving offboarding stuck as enqueued" do
    adapter = MemoryPurgeJob.queue_adapter
    allow(adapter).to receive(:enqueue).and_call_original
    allow(adapter).to receive(:enqueue).with(an_instance_of(MemoryPurgeJob)).and_raise(ActiveJob::EnqueueError)

    expect { user.destroy }.to raise_error(RuntimeError) { |error|
      expect(MemoryPurgeOperation.find_by!(user_id: user.id).last_error).to include(error.message)
    }
    expect(MemoryPurgeOperation.find_by!(user_id: user.id)).to have_attributes(
      state: "failed", last_error: be_present
    )
  end

  it "no longer declares an association on User" do
    expect(User.reflect_on_association(:agent_memories)).to be_nil
  end
end
