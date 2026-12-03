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

    def provider
      entries = Syrus::PluginRegistry.capability_catalog(:memory_store)
      first = entries.first
      return unless first

      implementation = first.fetch(:provider).constantize
      {
        key: (first[:key] || implementation.key).to_s,
        name: implementation.display_name,
        plugin: first.fetch(:plugin),
        capabilities: entries.select { |entry| entry[:provider] == first[:provider] }.map { |entry| entry.fetch(:capability) }.uniq
      }
    end

    def purge_operation_recorded?(user:)
      MemoryPurgeOperation.where(user_id: user.id).exists?
    end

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

    def backup_export(user:, output:, max_records: Syrus::MemoryBackup::DEFAULT_MAX_RECORDS,
                      max_bytes: Syrus::MemoryBackup::DEFAULT_MAX_BYTES)
      return unless capability_available?(:backup_export)

      records = dispatch(:backup_export, Syrus::Plugin::MemoryStore::BackupExportContext.new(user:), user:)
      return unless records

      Syrus::MemoryBackup::Writer.new(output, max_records:, max_bytes:).write(records)
    end

    def backup_validate(source:, max_records: Syrus::MemoryBackup::DEFAULT_MAX_RECORDS,
                        max_bytes: Syrus::MemoryBackup::DEFAULT_MAX_BYTES)
      reader = Syrus::MemoryBackup::Reader.new(source, max_records:, max_bytes:)
      reader.validate
    ensure
      reader&.close
    end

    def backup_dry_run_import(user:, source:, conflict_policy: :skip, **limits)
      backup_import(user:, source:, conflict_policy:, dry_run: true, **limits)
    end

    def backup_import(user:, source:, conflict_policy: :skip, dry_run: false,
                      max_records: Syrus::MemoryBackup::DEFAULT_MAX_RECORDS,
                      max_bytes: Syrus::MemoryBackup::DEFAULT_MAX_BYTES)
      return unless capability_available?(:backup_import)

      policy = conflict_policy.to_sym
      raise ArgumentError, "unsupported conflict policy #{conflict_policy.inspect}" unless Syrus::MemoryBackup::CONFLICT_POLICIES.include?(policy)

      reader = Syrus::MemoryBackup::Reader.new(source, max_records:, max_bytes:)
      reader.validate # The provider cannot mutate until the entire stream is valid.
      dispatch(:backup_import, Syrus::Plugin::MemoryStore::BackupImportContext.new(
        user:, records: reader.each_record, conflict_policy: policy, dry_run:
      ), user:)
    ensure
      reader&.close
    end

    def selective_deletion(user:, ids:)
      dispatch(:selective_deletion, Syrus::Plugin::MemoryStore::SelectiveDeletionContext.new(user:, ids: Array(ids)), user:)
    end

    def user_purge(user:, provider_key: nil)
      if provider_key
        provider_name = provider_name_for(:user_purge, provider_key)
        dispatch(:user_purge, Syrus::Plugin::MemoryStore::UserPurgeContext.new(user:), provider_name:)
      else
        dispatch(:user_purge, Syrus::Plugin::MemoryStore::UserPurgeContext.new(user:), user:)
      end
    end

    class << self
      alias_method :backup_purge, :user_purge
    end

    def provider_name_for(capability, provider_key)
      entry = Syrus::PluginRegistry.capability_catalog(:memory_store).find do |candidate|
        next unless candidate.fetch(:capability) == capability

        implementation = candidate.fetch(:provider).constantize
        (candidate[:key] || implementation.key).to_s == provider_key.to_s
      end
      raise Syrus::Plugin::Dispatch::MissingKey, "No memory provider for key #{provider_key.inspect}" unless entry

      entry.fetch(:provider)
    end
    private_class_method :provider_name_for

    def dispatch(operation, context, user: nil, **options)
      options[:provider_key] = selected_provider(user:) unless options[:provider_name]
      Syrus::Plugin::Dispatch.call(:memory_store, operation, context, **options.compact)
    end
    private_class_method :dispatch
  end
end
