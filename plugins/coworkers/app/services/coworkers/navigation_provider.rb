module Coworkers
  module NavigationProvider
    TYPE = "coworkers.coworker".freeze
    MATCH_KINDS = %w[exact prefix fuzzy].freeze

    module_function

    def navigation
      { key: "profiles", owns: [ "entity:#{TYPE}" ], routes: [ "/coworkers/:id" ], minQueryLength: 1 }
    end

    def search(query, context)
      typed = query.strip.downcase
      term = typed.delete_prefix("@")
      return [] if term.blank? || context.cancelled?

      Coworker.with_connection do |connection|
        table = Coworker.arel_table
        fields = [ table[:handle] ]
        fields << lowercase_name(connection, table[:name]) unless typed.start_with?("@")
        ranked_matches(fields, term, context)
      end
    end

    def lowercase_name(connection, column)
      return column.lower unless connection.adapter_name == "SQLite"

      # SQLite LOWER only folds ASCII. Register once per connection because
      # sqlite3 retains every registered callback for the connection's lifetime.
      db = connection.raw_connection
      unless db.get_first_value("SELECT 1 FROM pragma_function_list WHERE name = 'coworkers_lower'")
        db.define_function("coworkers_lower") { |name| name&.downcase }
      end
      Arel::Nodes::NamedFunction.new("coworkers_lower", [ column ])
    end
    private_class_method :lowercase_name

    def ranked_matches(fields, term, context)
      escaped = Coworker.sanitize_sql_like(term, "!")
      exact = fields.map { |field| field.eq(term) }.reduce(:or)
      prefix = fields.map { |field| field.matches("#{escaped}%", "!") }.reduce(:or)
      partial = fields.map { |field| field.matches("%#{escaped}%", "!") }.reduce(:or)
      rank = Arel::Nodes::Case.new.when(exact).then(0).when(prefix).then(1).else(2)

      visible(context).where(partial).order(rank, :name, :id).limit(context.limit).pluck(:id, rank).map do |id, score|
        { id: Syrus::Host::Navigation.entity(TYPE, id), matchKind: MATCH_KINDS.fetch(score) }
      end
    end
    private_class_method :ranked_matches

    def resolve(ids, context)
      return [] if context.cancelled?

      numbers = ids.first(context.limit).filter_map { |id| id[/\Aentity:#{Regexp.escape(TYPE)}:([1-9]\d*)\z/, 1] }
      visible(context).where(id: numbers).pluck(:id, :name, :handle).map do |id, name, handle|
        { id: Syrus::Host::Navigation.entity(TYPE, id), category: "all", url: "/coworkers/#{id}",
          title: name, subtitle: "@#{handle}", icon: "team",
          parentId: Syrus::Host::Navigation.page("coworkers.index"),
          breadcrumbs: [ I18n.t("api.coworkers.navigation_parent") ] }
      end
    end

    def visible(context)
      CoworkerPolicy::Scope.new(context.user, Coworker.all).resolve
    end
    private_class_method :visible
  end
end
