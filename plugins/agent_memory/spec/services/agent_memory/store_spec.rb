require "rails_helper"

RSpec.describe AgentMemory::Store do
  describe ".selected_review_memories" do
    let(:owner) { Factories.user }
    let(:other_user) { Factories.user }
    let(:repository) { Factories.repository(user: owner) }

    def memory(user: owner, repository_id: repository.id, published: true, content: "Selected policy")
      AgentMemory::Entry.create!(user:, kind: "project_fact", scope: "repository", scope_id: repository_id,
        published:, content:)
    end

    it "returns only explicitly selected published repository memories owned by the reviewer owner" do
      selected = memory
      memory(content: "Eligible but unused")
      private_memory = memory(published: false, content: "Private")
      foreign_memory = memory(user: other_user, content: "Someone else's")
      other_repository_memory = memory(repository_id: Factories.repository(user: owner).id, content: "Other repository")

      context = Syrus::Plugin::MemoryStore::ReviewSelectionContext.new(
        user: owner, repository_id: repository.id,
        ids: [ selected.id, private_memory.id, foreign_memory.id, other_repository_memory.id ]
      )
      result = described_class.selected_review_memories(context)

      expect(result).to contain_exactly(id: selected.id, revision: selected.updated_at.iso8601,
        content: "Selected policy")
    end
  end

  describe "data-management capabilities" do
    let(:owner) { Factories.user }
    let(:other_user) { Factories.user }

    def memory(user)
      AgentMemory::Entry.create!(user:, kind: "project_fact", scope: "global", content: "Remember me")
    end

    it "selectively soft-deletes only entries owned by the requested user" do
      selected = memory(owner)
      retained = memory(owner)
      foreign = memory(other_user)
      context = Syrus::Plugin::MemoryStore::SelectiveDeletionContext.new(
        user: owner, ids: [ selected.id, foreign.id ]
      )

      expect(described_class.selective_deletion(context)).to be(true)
      expect(selected.reload).to be_deleted
      expect(retained.reload).not_to be_deleted
      expect(foreign.reload).not_to be_deleted
    end

    it "purges every entry for one user without affecting another user" do
      first = memory(owner)
      second = memory(owner)
      foreign = memory(other_user)
      context = Syrus::Plugin::MemoryStore::UserPurgeContext.new(user: owner)

      expect(described_class.user_purge(context)).to be(true)
      expect(AgentMemory::Entry.where(id: [ first.id, second.id ])).to be_empty
      expect(AgentMemory::Entry.where(id: foreign.id)).to exist
    end
  end
end
