module AgentMemory
  # The plugin's `memory_store` provider: everything core asks of a memory
  # store, in one place. Core never names `AgentMemory::Entry`; it asks
  # `Syrus::Host::Memory`, which asks this.
  class Store
    include Syrus::Host::MemoryStore

    def self.key = :agent_memory
    def self.display_name = "Agent Memory"

    ORDER = Arel.sql(
      "CASE WHEN scope = 'repository' THEN 0 ELSE 1 END, " \
      "confidence IS NULL ASC, confidence DESC, " \
      "last_verified_at IS NULL ASC, last_verified_at DESC, created_at DESC"
    ).freeze

    def self.prompt_context(context)
      return if context.user.blank?

      PromptContext.new(user: context.user, repository_ids: context.repository_ids).to_s
    end

    # Pinned-context lines for a chat system prompt, clipped to the caller's
    # remaining byte budget. The last line reports what was left out, so a
    # truncated list never reads as a complete one.
    def self.chat_context_lines(context)
      return if context.user.blank?

      entries = Entry.visible_to(context.user, context.repository_ids).order(ORDER)
      remaining = context.byte_budget.to_i
      rendered = 0
      total = entries.size

      lines = entries.filter_map do |entry|
        next if remaining <= 0

        line = "#{label_for(entry)} #{entry.content.squish}"
        clipped = line.safe_byteslice(0, remaining)
        remaining -= clipped.bytesize
        rendered += 1
        "  - #{clipped}#{clipped.bytesize < line.bytesize ? "..." : ""}"
      end

      omitted = total - rendered
      lines << "  - (#{omitted} more not shown — call list_memories to retrieve them)" if omitted.positive?
      lines
    end

    def self.chat_instructions(context)
      return if context.request_id == :decline

      <<~TEXT.strip
        ## Memory

        Use the Syrus memory MCP tools to persist facts across conversations.
        Do NOT write to the filesystem for memory -- not to MEMORY.md, not to
        any chat workspace directory.

        **When to save:** user profile details (role, expertise), corrections
        and confirmed approaches, project decisions, external references,
        architectural choices.

        **Tools:**
        - `write_memory(kind, scope, content)` -- create a memory.
          `scope: global` for cross-repo facts; `scope: repository` +
          `scope_id` (repository id) for repo-specific ones.
        - `list_memories` / `search_memories(query)` -- retrieve. Required
          before consequential actions (see Memory preflight); otherwise call
          when prior context seems relevant.
        - `read_memory(memory_id)` -- read the full content of a specific
          memory.
        - `delete_memory(memory_id)` -- remove stale or wrong memories when
          asked.
        - `publish_memory(memory_id)` -- share with all users in that scope.
        - `unpublish_memory(memory_id)` -- make it private again.

        **Kinds:** `user_pref`, `feedback`, `project_fact`, `reference`, `decision`.

        **Memory preflight (required before consequential actions):** Do not
        decide for yourself whether prior context "seems relevant" before a
        consequential action. Before drafting or submitting a Job or Epic
        proposal, scheduling unattended work, changing priority or
        dependencies, requesting an administrative repair, or performing any
        other consequential mutation, complete these steps first:

        1. `list_memories(kind: "user_pref", limit: 100)` -- list the visible
           `user_pref` memories.
        2. `search_memories(query)` -- search with concise terms from the
           requested action and its main subject (for example "priority
           proposal" or "schedule repair").
        3. `read_memory(memory_id)` -- read any truncated matching entry you
           need to apply correctly.
        4. Apply the relevant preferences, feedback, and decisions before you
           choose arguments or call the consequential tool.

        If the memory tools fail or are unavailable, say you could not complete
        the memory preflight and do not perform the consequential mutation.
        Ordinary read-only answers and conversation do not need a memory search.
      TEXT
    end

    def self.selected_review_memories(context)
      normalized_ids = Array(context.ids).filter_map { |value| Integer(value, exception: false) }.uniq
      return if context.user.blank?
      return [] if normalized_ids.empty?

      Entry.active.repository_scope(context.repository_id)
        .where(id: normalized_ids, user_id: context.user.id, published: true).order(:id)
        .map { |entry| { id: entry.id, revision: entry.updated_at.iso8601, content: entry.content } }
    end

    def self.backup_export(context)
      return if context.user.blank?

      Enumerator.new do |records|
        Entry.active.where(user_id: context.user.id).includes(:repository).order(:id).find_each do |entry|
          records << portable_record(entry)
        end
      end
    end

    def self.backup_import(context)
      return if context.user.blank?

      buckets = { created: [], skipped: [], conflicted: [], transformed: [], failed: [] }
      context.records.each do |record|
        import_record(context, record.stringify_keys, buckets)
        break if context.conflict_policy == :fail && buckets[:conflicted].any?
      rescue StandardError => error
        buckets[:failed] << { portable_id: record["portable_id"], error: error.message }
      end
      Syrus::Host::MemoryBackup::ImportResult.new(dry_run: context.dry_run, **buckets)
    end

    def self.selective_deletion(context)
      return if context.user.blank?

      entries = Entry.active.where(user_id: context.user&.id, id: Array(context.ids))
      entries.find_each { |entry| entry.soft_delete_by!(context.user) }
      true
    end

    def self.user_purge(context)
      return if context.user.blank?

      Entry.where(user_id: context.user&.id).find_each(&:destroy!)
      true
    end

    def self.portable_record(entry)
      {
        "portable_id" => entry.portable_id,
        "kind" => entry.kind,
        "scope" => entry.scope,
        "repository" => entry.repository && { "owner" => entry.repository.owner, "name" => entry.repository.name },
        "content" => entry.content,
        "visibility" => entry.visibility.presence || (entry.published? ? "repository" : "private"),
        "confidence" => entry.confidence,
        "created_at" => entry.created_at.iso8601(6),
        "updated_at" => entry.updated_at.iso8601(6),
        "provenance" => { "provider" => "agent_memory", "source_type" => entry.source_type }.compact,
        "provider_metadata" => {
          "org.syrus.agent_memory" => {
            "author" => entry.author,
            "last_verified_at" => entry.last_verified_at&.iso8601(6),
            "expires_at" => entry.expires_at&.iso8601(6)
          }.compact
        }
      }
    end
    private_class_method :portable_record

    def self.import_record(context, record, buckets)
      existing = Entry.find_by(user_id: context.user.id, portable_id: record.fetch("portable_id"))
      attributes, transformations = import_attributes(context.user, record)
      if existing
        return buckets[:skipped] << identity(record) if equivalent?(existing, attributes)
        return buckets[:conflicted] << identity(record).merge(reason: "portable_id already exists") unless context.conflict_policy == :overwrite

        existing.assign_attributes(attributes)
        existing.save! unless context.dry_run
        buckets[:transformed] << identity(record).merge(changes: [ "overwritten" ] + transformations)
      else
        Entry.create!(attributes.merge(user: context.user, portable_id: record.fetch("portable_id"))) unless context.dry_run
        buckets[:created] << identity(record)
        buckets[:transformed] << identity(record).merge(changes: transformations) if transformations.any?
      end
    end
    private_class_method :import_record

    def self.import_attributes(user, record)
      repository = resolve_repository(user, record["repository"])
      metadata = record.dig("provider_metadata", "org.syrus.agent_memory") || {}
      visibility = record.fetch("visibility")
      transformations = []
      published = visibility == "repository"
      if published && record["scope"] != "repository"
        published = false
        visibility = "private"
        transformations << "visibility reduced to private"
      end
      attributes = {
        kind: record.fetch("kind"), scope: record.fetch("scope"), scope_id: repository&.id,
        content: record.fetch("content"), published:, visibility:, confidence: record["confidence"],
        source_type: record.dig("provenance", "source_type"), author: metadata["author"],
        last_verified_at: metadata["last_verified_at"], expires_at: metadata["expires_at"],
        created_at: record.fetch("created_at"), updated_at: record.fetch("updated_at")
      }
      [ attributes, transformations ]
    end
    private_class_method :import_attributes

    def self.resolve_repository(user, reference)
      return unless reference

      repository = user.repositories.where("LOWER(owner) = ? AND LOWER(name) = ?",
        reference.fetch("owner").downcase, reference.fetch("name").downcase).first
      raise ActiveRecord::RecordNotFound, "repository #{reference.fetch('owner')}/#{reference.fetch('name')} is not available" unless repository

      repository
    end
    private_class_method :resolve_repository

    def self.equivalent?(entry, attributes)
      attributes.except(:created_at, :updated_at).all? do |name, value|
        current = if name == :visibility
          entry.visibility.presence || (entry.published? ? "repository" : "private")
        else
          entry.public_send(name)
        end
        current.to_s == value.to_s
      end
    end
    private_class_method :equivalent?

    def self.identity(record) = { portable_id: record.fetch("portable_id") }
    private_class_method :identity

    def self.label_for(entry)
      scope_suffix = entry.scope == "repository" ? "/#{entry.scope_id}" : ""
      "[#{entry.kind}#{scope_suffix}#{entry.published? ? "/shared" : ""}]"
    end
    private_class_method :label_for
  end
end
