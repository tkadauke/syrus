module Incidents
  class Research
    TEXT = { type: "string", minLength: 1, maxLength: 512 }.freeze
    PAGE = { offset: { type: "integer", minimum: 0 }, limit: { type: "integer", minimum: 1, maximum: 50 },
      repository_id: { type: "integer" } }.freeze
    LINKS = { path: TEXT, component: TEXT, work: TEXT.merge(description: "Linked reference such as JOB-123 or workflow-123") }.freeze
    FILTERS = PAGE.merge(LINKS).merge(
      level: { type: "string", enum: SearchFilter::Level.values }, state: { type: "string", enum: SearchFilter::State.values },
      responder: TEXT.merge(description: "user-ID or coworker-ID"), recurring: { type: "boolean" }, open_follow_up: { type: "boolean" },
      created_after: TEXT.merge(format: "date-time"), created_before: TEXT.merge(format: "date-time")
    ).freeze
    TOOLS = {
      "list_incidents" => [ :list, FILTERS, [], "List visible incidents newest first. Combine filters and pass next_offset as offset." ],
      "search_incidents" => [ :list, FILTERS.merge(query: TEXT), %w[query],
        "Search by exact INC reference or ranked text. Quote phrases. Use next_offset for more and read_incident for detail." ],
      "read_incident" => [ :read, { incident: TEXT }, %w[incident],
        "Read a shared report by INC reference or slug. Use read_incident_timeline for events and read_incident_review for full reviews." ],
      "find_related_incidents" => [ :related, PAGE.merge(LINKS).merge(query: TEXT), [],
        "Before filing, planning, implementing or reviewing, supply symptoms (query), path, component or work. Recheck changed paths. Distinguish active reports from signed lessons. Pass next_offset for more." ]
    }.freeze

    def initialize(agent)
      delegated = Syrus::Host::Current.delegated_repository_ids
      @policy = Policy.new(agent.user, delegated_repository_ids: delegated ? agent.ids & delegated : agent.ids)
      @facts = SearchFacts.new(agent.user, @policy, delegated: true)
    end

    def call(name, args)
      method, fields, required = TOOLS.fetch(name)
      raise Decisions::Invalid unless (required - args.keys.map(&:to_s)).empty?
      args.each do |key, value|
        spec = fields.fetch(key)
        valid = { "string" => value.is_a?(String) && value.present? && value.size <= 512,
          "integer" => value.is_a?(Integer) && value.between?(spec.fetch(:minimum, 1), spec.fetch(:maximum, 2**31 - 1)),
          "boolean" => [ true, false ].include?(value) }
        raise Decisions::Invalid unless valid.fetch(spec[:type]) && (!spec[:enum] || spec[:enum].include?(value))
        Time.zone.rfc3339(value) if spec[:format] == "date-time"
      end
      send(method, **args)
    rescue ArgumentError
      raise Decisions::Invalid
    end

    private

    def read(incident:)
      record = @policy.find!(incident)
      destination = @policy.canonical_for(record) if record.merged_into_id
      { incident: summary(record).merge(intake: SharedText.fields(record.intake), impact: SharedText.redact(record.impact),
        objective: SharedText.redact(record.objective), repositories: @policy.repositories_for(record).map { |repo| { id: repo.id, slug: repo.slug } },
        response: ResponseHistory.new(record).payload.slice(:state, :fields, :intervals, :peak_level),
        canonical: destination&.display_id, signed_review: SearchFacts.lessons([ record.id ])[record.id]&.first) }
    end

    def summary(record)
      { display_id: record.display_id, title: SharedText.redact(record.title), level: record.level,
        slug: record.slug, web_path: record.web_path, created_at: record.created_at.iso8601 }
    end

    def page(repository_id, offset, limit)
      scope = repository_id ? @policy.for_repository(repository_id) : @policy.scope
      rows = yield scope, limit + 1
      { incidents: rows.take(limit), next_offset: (offset + limit if rows.size > limit) }
    end

    def list(repository_id: nil, offset: 0, limit: 10, **filters)
      chips = filters.map do |name, value|
        field, op = { query: %w[search contains], created_after: %w[created_at after],
          created_before: %w[created_at before] }.fetch(name) { [ name.to_s, LINKS.key?(name) ? "contains" : "is" ] }
        { "field" => field, "op" => op, "value" => value.to_s }
      end
      filter = SearchFilter.new({ "and" => chips }, user: @facts.viewer, facts: @facts)
      page(repository_id, offset, limit) do |scope, size|
        rows = filter.page(scope, offset, size)
        states = SearchFacts.states(rows.map(&:first))
        rows.map do |record, match|
          summary(record).merge(state: states[record.id], snippet: match[:snippet], reason: match[:reason],
            signed: match[:signed] || match[:reason] == "signed_lesson", web_path: match[:path] || record.web_path)
        end
      end
    end

    def related(repository_id: nil, offset: 0, limit: 10, **criteria)
      raise Decisions::Invalid if criteria.empty?

      page(repository_id, offset, limit) do |scope, size|
        RelatedIncidents.new(@facts, **criteria).page(scope, offset: offset, limit: size)
      end
    end
  end
end
