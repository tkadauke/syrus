module Navigation
  module Titles
    class Base
      include Syrus::Host::Navigation

      MATCHES = %w[exact prefix fuzzy].freeze

      class << self
        def navigation
          { key:, categories: [ category ], owns: [ namespace ], routes: [ "/#{key}/:id" ] }
        end

        def search(query, context)
          return [] if context.cancelled? || Current.delegated_repository_ids

          query = query.strip.downcase
          return [] if query.empty? && context.category == "all"

          scope = visible(context)
          table = scope.arel_table
          projection = [ table[number] ]
          if query.present?
            partial, rank = match_expression(names(table), query)
            projection << rank.as("match_rank")
            scope = scope.where(partial).order(:match_rank)
          end
          if context.repository_id
            scope = scope.order(Arel::Nodes::Case.new.when(current_repository(table, context.repository_id)).then(0).else(1))
          end
          scope.order(table[:updated_at].desc, table[number].asc).limit(context.limit).pluck(*projection).map do |id, rank|
            { id: identity(id), matchKind: rank && MATCHES.fetch(rank.to_i) }.compact
          end
        end

        def resolve(ids, context)
          return [] if context.cancelled? || Current.delegated_repository_ids

          pattern = /\A#{Regexp.escape(namespace)}:([1-9]\d{0,18})\z/
          numbers = ids.first(context.limit).filter_map { |id| id[pattern, 1] }
          return [] if numbers.empty?

          rows = visible(context).where(number => numbers).select(*columns).limit(context.limit).to_a
          parents = repositories_for(rows, context)
          rows.map { |row| target(row, parents[row.id]) }
        end

        private

        # Rank in SQL before LIMIT so newer partial hits cannot crowd out exact names.
        def match_expression(names, query)
          fields = names.map { |field| Arel::Nodes::NamedFunction.new("LOWER", [ field ]) }
          escaped = ActiveRecord::Base.sanitize_sql_like(query, "!")
          exact = fields.map { |field| field.eq(query) }.reduce(:or)
          prefix = fields.map { |field| field.matches("#{escaped}%", "!") }.reduce(:or)
          partial = fields.map { |field| field.matches("%#{escaped}%", "!") }.reduce(:or)
          [ partial, Arel::Nodes::Case.new.when(exact).then(0).when(prefix).then(1).else(2) ]
        end

        def target(row, parent)
          slug = display_slug(row)
          id = identity(row[number])
          repository_key = Syrus::Host::Navigation.repository(parent.id) if parent
          label = I18n.t!("services.navigation.#{key}")
          title = row[title_column].presence || slug
          {
            id:, category:, title:, slug:, url: url(row),
            parentId: (repository_key unless repository_key == id),
            status: I18n.t!("services.navigation.states.#{state(row)}"), subtitle: label,
            repositoryId: parent&.id, repository: parent&.slug,
            breadcrumbs: [ parent&.slug, label ].compact,
            aliases: aliases(slug, title, parent)
          }.compact
        end

        def aliases(slug, title, parent)
          [ slug, parent && "#{parent.slug} #{title}" ].compact
        end

        def repositories(context)
          scope = Repository.accessible_to(context.user).where(id: context.repository_ids)
          Syrus::Plugin::Policy.filter_repositories(scope, user: context.user)
        end

        def repositories_for(rows, context)
          ids = repository_ids(rows)
          return {} if ids.values.compact.empty?

          parents = repositories(context).where(id: ids.values).select(:id, :owner, :name).index_by(&:id)
          ids.transform_values { |id| parents[id] }
        end

        def repository_ids(rows) = rows.to_h { |row| [ row.id, row.repository_id ] }
        def current_repository(table, id) = table[:repository_id].eq(id)
        def number = :id
        def title_column = :title
        def names(table) = [ table[title_column] ]
        def columns = [ :id, number, title_column, :state, :repository_id ].uniq
        def state(row) = row.state
        def category = key
        def namespace = "slug:#{type.prefix}"
        def identity(id) = Syrus::Host::Navigation.slug(type.prefix, id)
        def display_slug(row) = type.canonical_slug(row[number])
        def url(row) = type.web_path(row)
      end
    end

    class Jobs < Base
      def self.key = "jobs"
      def self.type = SlugRefs::Types::Job
      def self.title_column = :issue_title
      def self.visible(context) = Job.visible_to(context.user)
    end

    class Epics < Base
      def self.key = "epics"
      def self.type = SlugRefs::Types::Epic
      def self.number = :number

      # Epic initializes this field even on partial record loads.
      def self.columns = super + [ :pending_epic_dependency_refs ]
      def self.visible(context) = Epic.accessible_to(context.user)
    end

    class Chats < Base
      def self.key = "chats"
      def self.type = SlugRefs::Types::Chat

      # A later attachment supersedes earlier repositories for both ranking and display.
      def self.latest_repository_id(table)
        ChatAttachment.where(attachable_type: "Repository")
          .where(ChatAttachment.arel_table[:chat_session_id].eq(table[:id]))
          .order(attached_at: :desc, id: :desc).limit(1).select(:attachable_id).arel
      end

      def self.columns
        [ :id, :title, :turn_in_flight, latest_repository_id(ChatSession.arel_table).as("navigation_repository_id") ]
      end

      def self.state(row) = row.turn_in_flight ? "running" : "active"

      def self.visible(context)
        context.user.accessible_chat_sessions.active.where(chat_participants: { hidden_at: nil })
      end

      def self.current_repository(table, id)
        Arel::Nodes::Grouping.new(latest_repository_id(table).ast).eq(id)
      end

      def self.repository_ids(rows)
        rows.to_h { |row| [ row.id, row.navigation_repository_id ] }
      end
    end

    class Repositories < Base
      def self.key = "repositories"
      def self.category = "navigation"
      def self.navigation = super.merge(minQueryLength: 1)
      def self.namespace = "repository"
      def self.identity(id) = Syrus::Host::Navigation.repository(id)
      def self.visible(context) = repositories(context)
      def self.title_column = :name
      def self.columns = %i[id owner name archived_at]
      def self.display_slug(row) = row.slug

      def self.target(row, parent)
        super.merge(title: row.slug, aliases: [ row.name ], icon: "repository",
          description: I18n.t("navigation.contexts.repository.overview.description"),
          parentId: Syrus::Host::Navigation.page("core.repositories"), scope: "repository.#{row.id}",
          breadcrumbs: [ I18n.t("navigation.pages.repositories.title") ])
      end

      def self.url(row) = "/repositories/#{row.id}"
      def self.state(row) = row.archived? ? "archived" : "active"
      def self.repositories_for(rows, _) = rows.index_by(&:id)
      def self.current_repository(table, id) = table[:id].eq(id)

      def self.names(table)
        [ table[:name], table[:owner].concat(Arel::Nodes.build_quoted("/")).concat(table[:name]) ]
      end
    end

    def self.register!
      [ Jobs, Epics, Chats, Repositories ].each do |provider|
        Syrus::PluginRegistry.register_direct(:navigation_provider, provider)
      end
    end
  end
end
