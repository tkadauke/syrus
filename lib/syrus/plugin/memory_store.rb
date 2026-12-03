module Syrus
  module Plugin
    # Versioned capability family for the durable memory an agent carries
    # between runs. Providers declare only the operations they implement.
    module MemoryStore
      CONTRACT_VERSION = 1

      PromptContext = Data.define(:user, :repository_ids)
      ChatContext = Data.define(:user, :repository_ids, :byte_budget)
      ChatInstructionsContext = Data.define(:request_id)
      ReviewSelectionContext = Data.define(:user, :repository_id, :ids)
      BackupExportContext = Data.define(:user)
      BackupImportContext = Data.define(:user, :records, :conflict_policy, :dry_run)
      SelectiveDeletionContext = Data.define(:user, :ids)
      UserPurgeContext = Data.define(:user)

      STRING_ARRAY = Struct.new(:description) do
        def valid?(value) = value.is_a?(Array) && value.all?(String)
      end.new("Array<String>").freeze
      REVIEW_MEMORIES = Struct.new(:description) do
        def valid?(value)
          value.is_a?(Array) && value.all? do |entry|
            entry.is_a?(Hash) && %i[id revision content].all? { |key| entry.key?(key) || entry.key?(key.to_s) }
          end
        end
      end.new("Array<Hash> containing id, revision, and content").freeze
    end

    MemoryStore::DEFINITION = Family.define(:memory_store, built_in: true) do
      shape :facet
      migrated
      capability :prompt_context, composition: :first_claim, absent: "", tier: :provisional,
        context: MemoryStore::PromptContext, returns: String
      capability :chat_context_lines, composition: :first_claim, absent: [], tier: :provisional,
        context: MemoryStore::ChatContext, returns: MemoryStore::STRING_ARRAY
      capability :chat_instructions, composition: :first_claim, absent: "", tier: :provisional,
        context: MemoryStore::ChatInstructionsContext, returns: String
      capability :selected_review_memories, composition: :first_claim, absent: [], tier: :provisional,
        context: MemoryStore::ReviewSelectionContext, returns: MemoryStore::REVIEW_MEMORIES
      capability :backup_export, composition: :first_claim, absent: nil, tier: :provisional,
        context: MemoryStore::BackupExportContext, returns: Object
      capability :backup_import, composition: :first_claim, absent: nil, tier: :provisional,
        context: MemoryStore::BackupImportContext, returns: Object
      capability :selective_deletion, composition: :first_claim, absent: false, tier: :provisional,
        context: MemoryStore::SelectiveDeletionContext, returns: [ TrueClass, FalseClass ]
      capability :user_purge, composition: :first_claim, absent: false, tier: :provisional,
        context: MemoryStore::UserPurgeContext, returns: [ TrueClass, FalseClass ]
    end
  end
end
