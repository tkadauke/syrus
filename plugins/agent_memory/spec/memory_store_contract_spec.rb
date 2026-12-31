require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe AgentMemory::Store do
  subject(:provider) { described_class }

  let_it_be(:user) { Factories.user }
  let(:contexts) do
    {
      prompt_context: Syrus::Plugin::MemoryStore::PromptContext.new(user:, repository_ids: []),
      chat_context_lines: Syrus::Plugin::MemoryStore::ChatContext.new(user:, repository_ids: [], byte_budget: 1_000),
      chat_instructions: Syrus::Plugin::MemoryStore::ChatInstructionsContext.new(request_id: nil),
      selected_review_memories: Syrus::Plugin::MemoryStore::ReviewSelectionContext.new(user:, repository_id: nil, ids: []),
      backup_export: Syrus::Plugin::MemoryStore::BackupExportContext.new(user:),
      backup_import: Syrus::Plugin::MemoryStore::BackupImportContext.new(user:, records: [], conflict_policy: :skip, dry_run: true),
      selective_deletion: Syrus::Plugin::MemoryStore::SelectiveDeletionContext.new(user:, ids: []),
      user_purge: Syrus::Plugin::MemoryStore::UserPurgeContext.new(user:)
    }
  end
  let(:decline_contexts) do
    {
      prompt_context: Syrus::Plugin::MemoryStore::PromptContext.new(user: nil, repository_ids: []),
      chat_context_lines: Syrus::Plugin::MemoryStore::ChatContext.new(user: nil, repository_ids: [], byte_budget: 0),
      chat_instructions: Syrus::Plugin::MemoryStore::ChatInstructionsContext.new(request_id: :decline),
      selected_review_memories: Syrus::Plugin::MemoryStore::ReviewSelectionContext.new(user: nil, repository_id: nil, ids: []),
      backup_export: Syrus::Plugin::MemoryStore::BackupExportContext.new(user: nil),
      backup_import: Syrus::Plugin::MemoryStore::BackupImportContext.new(user: nil, records: [], conflict_policy: :skip, dry_run: true),
      selective_deletion: Syrus::Plugin::MemoryStore::SelectiveDeletionContext.new(user: nil, ids: []),
      user_purge: Syrus::Plugin::MemoryStore::UserPurgeContext.new(user: nil)
    }
  end

  it_behaves_like "a valid memory_store provider",
    plugin: "agent_memory", provider: "AgentMemory::Store",
    contexts: -> { contexts }, decline_contexts: -> { decline_contexts }
end
