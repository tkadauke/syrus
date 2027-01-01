module Navigation
  # An adapter may resolve records contributed to its own hosted source
  # point. Derive ownership from the contributor, never from an index row.
  class IndexedOwner
    def self.entries(adapter, sources)
      return [] if sources.empty?

      host = Syrus::PluginRegistry.plugin_name_for(adapter)
      return [] unless host

      contributors = Syrus::PluginRegistry.providers_with_owner_for("#{host}:source")
      contributors.filter_map do |plugin, source|
        next unless sources.include?(source)
        next unless Catalog::PART.match?(source.search_type.to_s)

        # The hosted point already checked contributor enablement and health.
        # Unrelated declarations must not consume the adapter's metadata budget.
        manifest = Syrus::PluginRegistry.registered_manifest(plugin)
        next unless manifest

        slugs = Syrus::PluginRegistry.manifest_providers_for(manifest, :slug_type)
        sidebars = Syrus::PluginRegistry.manifest_providers_for(manifest, :sidebar_page)
        new(adapter, source, plugin).entry(slugs, sidebars)
      end
    end

    def initialize(adapter, source, plugin)
      @adapter = adapter
      @source = source
      @plugin = plugin
    end

    def entry(slugs, sidebars)
      name = "#{@plugin}.#{@source.search_type}"
      namespaces = [ "entity:#{name}", *slugs.map { |type| "slug:#{type.prefix}" } ]
      routes = slugs.map { |type| type.client_path(":id") }.select { |route| Target.safe_template?(route) }
      @details = sidebars.flat_map { |provider| sidebar_details(provider) }
      routes |= @details.map(&:first)
      descriptor = { id: "#{@plugin}.indexed.#{@source.search_type}", plugin: @plugin, owns: namespaces,
        routes:, indexed: true, resolveOnly: true, categories: [], minQueryLength: 0, order: 0 }
      if @source.respond_to?(:navigation_selector)
        selector = @source.navigation_selector
        if selector.is_a?(Hash) && /\A[\w-]{1,80}\z/.match?(selector[:tab].to_s) &&
            /\A[a-z][a-z0-9_]{0,39}_id\z/.match?(selector[:param].to_s) && selector[:param].to_s != "smart_folder_id"
          descriptor[:recordSelector] = { tab: selector[:tab].to_s, param: selector[:param].to_s }
        end
      end
      Catalog::Entry.new(provider: self, descriptor:, namespaces:, routes:, pattern: nil, access_version: nil)
    end

    def resolve(ids, context)
      rows = @adapter.resolve_indexed(@source, ids, context) do |id|
        yield(@adapter, @source, id) if block_given?
      end
      rows = rows.select { |row| allowed_detail?(row[:url]) }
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

    private

    def sidebar_details(provider)
      Syrus::PluginInvocation.value(Syrus::PluginInvocation.call(
        extension_point: :sidebar_page, provider:, operation: :sidebar_pages, on_decline: []
      ) do
        Array(provider.sidebar_pages).flat_map do |page|
          next [] unless page[:component].to_s.start_with?("#{@plugin}/")

          Array(page[:paths].presence || page[:path]).filter_map do |path|
            next unless Target.safe_template?(path) && path.split("/").include?(":id")

            [ path, page[:authorize_path] ]
          end
        end
      end)
    end

    def allowed_detail?(url)
      return false unless Target.safe_path?(url)

      requested = url.split("?").first.delete_suffix("/")
      route = PluginRouteResolver.guarded_sidebar_route(requested)
      return false if route && (!route.enabled || route.plugin_name != @plugin)

      matches = @details.select { |path, _| Target.authorized_route?(url, [ path ]) }
      return !route if matches.empty?

      matches.any? do |path, authorize|
        next false if route && (path != route.path || !authorize)

        # A static sibling such as /notes/new is not a record.
        segments = requested.split("/")
        next false unless path.split("/").each_with_index.all? do |part, index|
          part != ":id" || /\A(?:#{PluginRouteResolver::ID_SEGMENT_SOURCE})\z/.match?(segments[index])
        end

        authorize.nil? || authorize.call(requested)
      end
    end
  end
end
