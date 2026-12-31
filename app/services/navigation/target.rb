module Navigation
  module Target
    module_function

    def text(value)
      value.first(320) if value.is_a?(String) && value.valid_encoding? && value.present?
    end

    def metadata(row)
      data = row.slice(:description, :icon, :parentId, :scope, :subtitle, :slug, :status, :repository)
        .transform_values { |value| text(value) }.compact
      %i[aliases breadcrumbs].each do |field|
        data[field] = row[field].first(12).filter_map { |item| text(item) } if row[field].is_a?(Array)
      end
      data
    end

    def safe_path?(path)
      path.is_a?(String) && path.bytesize <= 1024 &&
        path.match?(%r{\A/(?!/|api(?:/|$))[a-zA-Z0-9_./~-]*(?:\?[a-zA-Z0-9_=&.~-]+)?\z}) &&
        (path.split(/[\/?]/) & %w[. ..]).empty?
    end

    def safe_slug_path?(url)
      return false unless url.is_a?(String) && url.bytesize <= 1024

      path, fragment = url.split("#", 2)
      return false unless safe_path?(path) && (!fragment || Catalog::PART.match?(fragment))

      return false if path.include?("//")

      route = path.partition("?").first.delete_suffix("/")
      return false if route.empty? || route == "/api" || route == "/s" || route.start_with?("/s/")
      # React Router redirects these legacy paths even though Rails serves the shell.
      return false if route.match?(%r{\A/(?:app-shell/)?(?:setup|repositories/[^/]+/memberships)\z}i)
      return false if route.start_with?("/admin/") && PluginRouteResolver.guarded_sidebar_route(route)

      # recognize_path skips Rack redirects and can fall through to the SPA
      # wildcard. Inspect the first matching endpoint without executing it.
      request = ActionDispatch::Request.new(Rack::MockRequest.env_for(route))
      Rails.application.reload_routes_unless_loaded
      Rails.application.routes.router.recognize(request) do |candidate, params|
        request.path_parameters = params
        next unless candidate.app.matches?(request)

        return params[:controller] == "spa" && params[:action] == "show"
      end
      false
    end

    def safe_template?(template)
      return false unless template.is_a?(String) && template.bytesize <= 1024

      # The path check rejects any colon left outside a whole placeholder.
      safe_path?(template.sub(/\?smart_folder_id=:folder_id\z/, "?smart_folder_id=1").gsub(%r{/:id(?=/|\?|\z)}, "/1"))
    end

    def authorized_route?(url, routes)
      return false unless safe_path?(url)

      path, query = url.split("?", 2)
      segments = path.split("/", -1)
      routes.any? do |template|
        route, literal_query = template.split("?", 2)
        next false unless literal_query == query || (literal_query == "smart_folder_id=:folder_id" && query&.match?(/\Asmart_folder_id=[1-9]\d*\z/))

        parts = route.split("/", -1)
        parts.size == segments.size && parts.each_with_index.all? do |part, index|
          part == ":id" ? !segments[index].empty? : part == segments[index]
        end
      end
    end

    def excerpt_parts(parts)
      return unless parts.is_a?(Array) && parts.size.between?(1, 64)

      remaining = 320
      parts.map do |part|
        return unless part.is_a?(Hash) && [ true, false ].include?(part[:highlight])
        value = part[:text]
        return unless value.is_a?(String) && value.valid_encoding? && value.length.between?(1, remaining)

        remaining -= value.length
        { text: value, highlight: part[:highlight] }
      end
    end

    def render(row, entry, context, hit, query: nil)
      return unless row.is_a?(Hash) && text(row[:title])
      if entry.provider == Slugs
        return unless safe_slug_path?(row[:url])
      else
        return unless safe_path?(row[:url])
        return unless authorized_route?(row[:url], entry.routes) || (entry.descriptor[:indexed] && IndexedOwner.selection(row))
      end
      return unless (entry.descriptor[:categories] + [ "all" ]).include?(row[:category])
      return unless context.category == "all" || row[:category] == context.category
      return if row.key?(:repositoryId) && !row[:repositoryId].nil? && !context.repository_ids.include?(row[:repositoryId])

      result = metadata(row).merge(id: row[:id], title: text(row[:title]), owner: entry.id,
        url: row[:url], category: row[:category], repositoryId: row[:repositoryId]).compact
      if hit
        result[:matchKind] = hit[:matchKind] if %w[exact prefix fuzzy content].include?(hit[:matchKind])
        result[:excerpt] = text(hit[:excerpt])
        if (parts = excerpt_parts(hit[:excerptParts]))
          result[:excerptParts] = parts
          result[:excerpt] = parts.pluck(:text).join
        end
        anchor = hit[:anchor]
        if hit[:viewAll] == true && row[:url] == entry.descriptor[:queryRoute] && query.present?
          result[:viewAll] = true
          result[:deepLink] = "#{row[:url]}?#{URI.encode_www_form(query: query)}"
        elsif !row[:url].include?("#") && anchor.is_a?(String) && Catalog::PART.match?(anchor)
          param = entry.descriptor[:anchorParam]
          separator = row[:url].include?("?") ? "&" : "?"
          result[:deepLink] = param ? "#{row[:url]}#{separator}#{param}=#{anchor}" : "#{row[:url]}##{anchor}"
        end
      end
      result.compact
    end
  end
end
