module CoworkerDiscoveryDescriptors
  def permission_descriptor(roles: [ AgentRole::COWORKER_CHAT ], policy: :ask)
    Permissions::CapabilityDescriptor.new(
      capability: "example.records@v1", operation: "example.records/read@v1",
      effects: [ :confidential_read ], risk: :medium,
      requestable_roles: roles, defaults: roles.index_with { policy },
      maximum_autonomy: :job, authority_durations: [ :invocation, :job ],
      resource_scope: { type: :repository, options: { required: [ :repository_id ] } },
      classifier: ->(*) { {} }, fingerprint_normalizer: ->(value) { value }, redactor: ->(value) { value }
    )
  end

  def registry_entry(descriptor)
    McpToolRegistry.entries(surface: :coworker).first.with(tool:, descriptor:, feature_flag: nil, feature_flags_by_role: nil)
  end
end
