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
      purged_audit_ids = [ first, second ].flat_map { |entry| entry.audit_events.ids }
      foreign_audit_ids = foreign.audit_events.ids
      context = Syrus::Plugin::MemoryStore::UserPurgeContext.new(user: owner)

      expect(described_class.user_purge(context)).to be(true)
      expect(AgentMemory::Entry.where(id: [ first.id, second.id ])).to be_empty
      expect(AgentMemory::Entry.where(id: foreign.id)).to exist
      expect(AgentMemory::AuditEvent.where(id: purged_audit_ids)).to be_empty
      expect(AgentMemory::AuditEvent.where(id: foreign_audit_ids)).to exist
    end
  end

  describe "portable backups" do
    let(:owner) { Factories.user }
    let(:repository) { Factories.repository(user: owner, owner: "acme", name: "widgets") }

    def portable_record(**overrides)
      {
        "portable_id" => SecureRandom.uuid, "kind" => "decision", "scope" => "global",
        "repository" => nil, "content" => "Portable fact", "visibility" => "private",
        "confidence" => nil, "created_at" => Time.current.iso8601(6), "updated_at" => Time.current.iso8601(6),
        "provenance" => { "provider" => "example" }
      }.merge(overrides)
    end

    def expect_failed_record(result, record)
      expect(result.failed).to contain_exactly(
        a_hash_including(portable_id: record.fetch("portable_id"), error: be_present)
      )
    end

    def import_records(*records, **options)
      output = StringIO.new
      Syrus::MemoryBackup::Writer.new(output).write(records)
      Syrus::Memory.backup_import(user: owner, source: StringIO.new(output.string), **options)
    end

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
      expect(restored.audit_events.pluck(:event_type)).to eq([ "created" ])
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
      expect(entry.audit_events.pluck(:event_type)).to eq(%w[created updated updated])
    end

    it "applies model validation to new and overwritten records during dry runs" do
      existing = AgentMemory::Entry.create!(user: owner, kind: "decision", scope: "global", content: "Original")
      invalid_create = portable_record("content" => "x" * (AgentMemory::Entry::CONTENT_MAX_LENGTH + 1))
      invalid_overwrite = portable_record("portable_id" => existing.portable_id,
        "content" => "x" * (AgentMemory::Entry::CONTENT_MAX_LENGTH + 1))

      create_result = import_records(invalid_create, dry_run: true)
      create_import = import_records(invalid_create)
      overwrite_result = import_records(invalid_overwrite, dry_run: true, conflict_policy: :overwrite)
      overwrite_import = import_records(invalid_overwrite, conflict_policy: :overwrite)

      expect(create_result.counts).to eq(created: 0, skipped: 0, conflicted: 0, transformed: 0, failed: 1)
      expect(create_import.counts).to eq(create_result.counts)
      expect(overwrite_result.counts).to eq(created: 0, skipped: 0, conflicted: 0, transformed: 0, failed: 1)
      expect(overwrite_import.counts).to eq(overwrite_result.counts)
      expect_failed_record(create_result, invalid_create)
      expect_failed_record(overwrite_result, invalid_overwrite)
      expect(AgentMemory::Entry.find_by(portable_id: invalid_create.fetch("portable_id"))).to be_nil
      expect(existing.reload.content).to eq("Original")
    end

    it "matches real conflict handling for duplicate portable ids during dry runs" do
      identical = portable_record("content" => "Repeated")
      original = portable_record("content" => "First version")
      replacement = original.merge("content" => "Second version")
      records = [ identical, identical, original, replacement ]
      audit_count = AgentMemory::AuditEvent.count

      dry_run = import_records(*records, dry_run: true, conflict_policy: :overwrite)

      expect(dry_run.counts).to eq(created: 2, skipped: 1, conflicted: 1, transformed: 1, failed: 0)
      expect(AgentMemory::Entry.where(portable_id: records.pluck("portable_id"))).to be_empty
      expect(AgentMemory::AuditEvent.count).to eq(audit_count)

      imported = import_records(*records, conflict_policy: :overwrite)

      expect(imported.counts).to eq(dry_run.counts)
      expect(AgentMemory::Entry.find_by!(portable_id: original.fetch("portable_id")).content).to eq("Second version")
    end

    it "isolates a dry run from a caller transaction that commits" do
      record = portable_record("content" => "Never persist")
      retained = nil

      AgentMemory::Entry.transaction do
        retained = AgentMemory::Entry.create!(user: owner, kind: "decision", scope: "global",
          content: "Outer transaction")
        expect {
          result = import_records(record, dry_run: true)
          expect(result.counts).to eq(created: 1, skipped: 0, conflicted: 0, transformed: 0, failed: 0)
        }.not_to change(AgentMemory::AuditEvent, :count)
      end

      expect(AgentMemory::Entry.where(id: retained.id)).to exist
      expect(AgentMemory::Entry.find_by(portable_id: record.fetch("portable_id"))).to be_nil
      expect(retained.audit_events.pluck(:event_type)).to eq([ "created" ])
    end

    it "persists and re-exports downgraded repository visibility as private" do
      record = portable_record("content" => "Keep this private", "visibility" => "repository")

      imported = import_records(record)

      entry = AgentMemory::Entry.find_by!(portable_id: record.fetch("portable_id"))
      expect(imported.transformed).to contain_exactly(
        a_hash_including(portable_id: record.fetch("portable_id"), changes: include(be_present))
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

    it "maps a repository by stable identity only when the importing user owns it" do
      record = portable_record("scope" => "repository",
        "repository" => { "owner" => repository.owner.upcase, "name" => repository.name.upcase },
        "visibility" => "repository")

      imported = import_records(record)

      expect(imported).to be_success
      expect(AgentMemory::Entry.find_by!(portable_id: record.fetch("portable_id")))
        .to have_attributes(repository:, published: true)
    end

    it "rejects missing or foreign repository identities without importing anything" do
      Factories.repository(user: Factories.user, owner: "elsewhere", name: "private")
      valid = portable_record("content" => "Would otherwise import")
      unavailable = portable_record("scope" => "repository",
        "repository" => { "owner" => "elsewhere", "name" => "private" })

      imported = import_records(valid, unavailable)

      expect(imported.counts).to eq(created: 0, skipped: 0, conflicted: 0, transformed: 0, failed: 1)
      expect_failed_record(imported, unavailable)
      expect(AgentMemory::Entry.where(portable_id: [ valid["portable_id"], unavailable["portable_id"] ])).to be_empty
    end

    it "accepts only supported kinds and scopes and validates native provider metadata" do
      unsupported = portable_record("kind" => "provider_private")
      malformed = portable_record("provider_metadata" => {
        "org.syrus.agent_memory" => { "author" => "robot", "expires_at" => "eventually" }
      })

      kind_result = import_records(unsupported)
      metadata_result = import_records(malformed)

      expect_failed_record(kind_result, unsupported)
      expect_failed_record(metadata_result, malformed)
      expect(AgentMemory::Entry.where(portable_id: [ unsupported["portable_id"], malformed["portable_id"] ])).to be_empty
    end

    it "rolls back earlier writes on a later provider failure" do
      valid = portable_record("content" => "Must roll back")
      invalid = portable_record("scope" => "team")

      imported = import_records(valid, invalid)

      expect(imported.counts).to eq(created: 0, skipped: 0, conflicted: 0, transformed: 0, failed: 1)
      expect(AgentMemory::Entry.find_by(portable_id: valid.fetch("portable_id"))).to be_nil
      expect(AgentMemory::AuditEvent.joins(:entry).where(agent_memory_entries: { portable_id: valid.fetch("portable_id") })).to be_empty
    end

    it "rolls back earlier writes when the fail conflict policy finds a conflict" do
      conflict = AgentMemory::Entry.create!(user: owner, kind: "decision", scope: "global", content: "Local")
      valid = portable_record("content" => "Must roll back")
      conflicting = portable_record("portable_id" => conflict.portable_id, "content" => "Imported")

      imported = import_records(valid, conflicting, conflict_policy: :fail)

      expect(imported.created).to be_empty
      expect(imported.conflicted).to contain_exactly(a_hash_including(portable_id: conflict.portable_id, reason: be_present))
      expect(AgentMemory::Entry.find_by(portable_id: valid.fetch("portable_id"))).to be_nil
      expect(conflict.reload.content).to eq("Local")
    end

    it "clears resolved overwrite conflicts when a later record rolls back the import" do
      conflict = AgentMemory::Entry.create!(user: owner, kind: "decision", scope: "global", content: "Local")
      overwrite = portable_record("portable_id" => conflict.portable_id, "content" => "Imported")
      invalid = portable_record("content" => "x" * (AgentMemory::Entry::CONTENT_MAX_LENGTH + 1))

      imported = import_records(overwrite, invalid, conflict_policy: :overwrite)

      expect(imported.counts).to eq(created: 0, skipped: 0, conflicted: 0, transformed: 0, failed: 1)
      expect(conflict.reload.content).to eq("Local")
      expect(conflict.audit_events.pluck(:event_type)).to eq([ "created" ])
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
