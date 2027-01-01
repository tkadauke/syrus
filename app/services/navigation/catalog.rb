module Navigation
  class Catalog
    CATEGORIES = %w[all navigation epics jobs chats].freeze
    # Two metadata passes plus one second of dispatch leave 200 ms for
    # request overhead within the client's 1.5 second timeout.
    METADATA_BUDGET = 0.15
    PROVIDER_METADATA_LIMIT = 0.1
    # Core page metadata reads every enabled plugin's page registrations, so it
    # gets its own allowance that does not reduce the plugins' shared budget.
    CORE_METADATA_LIMIT = 0.15
    PART = Syrus::Host::Navigation::PART
    # Keep in sync with the client. Only the final atom may repeat.
    QUERY_PATTERN = /\A\^?(?:[A-Za-z0-9_ .-]|\\[dws]|\[[A-Za-z0-9_ -]+\])+[+*]?\$?\z/
    Entry = Data.define(:provider, :descriptor, :routes, :pattern, :namespaces, :access_version) do
      def id = descriptor.fetch(:id)
      def eligible?(query, category)
        !descriptor[:resolveOnly] && (category == "all" || descriptor[:categories].include?(category)) &&
          query.length >= descriptor[:minQueryLength] && (!pattern || pattern.match?(query))
      rescue Regexp::TimeoutError
        false
      end
    end

    attr_reader :entries, :repository_ids, :user

    def initialize(user)
      Syrus::PluginRegistry.expire_plugin_records!
      @user = user
      @repository_ids = (user.admin? ? Repository.all : Repository.accessible_to(user)).order(:id).pluck(:id).freeze
      providers = Syrus::PluginRegistry.providers_for(:navigation_provider)
      registrations = providers.map do |provider|
        [ Syrus::PluginRegistry.plugin_name_for(provider), (provider.is_a?(Module) ? provider : provider.class).name ]
      end
      @account_scope = account_digest(registrations)
      @versions = Array.new(providers.size)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + METADATA_BUDGET
      @entries = providers.each_with_index.filter_map do |provider, index|
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        core = [ Navigation::Pages, Navigation::Folders, Navigation::Contexts ].include?(provider)
        remaining = deadline - started
        next if remaining <= 0 && !core

        # Reserve one extra share for timeout delivery and failure recording
        # so blocked providers cannot consume the last healthy owner's slice.
        pending = providers.size - index
        shares = pending > 1 ? pending + 1 : pending
        timeout = core ? CORE_METADATA_LIMIT : [ remaining / shares, PROVIDER_METADATA_LIMIT ].min
        response = Syrus::PluginInvocation.call(
          extension_point: :navigation_provider, provider:, operation: :navigation, timeout:
        ) do
          entry = build(provider, registrations[index].first || "core", core:)
          indexed = entry && provider.respond_to?(:indexed_sources) ? IndexedOwner.entries(provider, provider.indexed_sources) : []
          # Fingerprint before filtering other plugins' tabs. Explicit denials
          # have a digest too. Only a failed lookup leaves a missing version.
          version = Digest::SHA256.hexdigest([ entry&.descriptor, entry&.access_version, indexed.map(&:descriptor) ].to_json)
          [ [ entry, *indexed ].compact, version ]
        end
        entry, version = Syrus::PluginInvocation.value(response)
        deadline += Process.clock_gettime(Process::CLOCK_MONOTONIC) - started if core
        @versions[index] = version
        entry
      end.flatten
      # A dedicated owner takes precedence over source-based rehydration.
      claimed = @entries.reject { |entry| entry.descriptor[:indexed] || entry.provider == Slugs }.flat_map(&:namespaces)
      @entries.select! do |entry|
        next true unless entry.descriptor[:indexed]

        entry.namespaces.reject! { |namespace| claimed.include?(namespace) }
        entry.namespaces.any?
      end
      @entries.sort_by! { |entry| [ entry.descriptor[:order], entry.id ] }
      @entries = @entries.group_by(&:id).values.filter_map { |group| group.first if group.one? }
      # An explicit owner can supply richer presentation. Advertise only
      # otherwise unclaimed prefixes through the server slug resolver.
      fallback = entries.find { |entry| entry.provider == Slugs }
      if fallback
        claimed = (entries - [ fallback ]).flat_map(&:namespaces)
        fallback.namespaces.reject! { |namespace| claimed.include?(namespace) }
      end
      categories = CATEGORIES.drop(1) + entries.filter_map { |entry| entry.id if entry.descriptor[:tab] }
      entries.each { |entry| entry.descriptor[:categories] &= categories }
    end

    def owner(id)
      return unless id.is_a?(String) && id.bytesize <= 400
      parts = id.split(":", -1)
      return unless parts.all? { |part| PART.match?(part) }
      return unless parts.size == { "page" => 3, "folder" => 5, "repository" => 2, "slug" => 3, "entity" => 3 }[parts.first]
      return if parts.first == "folder" && !%w[builtin personal].include?(parts[3])

      namespace = parts.first == "repository" ? "repository" : parts.first(2).join(":")
      matches = entries.select { |entry| entry.namespaces.include?(namespace) }
      matches.first if matches.one?
    end

    def as_json(*)
      descriptors = entries.map(&:descriptor)
      tabs = descriptors.filter_map { |d| d[:tab] }.sort_by { |tab| [ tab[:order], tab[:id] ] }
      { providers: descriptors, tabs:, scope: [ @account_scope, *@versions.map { |version| version || "-" } ].join(".") }
    end

    def incomplete? = @versions.include?(nil)

    def matches_scope?(scope)
      return false unless scope.is_a?(String) && scope.bytesize <= 65 * (@versions.size + 1)

      account, *versions = scope.split(".", -1)
      account == @account_scope && versions.size == @versions.size &&
        @versions.each_with_index.all? { |version, index| version ? versions[index] == version : versions[index].match?(/\A(?:-|[a-f0-9]{64})\z/) }
    end

    private

    def account_digest(registrations)
      Digest::SHA256.hexdigest([
        user.id, user.global_role, user.locale, repository_ids, Current.delegated_repository_ids,
        RepositoryMembership.where(user:).order(:repository_id).pluck(:repository_id, :role),
        TeamMembership.where(user:).order(:team_id).pluck(:team_id, :role),
        TeamRepository.where(team_id: TeamMembership.where(user:).select(:team_id)).order(:id).pluck(:repository_id, :role),
        Syrus::PluginRegistry.all_plugins.select(&:enabled?).map(&:name).sort, registrations
      ].to_json)
    end

    def build(provider, plugin, core:)
      return if provider.respond_to?(:available?) && !provider.available?(user)
      access_version = provider.access_version(user).to_s if provider.respond_to?(:access_version)
      options = if core
        # Share the contribution scan within one authorization snapshot only.
        provider.navigation_for(user, pages: (@plugin_pages ||= PluginPages.all))
      elsif provider.respond_to?(:navigation_for)
        provider.navigation_for(user)
      else
        provider.navigation
      end
      key = options.fetch(:key).to_s
      return unless PART.match?(key)
      id = "#{plugin}.#{key}"
      tab = options[:tab]
      if tab
        label = tab.fetch(:labelKey)
        return unless label.is_a?(String) && label.present?
        tab = { id:, labelKey: label, order: tab[:order].to_i }
      end
      categories = Array(options[:categories]).grep(String).dup
      categories << id if tab
      pattern = options[:pattern]
      return if pattern && (!pattern.is_a?(String) || pattern.bytesize > 128 || !QUERY_PATTERN.match?(pattern))
      descriptor = {
        id:, plugin:, categories:, tab:, local: options[:local] == true, order: options[:order].to_i,
        minQueryLength: options[:minQueryLength].to_i.clamp(0, 256), pattern:
      }.compact
      descriptor[:resolveOnly] = true if options[:resolveOnly]
      prefixes = nil
      namespaces = Array(options[:owns]).select do |namespace|
        next true if plugin == "core"
        next true if namespace.match?(/\A(?:entity|page|folder):#{Regexp.escape(plugin)}[.][\w.-]+\z/)
        next false unless namespace.start_with?("slug:")

        prefixes ||= slug_prefixes(plugin)
        prefixes.include?(namespace.delete_prefix("slug:"))
      end
      routes = Array(options[:routes]).select { |route| Target.safe_template?(route) }
      descriptor.merge!(owns: namespaces, routes:)
      query_route = options[:queryRoute]
      if routes.include?(query_route) && Target.safe_path?(query_route) && !query_route.include?("?")
        descriptor[:queryRoute] = query_route
      end
      descriptor[:slugPaths] = options[:slugPaths] if provider == Slugs
      descriptor[:pageIds] = options[:pageIds].slice(*routes) if provider == Pages
      anchor_param = options[:anchorParam]
      descriptor[:anchorParam] = anchor_param if anchor_param.is_a?(String) && anchor_param.match?(/\A[a-z][a-z0-9_]{0,39}\z/)
      Entry.new(provider:, descriptor:, namespaces:, routes:, access_version:,
        pattern: pattern && Regexp.new(pattern, timeout: 0.01))
    end

    def slug_prefixes(plugin)
      manifest = Syrus::PluginRegistry.registered_manifest(plugin)
      return [] unless manifest

      Syrus::PluginRegistry.manifest_providers_for(manifest, :slug_type).map { |type| type.prefix.to_s }
    end
  end
end
