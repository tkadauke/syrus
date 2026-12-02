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

  describe "portable backups" do
    let(:owner) { Factories.user }
    let(:repository) { Factories.repository(user: owner, owner: "acme", name: "widgets") }

    it "round-trips active records without local ids, audit rows, or deleted records" do
      exported = AgentMemory::Entry.create!(user: owner, kind: "decision", scope: "repository",
        scope_id: repository.id, content: "Keep this", published: true, source_type: "chat", source_id: 123)
      deleted = AgentMemory::Entry.create!(user: owner, kind: "feedback", scope: "global", content: "Remove this")
      deleted.soft_delete_by!(owner)
      output = StringIO.new

      result = Syrus::Memory.backup_export(user: owner, output: output)
      serialized = output.string
      AgentMemory::Entry.where(user: owner).destroy_all
      imported = Syrus::Memory.backup_import(user: owner, source: StringIO.new(serialized))

      expect(result.record_count).to eq(1)
      expect(serialized).not_to include("source_id", deleted.content)
      expect(imported.counts).to eq(created: 1, skipped: 0, conflicted: 0, transformed: 0, failed: 0)
      restored = AgentMemory::Entry.find_by!(portable_id: exported.portable_id)
      expect(restored.attributes.slice("kind", "scope", "content", "published", "source_type"))
        .to eq("kind" => "decision", "scope" => "repository", "content" => "Keep this",
          "published" => true, "source_type" => "chat")
      expect(restored.repository).to eq(repository)
    end

    it "dry-runs without mutation and applies explicit idempotency and conflict policies" do
      entry = AgentMemory::Entry.create!(user: owner, kind: "decision", scope: "global", content: "Original")
      output = StringIO.new
      Syrus::Memory.backup_export(user: owner, output: output)
      backup = output.string

      dry_run = Syrus::Memory.backup_dry_run_import(user: owner, source: StringIO.new(backup), conflict_policy: :overwrite)
      repeated = Syrus::Memory.backup_import(user: owner, source: StringIO.new(backup))
      entry.update!(content: "Locally changed")
      conflict = Syrus::Memory.backup_import(user: owner, source: StringIO.new(backup), conflict_policy: :skip)
      overwritten = Syrus::Memory.backup_import(user: owner, source: StringIO.new(backup), conflict_policy: :overwrite)

      expect(dry_run.dry_run).to be(true)
      expect(repeated.counts[:skipped]).to eq(1)
      expect(conflict.counts[:conflicted]).to eq(1)
      expect(overwritten.counts[:transformed]).to eq(1)
      expect(entry.reload.content).to eq("Original")
    end

    it "persists and re-exports downgraded repository visibility as private" do
      record = {
        "portable_id" => SecureRandom.uuid, "kind" => "decision", "scope" => "global",
        "repository" => nil, "content" => "Keep this private", "visibility" => "repository",
        "confidence" => nil, "created_at" => Time.current.iso8601(6), "updated_at" => Time.current.iso8601(6),
        "provenance" => { "provider" => "example" }
      }
      input = StringIO.new
      Syrus::MemoryBackup::Writer.new(input).write([ record ])

      imported = Syrus::Memory.backup_import(user: owner, source: StringIO.new(input.string))

      entry = AgentMemory::Entry.find_by!(portable_id: record.fetch("portable_id"))
      expect(imported.transformed).to contain_exactly(
        portable_id: record.fetch("portable_id"), changes: [ "visibility reduced to private" ]
      )
      expect(entry).to have_attributes(visibility: "private", published: false)

      output = StringIO.new
      Syrus::Memory.backup_export(user: owner, output: output)
      reader = Syrus::MemoryBackup::Reader.new(StringIO.new(output.string))
      reader.validate
      expect(reader.each_record.first.fetch("visibility")).to eq("private")
    ensure
      reader&.close
    end

    it "fully validates the stream before calling the mutating provider" do
      output = StringIO.new
      AgentMemory::Entry.create!(user: owner, kind: "decision", scope: "global", content: "Safe")
      Syrus::Memory.backup_export(user: owner, output: output)
      AgentMemory::Entry.where(user: owner).destroy_all
      malformed = output.string.sub(/"value":"[0-9a-f]+"/, '"value":"bad"')

      expect { Syrus::Memory.backup_import(user: owner, source: StringIO.new(malformed)) }
        .to raise_error(Syrus::MemoryBackup::InvalidBackup)
      expect(AgentMemory::Entry.where(user: owner)).to be_empty
    end
  end
end
