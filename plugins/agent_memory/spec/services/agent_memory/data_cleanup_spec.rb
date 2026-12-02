require "rails_helper"

RSpec.describe AgentMemory::DataCleanup do
  let(:user) { Factories.user }

  it "defers user destruction until the durable purge completes" do
    AgentMemory::Entry.create!(user: user, kind: "project_fact", scope: "global", content: "remembered")

    expect(user.begin_memory_offboarding!).to be(false)
    expect { user.destroy }.not_to change(AgentMemory::Entry, :count)
    operation = MemoryPurgeOperation.find_by!(user_id: user.id)
    expect(operation).to have_attributes(state: "pending", provider_key: "agent_memory")

    MemoryPurgeJob.perform_now(operation.id)
    expect(operation.reload).to have_attributes(state: "completed", attempts: 1)
    expect(AgentMemory::Entry.where(user_id: user.id)).to be_empty
    expect(user.destroy).to be_truthy
  end

  it "still cleans up while the plugin is disabled" do
    PluginRecord.find_or_create_by!(name: "agent_memory").update!(enabled: false, disableable: true)
    AgentMemory::Entry.create!(user: user, kind: "project_fact", scope: "global", content: "remembered")

    expect(user.destroy).to be_truthy
  end

  it "no longer declares an association on User" do
    expect(User.reflect_on_association(:agent_memories)).to be_nil
  end
end
