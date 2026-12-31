module Monitors
  class NavigationProvider
    include Syrus::Host::Navigation

    MATCH_KINDS = %w[exact prefix fuzzy].freeze

    Source = Data.define(:kind, :model, :path, :parent) do
      def namespace = "entity:monitors.#{kind}"
      def identity(id) = Syrus::Host::Navigation.entity("monitors.#{kind}", id)

      def search(term, limit)
        pattern = model.sanitize_sql_like(term, "!")
        name = model.arel_table[:name].lower
        rank = Arel::Nodes::Case.new.when(name.eq(term)).then(0)
          .when(name.matches("#{pattern}%", "!")).then(1).else(2)

        model.where(name.matches("%#{pattern}%", "!")).order(rank, :name, :id).limit(limit)
          .pluck(:id, rank).map do |id, score|
            { id: identity(id), matchKind: MATCH_KINDS.fetch(score) }
          end
      end

      def resolve(ids)
        numbers = ids.filter_map { |id| id[/\A#{Regexp.escape(namespace)}:([1-9]\d{0,18})\z/, 1] }
        return [] if numbers.empty?

        labels = I18n.t("monitors.navigation")
        breadcrumbs = [ labels.fetch(:root) ]
        breadcrumbs << labels.fetch(parent) if parent
        model.where(id: numbers).pluck(:id, :name).map do |id, name|
          { id: identity(id), title: name, url: "#{path}/#{id}", category: "all",
            subtitle: labels.fetch(kind), breadcrumbs: breadcrumbs, icon: "activity" }
        end
      end
    end

    SOURCES = [
      Source.new(:monitor, Monitor, "/monitors", nil),
      Source.new(:target, Target, "/monitors/targets", :targets),
      Source.new(:module, SharedModule, "/monitors/modules", :modules)
    ].freeze

    def self.navigation
      { key: "records", owns: SOURCES.map(&:namespace), minQueryLength: 1,
        routes: SOURCES.map { |source| "#{source.path}/:id" } }
    end

    # All three read endpoints are instance-wide. A target's optional
    # repository determines where fixes are filed, not who may read it.
    def self.available?(user) = user.present? && Monitors.enabled?

    def self.search(query, context)
      return [] unless available?(context.user) && context.category == "all" && query.present?

      term = query.strip.downcase
      hits = SOURCES.flat_map do |source|
        return [] if context.cancelled?
        source.search(term, context.limit)
      end
      hits.sort_by { |hit| MATCH_KINDS.index(hit[:matchKind]) }.first(context.limit)
    end

    def self.resolve(ids, context)
      return [] unless available?(context.user) && context.category == "all"

      batch = ids.first(context.limit).grep(String)
      SOURCES.flat_map do |source|
        return [] if context.cancelled?
        source.resolve(batch)
      end
    end
  end
end
