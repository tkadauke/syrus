require "rails_helper"

RSpec.describe Permissions::CapabilityDescriptor do
  def attributes
    {
      capability: "mysql.data@v1",
      operation: "mysql.data/read@v1",
      presentation: {
        capability_name: "MySQL data",
        capability_description: "Permits access to MySQL data.",
        operation_name: "Read",
        operation_description: "Permits an agent to read MySQL data."
      },
      effects: %i[network_read confidential_read],
      risk: :medium,
      requestable_roles: %w[chat_planner coworker],
      defaults: { chat_planner: :allow, coworker: :ask },
      maximum_autonomy: :job,
      authority_durations: %i[invocation chat_session job],
      maximum_duration: 1.day,
      resource_scope: Permissions::ResourceScopeSchema.new(type: :mysql_database),
      classifier: ->(_arguments) { { operation: "mysql.data/read@v1" } },
      fingerprint_normalizer: ->(arguments) { arguments },
      redactor: ->(_arguments) { {} }
    }
  end

  it "captures the complete immutable provider contract" do
    descriptor = described_class.new(**attributes)

    expect(descriptor).to be_frozen
    expect(descriptor.capability).to eq("mysql.data@v1")
    expect(descriptor.operation).to eq("mysql.data/read@v1")
    expect(descriptor.resource_scope.type).to eq(:mysql_database)
    expect(descriptor.resource_scope).to be_a(Permissions::ResourceScopeSchema)
    expect(descriptor.defaults).to eq("chat_planner" => :allow, "coworker" => :ask)
    # Every ordinary operation may be allowed forever; breadth_ceilings is the
    # only narrowing, so a declared duration list no longer caps authority.
    expect(descriptor.authority_durations).to eq(%i[invocation chat_session job permanent])
    expect(descriptor.breadth_ceilings).to eq(family: :permanent, tool: :permanent, resource: :permanent)
    expect(descriptor.presentation.to_h).to eq(attributes[:presentation])
  end

  it "derives the autonomy ceiling and offered durations from the broadest breadth ceiling" do
    descriptor = described_class.new(**attributes,
      breadth_ceilings: { family: :invocation, tool: :invocation, resource: :permanent })

    expect(descriptor.maximum_autonomy).to eq(:permanent)
    expect(descriptor.breadth_permits?(:resource, :permanent)).to be(true)
    expect(descriptor.breadth_permits?(:tool, :chat_session)).to be(false)
    expect(descriptor.breadth_permits?(:family, :invocation)).to be(true)

    capped = described_class.new(**attributes, breadth_ceilings: %i[family tool resource].index_with { :chat_session })
    expect(capped.maximum_autonomy).to eq(:chat_session)
    expect(capped.authority_durations).to eq(%i[invocation chat_session])
  end

  it "keeps essential operations free of barrier effects and deniable reasons" do
    expect(described_class.new(**attributes, effects: %i[local_read internal_write], essential: true)).to be_essential
    expect { described_class.new(**attributes, effects: %i[internal_write communication], essential: true) }
      .to raise_error(ArgumentError)
    expect { described_class.new(**attributes, essential: true, deniable_reason: :shared_state) }
      .to raise_error(ArgumentError)
    expect { described_class.new(**attributes, deniable_reason: :because) }.to raise_error(ArgumentError)
  end

  it "keeps compatibility descriptors complete when explicit copy is unavailable" do
    presentation = described_class.new(**attributes.except(:presentation)).presentation

    expect(presentation.to_h.values).to all(be_present)
  end

  it "rejects production descriptors without presentation copy" do
    allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("production"))

    expect { described_class.new(**attributes.except(:presentation)) }
      .to raise_error(ArgumentError)
  end

  it "compares policy contracts independently of declaration order and runtime hooks" do
    first = described_class.new(**attributes)
    second = described_class.new(**attributes.merge(
      effects: attributes[:effects].reverse,
      requestable_roles: attributes[:requestable_roles].reverse,
      authority_durations: attributes[:authority_durations].reverse,
      classifier: ->(_arguments) { raise "not part of the static contract" }
    ))

    expect(first.contract_key).to eq(second.contract_key)
  end

  it "rejects a bundle assignment that conflicts with the descriptor effects" do
    expect { described_class.new(**attributes.merge(tool_set_bundle: "operations@v1")) }
      .to raise_error(ArgumentError)
  end

  it "defaults to no constraint fields and includes them in the contract" do
    plain = described_class.new(**attributes)
    constrained = described_class.new(**attributes.merge(constraint_fields: { branch: "string" }))

    expect(plain.constraint_fields).to eq({})
    expect(constrained.constraint_fields).to eq("branch" => :string)
    expect(constrained.contract_key).not_to eq(plain.contract_key)
  end

  it "requires versioned capability and operation identifiers" do
    expect { described_class.new(**attributes.merge(capability: "mysql.data")) }
      .to raise_error(ArgumentError)
    expect { described_class.new(**attributes.merge(operation: "mysql.data/read")) }
      .to raise_error(ArgumentError)
  end

  it "accepts only distinct, versioned aliases that do not reuse the canonical key" do
    descriptor = described_class.new(**attributes.merge(
      capability_aliases: [ "mysql.records@v1" ],
      operation_aliases: [ "mysql.records/select@v1" ]
    ))

    expect(descriptor.capability_aliases).to eq([ "mysql.records@v1" ])
    expect(descriptor.operation_aliases).to eq([ "mysql.records/select@v1" ])
    expect { described_class.new(**attributes.merge(capability_aliases: [ "mysql.data" ])) }
      .to raise_error(ArgumentError)
    expect { described_class.new(**attributes.merge(capability_aliases: [ "mysql.data@v1" ])) }
      .to raise_error(ArgumentError)
    expect { described_class.new(**attributes.merge(operation_aliases: [ "old.read@v1", "old.read@v1" ])) }
      .to raise_error(ArgumentError)
  end

  it "requires an explicit default for every requestable role" do
    expect { described_class.new(**attributes.merge(defaults: { chat_planner: :allow })) }
      .to raise_error(ArgumentError)
  end

  it "rejects unknown effects and non-callable hooks" do
    expect { described_class.new(**attributes.merge(effects: [ :surprise ])) }
      .to raise_error(ArgumentError)
    expect { described_class.new(**attributes.merge(redactor: nil)) }
      .to raise_error(ArgumentError)
  end
end

RSpec.describe Permissions::CapabilityDescriptorAdapter do
  it "provides deterministic normalization and secret redaction for legacy definitions" do
    descriptor = described_class.for_plugin_definition(name: "execute_query", mutation: true)
    arguments = { "z" => 1, "password" => "secret", "nested" => { "api_key" => "key", "a" => 2 } }

    expect(descriptor.capability).to eq("execute_query@v1")
    expect(descriptor.operation).to eq("execute_query/execute_query@v1")
    expect(descriptor.effects).to eq([ :internal_write ])
    expect(descriptor.normalize_fingerprint(arguments).keys).to eq(%w[nested password z])
    expect(descriptor.redact(arguments)).to include("password" => "[REDACTED]", "nested" => include("api_key" => "[REDACTED]"))
  end

  it "adapts MCP-valid tool names that cannot begin canonical identifiers" do
    %w[1password _private -hidden .internal].each do |tool_name|
      descriptor = described_class.for_plugin_definition(name: tool_name)

      expect(descriptor.capability).to eq("legacy.#{tool_name}@v1")
      expect(descriptor.operation).to eq("legacy.#{tool_name}/legacy.#{tool_name}@v1")
    end
  end

  it "gives coworker-safe plugin definitions explicit coworker defaults" do
    descriptor = described_class.for_plugin_definition(
      name: "send_message", capability: "coworker.message", coworker_safe: true, mutation: true
    )

    expect(descriptor.requestable_roles).to include(AgentRole::COWORKER_CHAT, AgentRole::COWORKER)
    expect(descriptor.defaults).to include(
      AgentRole::COWORKER_CHAT => :ask, AgentRole::COWORKER => :ask
    )
  end

  it "maps declared coworker defaults into unified compatibility policy" do
    allowed = described_class.for_plugin_definition(
      name: "write_workspace", capability: "workspace.files", coworker_safe: true,
      mutation: true, coworker_default_policy: "auto"
    )
    requestable = described_class.for_plugin_definition(
      name: "read_diagnostics", capability: "ops.read", coworker_safe: true,
      mutation: false, coworker_default_policy: "confirm"
    )

    expect(allowed.defaults.fetch(AgentRole::COWORKER_CHAT)).to eq(:allow)
    expect(requestable.defaults.fetch(AgentRole::COWORKER_CHAT)).to eq(:ask)
  end
  it "keeps one descriptor per legacy definition, however often it is read" do
    reading = -> { described_class.for_plugin_definition(name: "count_widgets", mutation: false) }
    writing = described_class.for_plugin_definition(name: "count_widgets", mutation: true)

    expect(reading.call).to equal(reading.call)
    expect(reading.call.effects).to eq([ :local_read ])
    expect(writing.effects).to eq([ :internal_write ])
  end

  it "accepts an explicit canonical descriptor from a plugin definition" do
    explicit = Permissions::CapabilityDescriptor.new(**{
      capability: "plugin.observe@v2", operation: "plugin.observe/read@v3", effects: [ :network_read ], risk: :low,
      presentation: Permissions::CapabilityPresentation.for(
        capability: "plugin.observe@v2", operation: "plugin.observe/read@v3"
      ),
      requestable_roles: [ "chat_planner" ], defaults: { chat_planner: :allow }, maximum_autonomy: :permanent,
      authority_durations: [ :permanent ], resource_scope: { type: :account }, classifier: ->(args) { args },
      fingerprint_normalizer: ->(args) { args }, redactor: ->(args) { args }
    })

    expect(described_class.for_plugin_definition(name: "observe", capability_descriptor: explicit)).to equal(explicit)
  end
end
