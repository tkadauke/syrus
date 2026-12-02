module AgentMemory
  # Validates and atomically imports provider-portable records for one user.
  # Repository references are resolved only through that user's repositories;
  # local database ids and audit history never cross the backup boundary.
  class Importer
    Rollback = Class.new(StandardError)
    NATIVE_METADATA = "org.syrus.agent_memory"
    METADATA_FIELDS = %w[author last_verified_at expires_at].freeze

    def initialize(context)
      @context = context
      @buckets = { created: [], skipped: [], conflicted: [], transformed: [], failed: [] }
    end

    def call
      Entry.transaction do
        context.records.each { |record| import(record.stringify_keys) }
      rescue StandardError => error
        fail_import(error)
        raise ActiveRecord::Rollback
      end
      result
    end

    private

    attr_reader :context, :buckets

    def import(record)
      @current_record = record
      attributes, transformations = attributes_for(record)
      existing = Entry.find_by(user_id: context.user.id, portable_id: record.fetch("portable_id"))

      if existing
        return buckets[:skipped] << identity(record) if equivalent?(existing, attributes)

        buckets[:conflicted] << identity(record).merge(reason: "portable_id already exists")
        raise Rollback, "portable_id already exists" if context.conflict_policy == :fail
        return unless context.conflict_policy == :overwrite

        existing.assign_attributes(attributes)
        context.dry_run ? validate!(existing) : existing.save!
        buckets[:transformed] << identity(record).merge(changes: [ "overwritten", *transformations ])
      else
        entry = Entry.new(attributes.merge(user: context.user, portable_id: record.fetch("portable_id")))
        context.dry_run ? validate!(entry) : entry.save!
        buckets[:created] << identity(record)
        buckets[:transformed] << identity(record).merge(changes: transformations) if transformations.any?
      end
    end

    def attributes_for(record)
      validate_supported_values!(record)
      metadata = native_metadata(record)
      repository = resolve_repository(record["repository"])
      visibility = record.fetch("visibility")
      transformations = []
      published = visibility == "repository"
      if published && record["scope"] != "repository"
        published = false
        visibility = "private"
        transformations << "visibility reduced to private"
      end

      [ {
        kind: record.fetch("kind"), scope: record.fetch("scope"), scope_id: repository&.id,
        content: record.fetch("content"), published:, visibility:, confidence: record["confidence"],
        source_type: record.dig("provenance", "source_type"), author: metadata["author"],
        last_verified_at: metadata["last_verified_at"], expires_at: metadata["expires_at"],
        created_at: record.fetch("created_at"), updated_at: record.fetch("updated_at")
      }, transformations ]
    end

    def validate_supported_values!(record)
      raise ArgumentError, "unsupported memory kind #{record['kind'].inspect}" unless Entry::KIND.include?(record["kind"])
      raise ArgumentError, "unsupported memory scope #{record['scope'].inspect}" unless Entry::TOOL_SCOPES.include?(record["scope"])
      raise ArgumentError, "unsupported memory visibility #{record['visibility'].inspect}" unless %w[private repository].include?(record["visibility"])
      source_type = record.dig("provenance", "source_type")
      raise ArgumentError, "unsupported memory source type #{source_type.inspect}" if source_type && !Entry::SOURCE_TYPES.include?(source_type)
    end

    def native_metadata(record)
      metadata = record.fetch("provider_metadata", {}).fetch(NATIVE_METADATA, {})
      unknown = metadata.keys - METADATA_FIELDS
      raise ArgumentError, "unsupported #{NATIVE_METADATA} metadata: #{unknown.join(', ')}" if unknown.any?
      author = metadata["author"]
      raise ArgumentError, "invalid memory author #{author.inspect}" if author && !Entry::AUTHORS.include?(author)
      %w[last_verified_at expires_at].each do |field|
        Time.iso8601(metadata[field]) if metadata[field]
      end
      metadata
    rescue ArgumentError => error
      raise ArgumentError, "malformed #{NATIVE_METADATA} metadata: #{error.message}"
    end

    def resolve_repository(reference)
      return unless reference

      repository = context.user.repositories.where("LOWER(owner) = ? AND LOWER(name) = ?",
        reference.fetch("owner").downcase, reference.fetch("name").downcase).first
      return repository if repository

      raise ActiveRecord::RecordNotFound,
        "repository #{reference.fetch('owner')}/#{reference.fetch('name')} is not owned by the importing user"
    end

    def equivalent?(entry, attributes)
      attributes.except(:created_at, :updated_at).all? do |name, value|
        current = name == :visibility ? entry.visibility.presence || (entry.published? ? "repository" : "private") : entry.public_send(name)
        current.to_s == value.to_s
      end
    end

    def fail_import(error)
      buckets[:created].clear
      buckets[:transformed].clear
      buckets[:conflicted].clear unless error.is_a?(Rollback)
      return if error.is_a?(Rollback) && buckets[:conflicted].any?

      buckets[:failed] << { portable_id: @current_record&.fetch("portable_id", nil), error: error.message }
    end

    def validate!(entry)
      raise ActiveRecord::RecordInvalid, entry unless entry.valid?
    end

    def identity(record) = { portable_id: record.fetch("portable_id") }

    def result
      Syrus::Host::MemoryBackup::ImportResult.new(dry_run: context.dry_run, **buckets)
    end
  end
end
