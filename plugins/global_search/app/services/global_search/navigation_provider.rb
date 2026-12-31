module GlobalSearch
  class NavigationProvider
    include Syrus::Host::Navigation

    TYPES = { "jobs" => "job", "epics" => "epic", "chats" => "chat" }.freeze
    RESULTS = Syrus::Host::Navigation.page("global_search.results")

    def self.navigation
      { key: "index", owns: [ "page:global_search.results" ], categories: TYPES.keys,
        minQueryLength: 2, routes: [ "/search" ], queryRoute: "/search" }
    end

    def self.search(query, context)
      query = query.strip
      return [] if context.cancelled? || !query.length.between?(2, 256)

      all = context.category == "all"
      types = all ? Query.types : Array(TYPES[context.category])
      return [] if types.empty?

      hits = Query.new(user: context.user).results(query, types, context.limit) do |source, row, result|
        return [] if context.cancelled?

        identity = if source.respond_to?(:navigation_hit)
          source.navigation_hit(row, result)
        else
          { id: Syrus::Host::Navigation.indexed_id(source, row, canonical_slug: result[:slug]) }
        end
        identity.merge(matchKind: row[:priority].negative? ? "exact" : "content",
          excerptParts: excerpt_parts(result[:snippet]))
      end
      hits.uniq! { |hit| hit[:id] }
      return hits unless all && (context.limit > 1 || hits.empty?)

      hits.first(context.limit - 1) << { id: RESULTS, viewAll: true }
    end

    # The index discovers other owners' records. Only the advanced search
    # page belongs to this provider. The query is transient discovery data.
    def self.resolve(ids, context)
      return [] if context.cancelled? || context.category != "all" || !ids.first(context.limit).include?(RESULTS)

      [ { id: RESULTS, category: "all", url: "/search", title: I18n.t("global_search.navigation.view_all"),
          breadcrumbs: [ I18n.t("global_search.navigation.parent") ] } ]
    end

    def self.excerpt_parts(snippet)
      fragment = Nokogiri::HTML5.fragment(snippet.to_s.first(4096), max_tree_depth: 64)
      fragment.css("script, style, template, iframe, object, svg, math").remove
      remaining = 320
      parts = []
      fragment.xpath(".//text()").each do |node|
        break if remaining.zero? || parts.size >= 64

        text = node.text.first(remaining)
        next if text.empty?

        parts << { text: text, highlight: node.ancestors.any? { |parent| parent.name == "mark" } }
        remaining -= text.length
      end
      parts
    rescue ArgumentError
      []
    end
    private_class_method :excerpt_parts
  end
end
