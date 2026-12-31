module Coworkers
  # Canonical permission-rule projection for one coworker. The old grant
  # catalog remains presentation metadata; authority lives only in rules.
  class PermissionRules
    POLICY = { "auto" => "allow", "confirm" => "ask", "queue" => "ask", "off" => "deny" }.freeze
    LEGACY_POLICY = { "allow" => "auto", "ask" => "confirm", "deny" => "off" }.freeze

    def initialize(coworker, preloaded_rules: nil)
      @coworker = coworker
      @preloaded_rules = preloaded_rules
    end

    def rules(active: true)
      relation = Syrus::Host::PermissionRules.where(
        owner_user: coworker.owner_user, subject_selector_type: "agent",
        subject_selector_id: coworker.id.to_s
      )
      active ? relation.active : relation
    end

    def entries
      grouped = loaded_rules.group_by { |rule| grant_name_for(unversioned(rule.capability), rule.operation) }
      Coworkers::GrantCatalog.all.map do |descriptor|
        matching = grouped.fetch(descriptor.name, [])
        policy = matching.map(&:policy).min_by { |value| policy_rank(value) }
        source = matching.first
        {
          capability: descriptor.name,
          approval_policy: projected_policy(policy, matching),
          constraints: source&.constraints || {}
        }.tap do |entry|
          scope = projected_scope(matching, descriptor:)
          entry[:scope] = scope unless scope.nil?
        end
      end
    end

    # One capability's entry, for callers that need its constraints or policy
    # rather than the whole catalog projection.
    def entry_for(capability)
      name = unversioned(capability)
      entries.find { |entry| entry[:capability] == name }
    end

    def constraints_for(capability)
      entry_for(capability)&.fetch(:constraints, nil).to_h
    end

    def update!(capability:, approval_policy:, constraints: {}, scope: nil, actor:, provenance: {},
      source: "coworker_permission", preserve_denial: false)
      descriptors = canonical_descriptors(capability)
      raise ArgumentError, "no canonical permission descriptors for #{capability}" if descriptors.empty?

      Syrus::Host::PermissionRules.transaction do
        # Grants that share a capability differ by operation, so saving one
        # must not revoke the rules another grant stored under that capability.
        affected = descriptors.map { |descriptor| [ descriptor.capability, descriptor.operation ] }
        rules.where(capability: affected.map(&:first).uniq, operation: affected.map(&:last).uniq)
          .select { |rule| affected.include?([ rule.capability, rule.operation ]) }
          .each { |rule| rule.revoke!(actor:) }
        return nil if approval_policy.to_s == "off" && !preserve_denial

        policy = POLICY.fetch(approval_policy.to_s)
        descriptors.flat_map do |descriptor|
          scopes_for(descriptor, scope).map do |resource_scope|
            Syrus::Host::PermissionRules.create!(
              owner_user: coworker.owner_user, created_by_user: actor, updated_by_user: actor,
              subject_selector_type: "agent", subject_selector_id: coworker.id.to_s,
              subject_role_keys: [], dynamic_future_roles: false,
              capability: descriptor.capability, operation: descriptor.operation,
              resource_type: descriptor.resource_scope.type.to_s, resource_scope: resource_scope,
              constraints: constraints.to_h, policy:, policy_layer: "agent", source:,
              provenance: { "coworker_id" => coworker.id }.tap { |value|
                value["coworker_scope"] = scope unless scope.nil?
              }.merge(provenance.stringify_keys),
              rationale: "Coworker permission configured by the owner",
              # An ask must stay approvable by a lease; allow and deny are final.
              delegable: policy == "ask"
            )
          end
        end
      end
    ensure
      @preloaded_rules = nil
    end

    private

    attr_reader :coworker

    def loaded_rules = (@preloaded_rules ||= rules.to_a)

    def projected_policy(policy, matching)
      return "off" unless policy

      migrated = matching.map { |rule| rule.provenance["legacy_approval_policy"] }.compact.uniq
      migrated.one? ? migrated.first : LEGACY_POLICY.fetch(policy)
    end

    # A catalog grant's name is not always the capability its rules are stored
    # under. `update!` resolves a grant through the tools it covers and writes
    # rows under those tools' capabilities -- granting `k8s.read` writes
    # `k8s.observe@v1` rows. Grouping rules by their own capability then
    # matched nothing against the catalog, so a capability that really was
    # granted projected as "off" with no scope, and every tool behind it
    # refused. Group each rule under the grant it was written for instead,
    # which is the same resolution the write used, read backwards.
    #
    # Capabilities that are their own grant name -- the common case -- fall
    # through to themselves without consulting the map.
    #
    # Several grants can share one capability and differ only by operation
    # (`incidents.propose` and `incidents.participate` both store
    # `incidents.records@v1` rows). The rule's operation then names its grant
    # exactly; the capability map is only the fallback.
    def grant_name_for(capability, operation = nil)
      grant_names_by_operation[operation.to_s] || grant_names_by_capability.fetch(capability, capability)
    end

    # Operations claimed by exactly one grant; ambiguous operations are omitted.
    def grant_names_by_operation
      @grant_names_by_operation ||= begin
        claimed = Hash.new { |hash, key| hash[key] = Set.new }
        Mcp::CoworkerToolCatalog.all.each do |tool|
          descriptor = catalog_tool_descriptor(tool)
          claimed[descriptor.operation.to_s] << tool.capability.to_s if descriptor&.operation.present?
        end
        claimed.select { |_, grants| grants.one? }.transform_values(&:first)
      end
    end

    def grant_names_by_capability
      @grant_names_by_capability ||= Mcp::CoworkerToolCatalog.all.each_with_object({}) do |tool, map|
        descriptor = catalog_tool_descriptor(tool)
        next unless descriptor

        name = unversioned(descriptor.capability)
        map[name] ||= tool.capability.to_s unless name == tool.capability.to_s
      end
    end

    def catalog_tool_descriptor(tool)
      if tool.tool
        entry = Syrus::Host::McpToolRegistry.entry_for(tool.tool)
        entry&.descriptor || (entry && Syrus::Host::PermissionCapabilityAdapter.for_registry_entry(
          tool_name: entry.tool_name, capability: entry.capability, mutation: entry.mutation,
          required_roles: entry.required_roles, admin_only: entry.admin_only
        ))
      elsif tool.definition
        Syrus::Host::PermissionCapabilityAdapter.for_plugin_definition(tool.definition)
      end
    end

    def canonical_descriptors(capability)
      registered = Syrus::Host::PermissionCapabilityRegistryValidator.for_application.registrations.filter_map do |registration|
        descriptor = registration.descriptor
        descriptor if descriptor && unversioned(descriptor.capability) == capability.to_s
      end
      catalog = Mcp::CoworkerToolCatalog.all.filter_map do |tool|
        catalog_tool_descriptor(tool) if tool.capability.to_s == capability.to_s
      end
      descriptors = (registered + catalog).uniq { |descriptor| [ descriptor.capability, descriptor.operation ] }
      return descriptors if descriptors.any?

      grant = Coworkers::GrantCatalog.fetch(capability)
      [ Syrus::Host::PermissionCapabilityAdapter.for_registry_entry(
        tool_name: "#{capability}.access", capability:, mutation: grant.default_policy != "auto",
        required_roles: [ Syrus::Host::AgentRoles::COWORKER_CHAT, Syrus::Host::AgentRoles::COWORKER ],
        default_policy: POLICY.fetch(grant.default_policy).to_sym
      ) ]
    end

    def scopes_for(descriptor, legacy_scope)
      candidates = if legacy_scope.is_a?(Hash)
        [ legacy_scope ]
      elsif legacy_scope.present?
        key = scope_key(descriptor)
        key ? Array(legacy_scope).map { |value| { key => value } } : [ {} ]
      else
        [ {} ]
      end
      candidates.map do |candidate|
        normalized = descriptor.resource_scope.normalize(candidate, context: {})
        raise ArgumentError, "invalid resource scope for #{descriptor.operation}" if normalized.fail_closed?
        normalized.value
      end.uniq
    end

    def scope_key(descriptor)
      options = descriptor.resource_scope.to_h.fetch(:options, {}).to_h
      (Array(options[:hierarchy]).first || Array(options[:required]).first)&.to_s
    end

    def legacy_scope(scopes, descriptor:)
      values = scopes.reject(&:blank?)
      if descriptor.scopeable? && values.one? && values.first.is_a?(Hash) && values.first.one?
        return values.first.values.first
      end
      values.one? ? values.first : values.presence
    end

    def projected_scope(matching, descriptor:)
      configured = matching.filter_map do |rule|
        rule.provenance["coworker_scope"] if rule.provenance.key?("coworker_scope")
      end.uniq
      return configured.first if configured.one?
      return configured if configured.many?

      targeted = targeted_scope(matching)
      return targeted unless targeted.equal?(UNTARGETED)

      legacy_scope(matching.map(&:resource_scope), descriptor:)
    end

    UNTARGETED = Object.new.freeze
    private_constant :UNTARGETED

    # A rule an ordinary approval wrote -- not through the grant editor --
    # carries its target only in its resource scope, next to the type tag its
    # provider's normalizer adds (`"kind" => "connection"` for MySQL). Read
    # with the tag still in it, the approval `{"kind" => "connection"}` --
    # "every MySQL connection" -- projected as the scope "connection", which
    # matched no connection, so a coworker whose request was approved still
    # saw none. Without the tag, a rule with nothing left covers every target,
    # and one with a single key left names its target.
    def targeted_scope(matching)
      scopes = matching.map { |rule| rule.resource_scope.to_h.stringify_keys }
      tagged = matching.zip(scopes).all? { |rule, scope| scope["kind"].present? && scope["kind"] == rule.resource_type.to_s }
      return UNTARGETED unless matching.any? && tagged

      untagged = scopes.map { |scope| scope.except("kind") }
      return nil if untagged.any?(&:empty?)
      return UNTARGETED unless untagged.all?(&:one?) && untagged.map(&:keys).uniq.one?

      targets = untagged.map { |scope| scope.values.first }.uniq
      targets.one? ? targets.first : targets
    end

    def unversioned(value) = value.to_s.sub(/@v\d+\z/, "")
    def policy_rank(value) = Syrus::Host::PermissionPolicies.rank(value.to_sym)
  end
end
