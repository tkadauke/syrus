module DesignDocs
  class DocumentActions
    KEY = "documents"
    READ = %w[preview compare preferences discuss export].freeze
    WRITE = %w[edit comment suggest].freeze

    def self.discover(context)
      new(context).discover
    end

    def self.lookup(key, query, context)
      new(context).lookup(key, query)
    end

    def self.access_version(user)
      return "admin" if user.admin?

      [ DesignDocCollaborator.where(user: user).cache_key_with_version,
        DesignDocRepository.all.cache_key_with_version,
        DesignDoc.publicly_visible.cache_key_with_version ].join("/")
    end

    def self.sections(doc)
      MarkdownBlocks.heading_sections(AnchorMarkers.strip(doc.markdown))
    end

    def self.revision(doc)
      "#{doc.current_version&.version_number}-#{doc.canonical_revision}"
    end

    def self.record_revision(record)
      record.updated_at.utc.iso8601(6)
    end

    def initialize(context)
      @context = context
      @scope = DesignDocPolicy::Scope.new(context.user, DesignDoc).resolve
    end

    def discover
      return {} unless DesignDocs.enabled? && !context.cancelled?

      rows = { "new" => true }

      unless current
        rows.merge!(READ.index_with(true)) if scope.exists?
        rows.merge!(WRITE.index_with(true)) if writable.exists?
        return rows
      end
      return rows unless doc

      rows.merge!(READ.index_with(true))
      rows["compare"] = I18n.t("design_docs.errors.history") unless doc.versions.offset(1).exists?
      policy = DesignDocPolicy.new(context.user, doc)
      rows.merge!(WRITE.index_with(true)) if policy.suggest?
      if policy.review?
        rows["resolve"] = true if available?(threads, "design_doc_thread")
        rows.merge!("accept" => true, "reject" => true) if available?(suggestions, "design_doc_suggestion")
      end
      section_status = self.class.sections(doc).any? ? true : I18n.t("design_docs.errors.heading")
      rows.merge("copy" => section_status, "jobs" => section_status)
    end

    def lookup(key, query)
      return [] if context.cancelled?
      return documents(key, query) unless current
      return [] unless doc

      pickers = {
        "resolve" => -> { open_threads(query) },
        "accept" => -> { pending(query) },
        "reject" => -> { pending(query) },
        "copy" => -> { sections(query) },
        "jobs" => -> { sections(query) }
      }
      pickers[key]&.call || []
    end

    private

    attr_reader :context, :scope

    def current
      context.current if context.current&.fetch(:type) == "design_doc"
    end

    def doc
      @doc ||= scope.find_by(id: current[:id])&.then do |record|
        record if record.id.to_s == current[:id] && self.class.revision(record) == current[:revision]
      end
    end

    def available?(relation, type)
      focus = context.focus
      return relation.exists? unless focus && focus[:type] == type

      record = relation.find_by(id: focus[:id].split(":").last)
      record && focus[:id] == "#{doc.id}:#{record.id}" &&
        focus[:revision] == "#{current[:revision]}:#{self.class.record_revision(record)}"
    end

    def writable
      scope.where.not(state: "archived")
    end

    def documents(key, query)
      relation = WRITE.include?(key) ? writable : scope
      if key == "compare"
        relation = relation.where(id: DesignDocVersion.group(:design_doc_id).having("COUNT(*) > 1").select(:design_doc_id))
      end
      relation = relation.where("design_docs.title LIKE ? ESCAPE '!'", pattern(query))
        .or(relation.where(id: DocRef.parse(query)))
      relation.includes(:current_version, :repositories, :collaborator_users).newest_first.limit(context.limit).map do |record|
        break [] if context.cancelled?

        { type: "design_doc", id: record.id.to_s, revision: self.class.revision(record), label: record.display_name.truncate(256) }
      end
    end

    def threads
      doc.threads.where(state: "open")
    end

    def suggestions
      doc.suggestions.where(state: "pending")
    end

    def pattern(query)
      "%#{DesignDoc.sanitize_sql_like(query, "!")}%"
    end

    def pending(query)
      records(suggestions, query, "suggestion", -> {
        suggestions.where("change_summary LIKE ? ESCAPE '!' OR proposed_markdown LIKE ? ESCAPE '!'", pattern(query), pattern(query))
      }) { |r| r.change_summary.presence || r.proposed_markdown_value }
    end

    def open_threads(query)
      records(threads.includes(:comments), query, "thread", -> {
        threads.includes(:comments).where(id: DesignDocComment.where("body LIKE ? ESCAPE '!'", pattern(query)).select(:design_doc_thread_id))
      }) { |r| r.comments.first&.body }
    end

    def records(relation, query, type, search)
      if query.match?(/\A#?\d+\z/)
        relation = relation.where(id: query.delete_prefix("#"))
      elsif query.present?
        relation = search.call
      end

      relation.order(id: :desc).limit(context.limit).filter_map do |record|
        label = "#{doc.display_id} · ##{record.id} #{yield(record)}".squish

        { type: "design_doc_#{type}", id: "#{doc.id}:#{record.id}",
          revision: "#{current[:revision]}:#{self.class.record_revision(record)}", label: label.truncate(256) }
      end
    end

    def sections(query)
      self.class.sections(doc).filter_map do |section|
        next unless section.text.downcase.include?(query.downcase)

        { type: "design_doc_section", id: "#{doc.id}:#{section.start_offset}", revision: current[:revision],
          label: "#{doc.display_id} · #{section.start_offset} · #{section.text}".truncate(256) }
      end.first(context.limit)
    end
  end
end
