module Navigation
  # An adapter may resolve records contributed to its own hosted source
  # point. Derive ownership from the contributor, never from an index row.
  class IndexedOwner
    def self.entries(adapter, sources)
      return [] if sources.empty?

      host = Syrus::PluginRegistry.plugin_name_for(adapter)
      return [] unless host

      contributors = Syrus::PluginRegistry.providers_with_owner_for("#{host}:source")
      slugs = Syrus::PluginRegistry.providers_for(:slug_type).group_by { |type| Syrus::PluginRegistry.plugin_name_for(type) }
      contributors.filter_map do |plugin, source|
        next unless sources.include?(source)
        next unless Catalog::PART.match?(source.search_type.to_s)

        new(adapter, source, plugin).entry(slugs.fetch(plugin, []))
      end
    end

    def initialize(adapter, source, plugin)
      @adapter = adapter
      @source = source
      @plugin = plugin
    end

    def entry(slugs)
      name = "#{@plugin}.#{@source.search_type}"
      namespaces = [ "entity:#{name}", *slugs.map { |type| "slug:#{type.prefix}" } ]
      routes = slugs.map { |type| type.client_path(":id") }.select { |route| Target.safe_template?(route) }
      descriptor = { id: "#{@plugin}.indexed.#{@source.search_type}", plugin: @plugin, owns: namespaces,
        routes:, indexed: true, resolveOnly: true, categories: [], minQueryLength: 0, order: 0 }
      Catalog::Entry.new(provider: self, descriptor:, namespaces:, routes:, pattern: nil, access_version: nil)
    end

    def resolve(ids, context)
      rows = @adapter.resolve_indexed(@source, ids, context)
      # Repository tabs depend on the current user and repository. Check
      # actual contributions once per repository inside the dispatch budget.
      selections = rows.filter_map { |row| self.class.selection(row) }
      return rows if selections.empty?

      repositories = Repository.accessible_to(context.user).where(id: selections.map(&:first)).index_by(&:id)
      providers = Syrus::Plugin::Surface.contributions(:repo_page_tabs).select do |provider|
        Syrus::PluginRegistry.plugin_name_for(provider) == @plugin
      end
      tabs = {}
      rows.select do |row|
        selection = self.class.selection(row)
        next true unless selection

        repo_id, path = selection
        repository = repositories[repo_id]
        next false unless repository

        tabs[repo_id] ||= providers.flat_map do |provider|
          Repositories::PluginRepoTabsPayload.tabs_from_provider(provider, repository:, user: context.user).flat_map { |tab| tab[:paths] }
        end
        tabs[repo_id].include?(path)
      end
    end

    def self.selection(row)
      match = %r{\A(/repositories/([1-9]\d{0,18})/plugin/[\w.-]+)\?[a-z][a-z0-9_]*_id=([1-9]\d{0,18})\z}.match(row[:url].to_s)
      return unless match && row[:id].start_with?("entity:") && row[:id].end_with?(":#{match[3]}")

      [ match[2].to_i, match[1] ]
    end
  end
end
