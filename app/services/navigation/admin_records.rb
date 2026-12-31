module Navigation
  module AdminRecords
    MATCHES = %w[exact prefix fuzzy].freeze
    NUMBER = /\A[1-9]\d{0,18}\z/

    # The SPA shell requires an admin even when a backing API (teams)
    # also serves ordinary members. Delegated sessions cannot enter it.
    def self.available?(user) = user.admin? && Current.delegated_repository_ids.nil?

    class Records
      attr_reader :namespace, :route

      def initialize(type, path, prefix, scope, columns = [], &presentation)
        @type = "core.admin.#{type}"
        @namespace = "entity:#{@type}"
        @route = "/admin/#{path}/:id"
        @path, @prefix, @scope, @columns, @presentation = path, prefix, scope, columns, presentation
      end

      def explicit?(term) = @prefix.match?(term)

      def by_id(term, context)
        number = term[@prefix, 1] || (term if @columns.any?)
        return [] unless context.category == "all" && number && valid_id?(number)

        relation(context).where(id: number).ids.map { |id| hit(id, 0) }
      end

      def search(term, context, exact_only: false, columns: @columns)
        return [] unless context.category == "all" && columns.any?

        # Rank before LIMIT so an exact handle can't be crowded out by
        # substring matches. INSTR treats wildcard characters literally.
        fields = columns.map { |column| "LOWER(#{column})" }
        exact = fields.map { |field| "#{field} = :term" }.join(" OR ")
        scope = relation(context)
        id = scope.arel_table[:id]
        if exact_only
          return scope.where(exact, term:).order(id).limit(context.limit).ids.map { |key| hit(key, 0) }
        end

        positions = fields.map { |field| "INSTR(#{field}, :term)" }
        prefix = positions.map { |pos| "#{pos} = 1" }.join(" OR ")
        matches = positions.map { |pos| "#{pos} > 0" }.join(" OR ")
        rank = Arel.sql("CASE WHEN #{exact} THEN 0 WHEN #{prefix} THEN 1 ELSE 2 END", term:)
        scope.where(matches, term:).order(rank, id).limit(context.limit).pluck(id, rank).map do |key, priority|
          hit(key, priority)
        end
      end

      def resolve(keys, context)
        return [] unless context.category == "all"
        numbers = keys.select { |key| valid_id?(key) }
        return [] if numbers.empty?

        scope = relation(context).where(id: numbers)
        scope.pluck(scope.arel_table[:id], *@columns.map { |field| Arel.sql(field) }).map do |id, *values|
          title, subtitle = @presentation.call(id, *values)
          { id: identity(id), category: "all", title:, subtitle:, url: "/admin/#{@path}/#{id}",
            breadcrumbs: AdminRecords.breadcrumbs(@path) }
        end
      end

      private

      def valid_id?(key) = NUMBER.match?(key) && key.to_i <= 2**63 - 1
      def relation(context) = @scope.call(context.user)
      def identity(id) = Syrus::Host::Navigation.entity(@type, id)
      def hit(id, rank) = { id: identity(id), matchKind: MATCHES.fetch(rank) }
    end

    # The management page is owned by core. Like Admin::PluginsPayload#show,
    # it needs a registered manifest, regardless of runtime enablement.
    module Plugins
      def self.namespace = "entity:core.admin.plugin"
      def self.route = "/admin/plugins/:id"

      def self.installed
        Syrus::PluginRegistry.all_plugins.select { |plugin| plugin.name.match?(/\A[a-zA-Z0-9_-]{1,80}\z/) }
      end

      def self.fallback(plugin)
        plugin.display_name.presence || plugin.metadata.with_indifferent_access[:display_name].presence || plugin.name.titleize
      end

      def self.title(plugin)
        namespace, _, key = plugin.display_name_i18n_key.to_s.partition(":")
        return fallback(plugin) if namespace.blank? || key.blank?

        label = PluginFrontendAssets.localized_string(plugin, I18n.locale, namespace, key) ||
          I18n.t("#{namespace}.#{key}", default: nil, fallback: false)
        label.is_a?(String) && label.present? ? label : fallback(plugin)
      end

      def self.identity(plugin) = Syrus::Host::Navigation.entity("core.admin.plugin", plugin.name)

      def self.search(term, context, exact_only:)
        installed.filter_map do |plugin|
          labels = [ plugin.name, title(plugin), fallback(plugin) ].map(&:downcase)
          next if exact_only && !labels.include?(term)
          next unless labels.any? { |label| label.include?(term) }
          kind = if labels.include?(term)
            "exact"
          elsif labels.any? { |label| label.start_with?(term) }
            "prefix"
          else
            "fuzzy"
          end
          { id: identity(plugin), matchKind: kind }
        end.min_by(context.limit) { |hit| AdminRecords.rank(hit) }
      end

      def self.resolve(keys, _context)
        installed.filter_map do |plugin|
          next unless keys.include?(plugin.name)
          { id: identity(plugin), title: title(plugin), category: "navigation",
            url: "/admin/plugins/#{plugin.name}", breadcrumbs: AdminRecords.breadcrumbs("plugins") }
        end
      end
    end

    HANDLES = %w[handles.handle users.github_handle].freeze
    USERS = Records.new("user", "users", /\Auser[ #:-]*(\d+)\z/, ->(_) { User.left_joins(:handle_record) },
      [ "CONCAT_WS(' ', users.first_name, users.last_name)", "users.name", *HANDLES ]) do |id, profile, name, handle, github|
      label = profile.presence || name.presence
      tag = "@#{handle || github}" if handle || github
      [ label || tag || I18n.t("services.admin_navigation.user", id:), (tag if label) ]
    end

    RECORDS = [
      USERS,
      Records.new("team", "teams", /\Ateam[ #:-]*(\d+)\z/, ->(user) { TeamPolicy::Scope.new(user, Team).resolve },
        [ "teams.name" ]) { |_, name| name },
      Records.new("task", "maintenance_tasks", /\A(?:maintenance[ _-]?)?task[ #:-]*(\d+)\z/, ->(_) { MaintenanceTask.all },
        %w[title task_key definition_key]) { |id, title| [ title, "##{id}" ] },
      Records.new("process", "processes", /\A(?:process|proc)[ #:-]*(\d+)\z/, ->(_) { SpawnedProcess.all }) do |id|
        I18n.t("services.admin_navigation.process", id:)
      end
    ].freeze
    SOURCES = (RECORDS + [ Plugins ]).freeze

    def self.navigation
      { key: "admin", owns: SOURCES.map(&:namespace), routes: SOURCES.map(&:route),
        categories: [ "navigation" ], minQueryLength: 1 }
    end

    def self.breadcrumbs(path)
      [ I18n.t("services.admin_navigation.admin"), I18n.t("services.admin_navigation.#{path}") ]
    end

    def self.rank(hit) = [ MATCHES.index(hit[:matchKind]), hit[:id] ]

    def self.search(query, context)
      term = query.strip.downcase
      return [] if term.blank? || !available?(context.user) || context.cancelled?

      return [] if term == "@"
      return USERS.search(term.delete_prefix("@"), context, columns: HANDLES) if term.start_with?("@")

      # An identifier can also be a literal name. Reserve space for IDs first.
      identifiers = NUMBER.match?(term) ? RECORDS : RECORDS.select { |source| source.explicit?(term) }
      ids = identifiers.flat_map { |source| context.cancelled? ? [] : source.by_id(term, context) }
      return ids.first(context.limit) if ids.size >= context.limit

      names = SOURCES.flat_map do |source|
        context.cancelled? ? [] : source.search(term, context, exact_only: identifiers.any?)
      end.min_by(context.limit) { |hit| rank(hit) }
      (ids + names).uniq { |hit| hit[:id] }.first(context.limit)
    end

    def self.resolve(ids, context)
      return [] unless available?(context.user)

      batches = ids.first(context.limit).group_by { |id| id.rpartition(":").first }
      SOURCES.flat_map do |source|
        batch = batches[source.namespace]
        next [] unless batch && !context.cancelled?
        source.resolve(batch.map { |id| id.rpartition(":").last }, context)
      end
    end
  end
end
