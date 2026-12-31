module Navigation
  module Slugs
    module_function

    def navigation
      registered = types
      # Slug-only owners also participate in passive visits to their detail pages.
      # Exclude generic redirects, which are not the destination.
      paths = registered.filter_map do |prefix, type|
        next unless type.respond_to?(:client_path)

        route = type.client_path(":id")
        [ prefix, route ] if Target.safe_template?(route) && route.include?("/:id") && !route.start_with?("/s/")
      end.to_h
      { key: "slugs", owns: registered.keys.map { |prefix| "slug:#{prefix}" }, routes: paths.values.uniq, slugPaths: paths,
        categories: %w[jobs epics chats], minQueryLength: 1, order: -10 }
    end

    def types
      Syrus::PluginRegistry.providers_for(:slug_type).group_by { |type| type.prefix.upcase }
        .filter_map { |prefix, group| [ prefix, group.first ] if group.one? && Catalog::PART.match?(prefix) }.to_h
    end

    def search(query, context)
      query = query.strip
      return [] if query.empty?

      available = types
      return numeric_hits(query, available.values, context) if query.match?(/\A\d+\z/)

      # Give native syntax (including aliases) precedence over shorthand.
      type = available.values.find { |candidate| candidate.claims?(query) }
      unless type
        prefix = available.keys.sort_by(&:length).reverse.find do |key|
          query.match?(/\A#{Regexp.escape(key)} *\d+\z/i)
        end
        return [] unless prefix

        type = available.fetch(prefix)
        query = "#{prefix}-#{query[prefix.length..].strip}"
      end
      number = type.parse_id(query)
      return [] unless valid_number?(number)

      [ { id: Syrus::Host::Navigation.slug(type.prefix, number), matchKind: "exact" } ]
    end

    def numeric_hits(digits, providers, context)
      candidates = providers.first(Dispatch::MAX).filter_map do |type|
        next unless context.category == "all" || category(type) == context.category

        number = type.parse_id("#{type.prefix}-#{digits}")
        [ type, number ] if valid_number?(number)
      end

      # Dispatch normally authorizes all candidates in one owner batch. Only
      # preflight when a miss could crowd out a later match before dispatch.
      candidates.lazy.filter_map do |type, number|
        next if context.cancelled?
        next if candidates.size > context.limit && rows(type, [ number ], context).empty?

        { id: Syrus::Host::Navigation.slug(type.prefix, number), matchKind: "exact" }
      end.take(context.limit).to_a
    end

    def resolve(ids, context)
      available = types
      ids.first(context.limit).group_by { |id| id.split(":")[1] }.flat_map do |prefix, batch|
        type = available[prefix]
        next [] unless type && !context.cancelled?

        numbers = batch.filter_map do |id|
          number = id[/\Aslug:#{Regexp.escape(prefix)}:([1-9]\d{0,18})\z/, 1]&.to_i
          number if valid_number?(number) && type.parse_id(type.canonical_slug(number)) == number
        end
        rows(type, numbers, context)
      end
    end

    def valid_number?(number) = number.is_a?(Integer) && number.between?(1, 2**63 - 1)
    def category(type) = type.respond_to?(:navigation_category) ? type.navigation_category : "all"

    def rows(type, numbers, context)
      return [] if numbers.empty?

      response = Syrus::PluginInvocation.call(extension_point: :slug_type, provider: type, operation: :resolve) do
        records = type.records_for(numbers, user: context.user) if type.respond_to?(:records_for)
        numbers.filter_map do |number|
          next if context.cancelled?
          slug = type.canonical_slug(number)
          record = if records
            records[number]
          else
            resolution = type.resolve(slug, user: context.user)
            resolution.record if resolution.accessible? && resolution.canonical_slug == slug
          end
          next unless record

          url = type.web_path(record)
          next unless Target.safe_slug_path?(url)

          title = type.navigation_title(record) if type.respond_to?(:navigation_title)
          label = I18n.t("services.navigation.slugs.#{type.type_key}", default: type.display_label)
          { id: Syrus::Host::Navigation.slug(type.prefix, number), slug:, title: title.presence || slug,
            subtitle: label, category: category(type), url: }
        end
      end
      context.report_failure.call if response.is_a?(Syrus::PluginInvocation::Failed)
      Syrus::PluginInvocation.value(response) || []
    end
  end
end
