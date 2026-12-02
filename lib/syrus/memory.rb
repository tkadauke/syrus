module Syrus
  # Core's side of the `memory_store` extension point.
  #
  # Unsupported and failed capabilities use the family contract's safe absent
  # value, so a narrow or temporarily broken store never breaks a prompt.
  module Memory
    module_function

    def contract_version
      Syrus::Plugin::MemoryStore::CONTRACT_VERSION
    end

    def capabilities
      Syrus::PluginRegistry.capability_catalog(:memory_store).map { |entry| entry.fetch(:capability) }.uniq.freeze
    end

    def providers
      Syrus::PluginRegistry.capability_catalog(:memory_store).group_by { |entry| entry.fetch(:key).to_s }.map do |key, entries|
        implementation = entries.first.fetch(:provider).constantize
        { key:, display_name: implementation.display_name.to_s,
          capabilities: entries.map { |entry| entry.fetch(:capability).to_s }.uniq.sort }
      end.sort_by { |provider| provider.fetch(:display_name) }
    end

    def selected_provider(user: nil)
      user&.memory_store_provider.presence || providers.first&.fetch(:key)
    end

    def capability_available?(operation) = capabilities.include?(operation.to_sym)
    def available? = capabilities.any?

    def prompt_context(user:, repository_ids:)
      dispatch(:prompt_context, Syrus::Plugin::MemoryStore::PromptContext.new(
        user:, repository_ids: Array(repository_ids).compact
      ), user:).to_s
    end

    def chat_context_lines(user:, repository_ids:, byte_budget:)
      Array(dispatch(:chat_context_lines, Syrus::Plugin::MemoryStore::ChatContext.new(
        user:, repository_ids: Array(repository_ids).compact, byte_budget:
      ), user:))
    end

    def chat_instructions(user: nil)
      dispatch(:chat_instructions, Syrus::Plugin::MemoryStore::ChatInstructionsContext.new(request_id: nil), user:).to_s
    end

    def selected_review_memories(user:, repository_id:, ids:)
      Array(dispatch(:selected_review_memories, Syrus::Plugin::MemoryStore::ReviewSelectionContext.new(
        user:, repository_id:, ids: Array(ids)
      ), user:))
    end

    def backup_export(user:)
      dispatch(:backup_export, Syrus::Plugin::MemoryStore::BackupExportContext.new(user:), user:)
    end

    def backup_import(user:, source:)
      dispatch(:backup_import, Syrus::Plugin::MemoryStore::BackupImportContext.new(user:, source:), user:)
    end

    def selective_deletion(user:, ids:)
      dispatch(:selective_deletion, Syrus::Plugin::MemoryStore::SelectiveDeletionContext.new(user:, ids: Array(ids)), user:)
    end

    def user_purge(user:)
      dispatch(:user_purge, Syrus::Plugin::MemoryStore::UserPurgeContext.new(user:), user:)
    end

    def dispatch(operation, context, user: nil)
      Syrus::Plugin::Dispatch.call(:memory_store, operation, context, provider_key: selected_provider(user:))
    end
    private_class_method :dispatch
  end
end
