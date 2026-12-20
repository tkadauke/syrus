module Coworkers
  class GrantCatalog
    POLICY_RANK = { "off" => 0, "queue" => 1, "confirm" => 2, "auto" => 3 }.freeze

    Descriptor = Data.define(:name, :label, :description, :default_policy, :maximum_policy, :tools,
      :scope_options_callback, :scope_label_callback, :valid_scope_callback) do
      def initialize(default_policy: "confirm", **attributes) = super(default_policy: default_policy, **attributes)
      def scopeable? = scope_options_callback.present?
      def scope_options(user:) = scopeable? ? Array(scope_options_callback.call(user: user)) : []
      def scope_label(value) = scope_label_callback.call(value)
      def valid_scope?(value, user:) = scopeable? ? valid_scope_callback.call(value, user: user) : value.nil?
      def as_json(user: nil, **)
        payload = { name: name, label: label, description: description, default_policy: default_policy, maximum_policy: maximum_policy,
                    tools: tools, scopeable: scopeable? }
        payload[:scope_options] = scope_options(user: user).map { |value| { value: value, label: scope_label(value) } } if scopeable? && user
        payload
      end
    end

    class << self
      def all
        declared = core_descriptors + plugin_descriptors
        known = declared.map(&:name).to_set
        (declared + derived_descriptors(known)).index_by(&:name).values.freeze
      end

      def names = all.map(&:name)

      # Every held grant that is not switched off and still exists in the
      # catalog. A coworker uses a tool exactly as any chat does, under its own
      # permission rules; there is no separate gate for "privileged" grants.
      def allowed_capabilities(entries)
        known = names.to_set
        entries.filter_map do |entry|
          entry[:capability] if entry[:approval_policy] != "off" && known.include?(entry[:capability])
        end
      end
      def fetch(name) = all.index_by(&:name).fetch(name.to_s)

      def policy_allowed?(descriptor, policy)
        POLICY_RANK.fetch(policy.to_s) <= POLICY_RANK.fetch(descriptor.maximum_policy)
      rescue KeyError
        false
      end

      private

      def core_descriptors
        grouped = Syrus::Host::McpToolRegistry.entries(surface: :coworker).group_by { |entry| entry.capability.to_s }
        legacy = Coworkers::Create::DEFAULT_GRANTS.keys.map do |name|
          entries = grouped.fetch(name, [])
          next if name.blank?
          Descriptor.new(name: name, label: name.humanize, description: name.humanize,
            default_policy: Coworkers::Create::DEFAULT_GRANTS.fetch(name, "confirm"), maximum_policy: "auto", tools: entries.map(&:tool_name), scope_options_callback: nil,
            scope_label_callback: nil, valid_scope_callback: nil)
        end
        legacy + Syrus::Host::McpToolRegistry.coworker_grants.map { |attributes| build_descriptor(attributes) }
      end

      def plugin_descriptors
        Syrus::Host::Toolkit.chat_tool_sets.flat_map do |provider|
          provider.respond_to?(:coworker_grants) ? Array(provider.coworker_grants) : []
        end.map { |attributes| build_descriptor(attributes) }
      end

      def derived_descriptors(known)
        Mcp::CoworkerToolCatalog.all.group_by(&:capability).filter_map do |name, tools|
          next if name.blank? || known.include?(name)

          descriptors = tools.filter_map do |tool|
            if tool.tool
              Syrus::Host::McpToolRegistry.entries(surface: :coworker).find { |entry| entry.tool == tool.tool }&.descriptor
            elsif tool.definition
              Syrus::Host::PermissionCapabilityAdapter.for_plugin_definition(tool.definition)
            end
          end
          default_policy = descriptors.all? do |descriptor|
            descriptor.defaults.values_at(Syrus::Host::AgentRoles::COWORKER_CHAT, Syrus::Host::AgentRoles::COWORKER).all?(:allow)
          end ? "auto" : "confirm"
          grant = tools.filter_map(&:grant).first&.symbolize_keys
          if grant
            build_descriptor(grant.merge(default_policy:, tools: tools.map(&:tool_name).uniq.sort))
          else
            descriptor = descriptors.first
            next unless descriptor

            Descriptor.new(
              name: name, label: descriptor.presentation.capability_name,
              description: descriptor.presentation.capability_description,
              default_policy: default_policy,
              maximum_policy: "auto", tools: tools.map(&:tool_name).uniq.sort,
              scope_options_callback: nil, scope_label_callback: nil, valid_scope_callback: nil
            )
          end
        end
      end

      def build_descriptor(attributes)
        return attributes if attributes.is_a?(Descriptor)
        values = attributes.to_h.symbolize_keys
        defaults = {
          default_policy: "confirm",
          scope_options_callback: nil, scope_label_callback: nil, valid_scope_callback: nil
        }
        Descriptor.new(**defaults.merge(values.slice(*Descriptor.members)))
      end
    end
  end
end
