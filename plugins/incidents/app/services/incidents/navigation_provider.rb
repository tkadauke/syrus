module Incidents
  class NavigationProvider
    def self.navigation
      { key: "records", owns: %w[slug:INC], routes: [ "/incidents/:id" ], minQueryLength: 2 }
    end

    def self.search(query, context)
      term = query.strip.downcase
      return [] if term.length < 2 || context.cancelled?

      number = term[/\Ainc[- ]?([1-9]\d{0,18})\z/, 1]
      candidates(term, number, context).filter_map do |id, raw_title|
        text = SharedText.redact(raw_title).downcase
        next unless id.to_s == number || text.include?(term)

        kind = if id.to_s == number || text == term
          "exact"
        elsif text.start_with?(term)
          "prefix"
        else
          "fuzzy"
        end
        { id: Syrus::Host::Navigation.slug("INC", id), matchKind: kind }
      end
    end

    def self.resolve(ids, context)
      return [] if context.cancelled?

      numbers = ids.first(context.limit).filter_map { |id| id[/\Aslug:INC:([1-9]\d{0,18})\z/, 1] }
      records = visible(context).where(id: numbers).select(:id, :title, :level).to_a
      states = Incident.decision_states(records)
      records.map do |record|
        { id: Syrus::Host::Navigation.slug("INC", record.id), category: "all",
          title: SharedText.redact(record.title), slug: record.display_id, url: SlugType.web_path(record),
          breadcrumbs: [ I18n.t("incidents.title") ], icon: "document", subtitle: record.level,
          status: I18n.t("incidents.status.#{states.fetch(record.id)}") }
      end
    end

    def self.candidates(term, number, context)
      Incident.with_connection do |connection|
        scope = visible(context)
        title = lowercase_title(connection)
        literal = Incident.sanitize_sql_like(term, "!")
        matches = scope.where(title.matches("%#{literal}%", "!"))
        if number
          matches = matches.or(scope.where(id: number)).order(Incident.arel_table[:id].eq(number).desc)
        end

        matches.order(title.eq(term).desc, title.matches("#{literal}%", "!").desc, id: :desc)
          .limit(context.limit).pluck(:id, :title)
      end
    end

    def self.lowercase_title(connection)
      title = Incident.arel_table[:title]
      return title.lower unless connection.adapter_name == "SQLite"

      # SQLite's LOWER only handles ASCII. Register once per connection so
      # filtering and ranking use Ruby's downcase before applying the limit.
      db = connection.raw_connection
      unless db.get_first_value("SELECT 1 FROM pragma_function_list WHERE name = 'incidents_lower'")
        db.define_function("incidents_lower") { |value| value&.downcase }
      end
      Arel::Nodes::NamedFunction.new("incidents_lower", [ title ])
    end

    def self.visible(context)
      Policy.new(context.user).scope(repository_ids: context.repository_ids)
    end
    private_class_method :candidates, :lowercase_title, :visible
  end
end
