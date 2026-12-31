module Navigation
  class Catalog
    CATEGORIES = %w[all navigation epics jobs chats].freeze
    PART = Syrus::Host::Navigation::PART
    Entry = Data.define(:provider, :descriptor, :routes, :pattern, :namespaces, :access_version) do
      def id = descriptor.fetch(:id)
      def eligible?(query, category)
        (category == "all" || descriptor[:categories].include?(category)) &&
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
      @entries = Syrus::PluginRegistry.providers_for(:navigation_provider).filter_map do |provider|
        Syrus::PluginInvocation.value(Syrus::PluginInvocation.call(
          extension_point: :navigation_provider, provider:, operation: :navigation, timeout: 0.1
        ) { build(provider) })
      end.sort_by { |entry| [ entry.descriptor[:order], entry.id ] }
      @entries = @entries.group_by(&:id).values.filter_map { |group| group.first if group.one? }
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
      { providers: descriptors, tabs:, scope: Digest::SHA256.hexdigest([
        user.id, user.global_role, user.locale, repository_ids, Current.delegated_repository_ids,
        RepositoryMembership.where(user:).order(:repository_id).pluck(:repository_id, :role),
        TeamMembership.where(user:).order(:team_id).pluck(:team_id, :role),
        TeamRepository.where(team_id: TeamMembership.where(user:).select(:team_id)).order(:id).pluck(:repository_id, :role),
        Syrus::PluginRegistry.all_plugins.select(&:enabled?).map(&:name).sort, descriptors, entries.map(&:access_version)
      ].to_json) }
    end

    private

    def build(provider)
      plugin = Syrus::PluginRegistry.plugin_name_for(provider) || "core"
      return if provider.respond_to?(:available?) && !provider.available?(user)
      access_version = provider.access_version(user).to_s if provider.respond_to?(:access_version)
      options = provider.navigation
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
      return if pattern && (!pattern.is_a?(String) || pattern.bytesize > 128)
      descriptor = {
        id:, plugin:, categories:, tab:, local: options[:local] == true, order: options[:order].to_i,
        minQueryLength: options[:minQueryLength].to_i.clamp(0, 256), pattern:
      }.compact
      namespaces = Array(options[:owns]).select do |namespace|
        next true if plugin == "core"
        next true if namespace.match?(/\A(?:entity|page|folder):#{Regexp.escape(plugin)}[.][\w.-]+\z/)
        Syrus::PluginRegistry.providers_for(:slug_type).any? do |type|
          Syrus::PluginRegistry.plugin_name_for(type) == plugin && namespace == "slug:#{type.prefix}"
        end
      end
      routes = Array(options[:routes]).grep(String).select { |path| Target.safe_path?(path.gsub(":id", "1")) }
      descriptor.merge!(owns: namespaces, routes:)
      anchor_param = options[:anchorParam]
      descriptor[:anchorParam] = anchor_param if anchor_param.is_a?(String) && anchor_param.match?(/\A[a-z][a-z0-9_]{0,39}\z/)
      Entry.new(provider:, descriptor:, namespaces:, routes:, access_version:,
        pattern: pattern && Regexp.new(pattern, timeout: 0.01))
    end
  end
end
