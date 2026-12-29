module DataInvariants
  class ChatToolSet
    include Syrus::Host::ChatMcpToolSet

    PAGE = %i[limit before_id].freeze
    INPUTS = {
      "list_data_invariant_rules" => [ "List visible rule summaries.", [], PAGE ],
      "read_data_invariant_rule" => [ "Read a rule and page through saved versions and cursor strategies.", [ :rule_id ], PAGE ],
      "list_data_invariant_checks" => [ "List checks, optionally by rule or version.", [], PAGE + %i[rule_id rule_version_id] ],
      "read_data_invariant_check" => [ "Read check progress, cursor status and failure code.", [ :check_id ], [] ],
      "list_data_invariant_violations" => [ "List violation episodes, optionally by rule.", [], PAGE + [ :rule_id ] ],
      "read_data_invariant_violation" => [ "Read an episode and page through masked occurrences.", [ :violation_id ], PAGE ],
      "list_data_invariant_job_links" => [ "List visible Job references, optionally by violation.", [], PAGE + %i[rule_id violation_id] ]
    }.freeze

    def self.available_for?(chat_session, tier:)
      return false unless tier == :deferred && DataInvariants.enabled? && chat_session

      policy = ViewPolicy.new(chat_session.user)
      return true if ViewGrant::RESOURCES.any? { |resource| policy.allowed?(resource) }

      context = Syrus::Host::ToolContext.from_server_context(chat_session: chat_session)
      ActionPolicy.new(context).discoverable_actions.any?
    end

    def self.tool_definitions(tier:, chat_session: nil)
      return [] unless tier.nil? || tier == :deferred

      policy = ViewPolicy.new(chat_session.user) if chat_session
      views = INPUTS.filter_map do |name, (description, required, optional)|
        next if policy && !policy.allowed?(PermissionProvider::VIEW_OPERATIONS.fetch(name))

        properties = (required + optional).index_with { { type: "integer", minimum: 1 } }
        properties[:limit].merge!(maximum: ReadQueries::MAX_PAGE_SIZE, default: ReadQueries::PAGE_SIZE) if properties[:limit]
        { name: name, description: description,
          input_schema: { type: "object", properties: properties, required: required.map(&:to_s), additionalProperties: false },
          capability_descriptor: PermissionProvider.capability_descriptor("data_invariants/#{name}@v1") }
      end
      context = Syrus::Host::ToolContext.from_server_context(chat_session: chat_session) if chat_session
      views + RuleTools.definitions(context)
    end

    def handle(name, params, server_context)
      return denied unless DataInvariants.enabled? && server_context&.dig(:chat_session)

      context = Syrus::Host::ToolContext.from_server_context(server_context)
      policy = ViewPolicy.new(context.user)
      return denied if server_context[:evaluator] || !context.chat?
      if RuleTools::INPUTS.key?(name)
        return denied if context.agent_actor || !authorized?(context, name, params)

        return Syrus::Host::McpTools.success(RuleTools.new(context, params.to_h).call(name))
      end
      return denied unless INPUTS.key?(name)
      return denied unless policy.allowed?(PermissionProvider::VIEW_OPERATIONS.fetch(name))
      return denied unless authorized?(context, name, params)

      args = params.to_h.symbolize_keys
      _, required, optional = INPUTS.fetch(name)
      return denied unless (required - args.keys).empty? && (args.keys - required - optional).empty?
      return denied unless args.values.all? { |value| Integer === value && value.between?(1, 2**63 - 1) }

      Syrus::Host::McpTools.success(ReadQueries.new(policy, args).public_send(name))
    rescue ActiveRecord::RecordNotFound
      denied
    end

    private

    def authorized?(context, name, params)
      descriptor = PermissionProvider.capability_descriptor("data_invariants/#{name}@v1")
      if context.role == Syrus::Host::AgentRole::COWORKER_CHAT
        # The sidecar checks invocation policy. Never inherit the owner's
        # capabilities when the coworker has no grant of its own.
        return context.granted_capabilities.include?(descriptor.capability.delete_suffix("@v1"))
      end

      context.role.in?(PermissionProvider::ROLES) &&
        context.permission_authorized_for?(tool_name: name, descriptor: descriptor, arguments: params)
    end

    def denied
      Syrus::Host::McpTools.invalid(I18n.t("api.data_invariants.read_unavailable"))
    end
  end
end
