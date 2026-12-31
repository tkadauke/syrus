require "syrus/host"

module Syrus
  module Host
    # Include in a provider with .navigation, .search and .resolve.
    module Navigation
      PART = /\A[A-Za-z0-9_.-]{1,80}\z/

      def self.key(*parts)
        raise ArgumentError unless parts.all? { |part| PART.match?(part.to_s) }

        parts.join(":")
      end

      def self.page(name, scope: "global") = key("page", name, scope)
      def self.folder(subject, id, scope: "global") = key("folder", subject, scope, "builtin", id)
      def self.personal_folder(subject, id, scope: "global") = key("folder", subject, scope, "personal", id)
      def self.repository(id) = key("repository", id)
      def self.entity(type, id) = key("entity", type, id)
      def self.slug(prefix, id) = key("slug", prefix.to_s.upcase, id)

      # The index supplies identity only. Never inherit a route or label from a row.
      def self.indexed_id(source, row, canonical_slug: nil)
        id = row.fetch(source.row_id_key)
        plugin = Syrus::PluginRegistry.plugin_name_for(source)
        if plugin && canonical_slug.present?
          type = Syrus::PluginRegistry.providers_for(:slug_type).find do |candidate|
            Syrus::PluginRegistry.plugin_name_for(candidate) == plugin && candidate.claims?(canonical_slug)
          end
          number = type&.parse_id(canonical_slug)
          return slug(type.prefix, number) if number
        end
        entity([ plugin, source.search_type ].compact.join("."), id)
      end
    end

    api(Navigation, since: "0.1.16",
      summary: "Builds canonical destination IDs for read-only navigation providers.",
      members: %w[page folder personal_folder repository entity slug indexed_id])
  end
end
